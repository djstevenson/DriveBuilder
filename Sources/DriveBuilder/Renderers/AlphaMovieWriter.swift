import AVFoundation
import CoreGraphics
import Foundation
import Synchronization
import VideoToolbox

enum AlphaMovieWriterError: Error, CustomStringConvertible {
    case cannotAddInput
    case startFailed(String)
    case pixelBufferPoolUnavailable
    case pixelBufferAllocationFailed(CVReturn)
    case contextCreationFailed
    case appendFailed(frameIndex: Int, reason: String)
    case finishFailed(String)

    var description: String {
        switch self {
        case .cannotAddInput:
            "The asset writer rejected the video input"
        case .startFailed(let reason):
            "Could not start writing the movie: \(reason)"
        case .pixelBufferPoolUnavailable:
            "No pixel buffer pool; the writing session did not start"
        case .pixelBufferAllocationFailed(let status):
            "Could not allocate a pixel buffer from the pool (CVReturn \(status))"
        case .contextCreationFailed:
            "Could not create a drawing context over the pixel buffer"
        case .appendFailed(let frameIndex, let reason):
            "Failed to append frame \(frameIndex): \(reason)"
        case .finishFailed(let reason):
            "Could not finish writing the movie: \(reason)"
        }
    }
}

/// Where an `AlphaMovieWriter` run spent its time, for working out whether
/// drawing or encoding limits it. Cheap enough to collect on every render.
///
/// The append loop is the single thread that feeds the encoder, so its
/// waits say which side is the bottleneck: time waiting for the encoder to
/// accept more (`encoderWait`) means encoding limits throughput; time
/// waiting for the next drawn batch (`drawWait`) means drawing does.
struct AlphaMovieWriterStats: Sendable {
    var frames = 0
    /// The whole run, from starting the writer to the finished file.
    var wall: Duration = .zero
    /// The append loop waiting for `isReadyForMoreMediaData`.
    var encoderWait: Duration = .zero
    /// The append loop waiting for a batch to finish drawing, including
    /// the first.
    var drawWait: Duration = .zero
    /// Time spent inside `append` calls.
    var appendTime: Duration = .zero
    /// Per-frame drawing time summed across all workers: CPU spent
    /// drawing, rather than wall time.
    var drawTime: Duration = .zero
    /// `finishWriting`, flushing the encoder and closing the file.
    var finishTime: Duration = .zero
    /// Frames per window for `windowSeconds`.
    var windowSize = 10_000
    /// Wall seconds taken by each complete window of `windowSize` frames,
    /// in order, to catch throughput dropping off over a long run.
    var windowSeconds: [Double] = []

    var framesPerSecond: Double { Double(frames) / max(wall.seconds, .leastNonzeroMagnitude) }
}

extension Duration {
    /// The duration as a floating-point number of seconds.
    var seconds: Double { self / .seconds(1) }
}

/// One composited batch handed from the drawing task to the append loop.
/// `@unchecked Sendable` because ownership transfers wholesale: the drawing
/// task is done with every buffer before the batch is returned, and only
/// the append loop touches them afterwards.
private struct FrameBatch: @unchecked Sendable {
    let firstIndex: Int
    let buffers: [CVPixelBuffer]
}

/// Accumulates drawing time from concurrent workers.
private final class DrawClock: Sendable {
    let nanoseconds = Atomic<Int64>(0)

    func add(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        nanoseconds.add(seconds * 1_000_000_000 + attoseconds / 1_000_000_000, ordering: .relaxed)
    }

    var total: Duration { .nanoseconds(nanoseconds.load(ordering: .relaxed)) }
}

/// Writes a sequence of frames to a QuickTime movie as ProRes 4444,
/// which is the only widely supported codec that keeps an alpha channel.
///
/// The AVFoundation equivalent of piping raw BGRA into `ffmpeg -c:v prores_ks
/// -profile:v 4 -pix_fmt yuva444p10le`.
struct AlphaMovieWriter {
    let url: URL
    let width: Int
    let height: Int
    let framesPerSecond: Int32

    /// How many frames to composite at once. Compositing dominates the runtime
    /// and frames are independent, so this is the main throughput lever.
    var concurrency: Int = ProcessInfo.processInfo.activeProcessorCount

    /// Frames per window in the returned stats' `windowSeconds`.
    var statsWindowSize = 10_000

    /// The pixel buffers frames are drawn into: premultiplied BGRA, what
    /// Core Graphics draws.
    private var pixelBufferAttributes: [String: Any] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
    }

    /// Renders `frameCount` frames into the movie.
    ///
    /// `drawFrame` is handed a frame index and a context to draw into (not
    /// cleared: buffers are reused), and is called concurrently from
    /// several threads with a distinct context each. It must not touch
    /// shared mutable state. Frames are still appended in index order.
    @discardableResult
    func write(
        frameCount: Int,
        progress: (Int) -> Void = { _ in },
        drawFrame: (Int, CGContext) -> Void
    ) async throws -> AlphaMovieWriterStats {
        let started = ContinuousClock.now
        var stats = AlphaMovieWriterStats(windowSize: statsWindowSize)

        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: url)
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.proRes4444,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    // Core Graphics can only produce premultiplied alpha, so the
                    // file has to say so; the encoder otherwise tags it straight
                    // and semi-transparent edges composite too dark downstream.
                    kVTCompressionPropertyKey_AlphaChannelMode as String:
                        kVTAlphaChannelMode_PremultipliedAlpha
                ],
            ])
        // Offline encoding: let the writer apply back pressure rather than drop frames.
        input.expectsMediaDataInRealTime = false

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: pixelBufferAttributes)

        guard writer.canAdd(input) else { throw AlphaMovieWriterError.cannotAddInput }
        writer.add(input)
        guard writer.startWriting() else {
            throw AlphaMovieWriterError.startFailed(
                writer.error?.localizedDescription ?? "unknown error")
        }
        writer.startSession(atSourceTime: .zero)

        guard let pool = adaptor.pixelBufferPool else {
            throw AlphaMovieWriterError.pixelBufferPoolUnavailable
        }

        let batchSize = max(1, concurrency)
        let clock = DrawClock()

        // CVPixelBuffer and the caller's closure aren't Sendable; see
        // `renderBatch` for why sharing them here is safe.
        nonisolated(unsafe) let draw = drawFrame
        nonisolated(unsafe) let bufferPool = pool
        @Sendable func batch(from first: Int) throws -> FrameBatch {
            try Self.renderBatch(
                from: first, count: min(batchSize, frameCount - first), pool: bufferPool,
                clock: clock, draw: draw)
        }

        // Compositing and appending are pipelined: while one batch feeds the
        // (mostly encoder-bound) append loop, the next is already being
        // drawn, at the cost of keeping two batches of buffers alive.
        var waitStarted = ContinuousClock.now
        var current = frameCount > 0 ? try batch(from: 0) : nil
        stats.drawWait += waitStarted.duration(to: .now)
        var windowStarted = ContinuousClock.now
        while let currentBatch = current {
            // Let a front end's Cancel button take effect between batches.
            try Task.checkCancellation()
            let nextIndex = currentBatch.firstIndex + currentBatch.buffers.count
            async let next: FrameBatch? =
                nextIndex < frameCount ? try batch(from: nextIndex) : nil

            // Append in order.
            for (slot, buffer) in currentBatch.buffers.enumerated() {
                if !input.isReadyForMoreMediaData {
                    waitStarted = ContinuousClock.now
                    while !input.isReadyForMoreMediaData {
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    stats.encoderWait += waitStarted.duration(to: .now)
                }
                let frameIndex = currentBatch.firstIndex + slot
                let time = CMTime(value: CMTimeValue(frameIndex), timescale: framesPerSecond)
                let appendStarted = ContinuousClock.now
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw AlphaMovieWriterError.appendFailed(
                        frameIndex: frameIndex,
                        reason: writer.error?.localizedDescription ?? "unknown error")
                }
                stats.appendTime += appendStarted.duration(to: .now)
                stats.frames = frameIndex + 1
                if stats.frames % stats.windowSize == 0 {
                    let now = ContinuousClock.now
                    stats.windowSeconds.append(windowStarted.duration(to: now).seconds)
                    windowStarted = now
                }
                progress(frameIndex + 1)
            }

            waitStarted = ContinuousClock.now
            current = try await next
            stats.drawWait += waitStarted.duration(to: .now)
        }

        input.markAsFinished()
        let finishStarted = ContinuousClock.now
        await writer.finishWriting()
        stats.finishTime = finishStarted.duration(to: .now)

        if writer.status != .completed {
            throw AlphaMovieWriterError.finishFailed(
                writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
        stats.drawTime = clock.total
        stats.wall = started.duration(to: .now)
        return stats
    }

    /// Draws `frameCount` frames exactly as `write` does, batch by batch,
    /// but discards them instead of encoding: the drawing side's throughput
    /// on its own, for benchmarking.
    func drawOnly(
        frameCount: Int, drawFrame: (Int, CGContext) -> Void
    ) throws -> AlphaMovieWriterStats {
        let started = ContinuousClock.now
        var stats = AlphaMovieWriterStats(windowSize: statsWindowSize)

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            nil, nil, pixelBufferAttributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw AlphaMovieWriterError.pixelBufferAllocationFailed(status)
        }

        let batchSize = max(1, concurrency)
        let clock = DrawClock()
        var windowStarted = ContinuousClock.now
        var first = 0
        while first < frameCount {
            let count = min(batchSize, frameCount - first)
            _ = try Self.renderBatch(
                from: first, count: count, pool: pool, clock: clock, draw: drawFrame)
            for frame in (first + 1)...(first + count) where frame % stats.windowSize == 0 {
                let now = ContinuousClock.now
                stats.windowSeconds.append(windowStarted.duration(to: now).seconds)
                windowStarted = now
            }
            first += count
        }
        stats.frames = frameCount
        stats.drawTime = clock.total
        stats.wall = started.duration(to: .now)
        stats.drawWait = stats.wall
        return stats
    }

    /// Composites `count` frames starting at `first` into freshly allocated
    /// buffers, in parallel. Each iteration writes only to its own buffer
    /// and `concurrentPerform` joins before returning, so the unsafe
    /// opt-outs below never actually share mutable state: CVPixelBuffer
    /// and the caller's closure aren't Sendable, but each buffer is touched
    /// by exactly one iteration, and `draw`'s contract (see `write`)
    /// requires it to tolerate concurrent calls with distinct contexts.
    private static func renderBatch(
        from first: Int, count: Int, pool: CVPixelBufferPool, clock: DrawClock,
        draw: (Int, CGContext) -> Void
    ) throws -> FrameBatch {
        // Allocate the whole batch up front so each worker owns one buffer.
        var batch: [CVPixelBuffer] = []
        batch.reserveCapacity(count)
        for _ in 0..<count {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw AlphaMovieWriterError.pixelBufferAllocationFailed(status)
            }
            batch.append(buffer)
        }

        nonisolated(unsafe) let buffers = batch
        nonisolated(unsafe) let draw = draw
        let failure = Mutex<(any Error)?>(nil)
        DispatchQueue.concurrentPerform(iterations: count) { slot in
            do {
                let drawStarted = ContinuousClock.now
                try withContext(over: buffers[slot]) { context in
                    draw(first + slot, context)
                }
                clock.add(drawStarted.duration(to: .now))
            } catch {
                failure.withLock { $0 = $0 ?? error }
            }
        }
        if let failure = failure.withLock({ $0 }) { throw failure }
        return FrameBatch(firstIndex: first, buffers: batch)
    }

    /// Runs `body` with a premultiplied BGRA context drawing straight into `buffer`.
    ///
    /// Compositing into the pixel buffer avoids the intermediate bitmap and the
    /// extra full-frame blit that copying an image in would cost.
    private static func withContext(
        over buffer: CVPixelBuffer,
        _ body: (CGContext) -> Void
    ) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(buffer),
            let context = CGContext(
                data: base,
                width: CVPixelBufferGetWidth(buffer),
                height: CVPixelBufferGetHeight(buffer),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else {
            throw AlphaMovieWriterError.contextCreationFailed
        }
        body(context)
    }
}
