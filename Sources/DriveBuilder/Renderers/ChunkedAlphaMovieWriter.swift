import CoreGraphics
import Foundation
import Synchronization

/// Writes one sequence of frames as several movies at once: contiguous
/// chunks of the frame range, each through its own `AlphaMovieWriter`.
///
/// A single writer is limited by one hardware ProRes encoder, and an M1
/// Ultra has four; separate writers can each get one. Every chunk starts
/// at time zero in its own file, and the files are meant to be played back
/// to back (nothing joins them), so each frame is written to disk once.
///
/// Used for dials.mov (see `DialsMovie`); measured in
/// docs/dials-performance-plan.md, E4.
struct ChunkedAlphaMovieWriter {
    /// One per chunk, in playback order.
    let urls: [URL]
    let width: Int
    let height: Int
    let framesPerSecond: Int32

    /// Frames composited at once, across all chunks; each chunk's writer
    /// gets an equal share.
    var concurrency: Int = ProcessInfo.processInfo.activeProcessorCount

    /// Frames per window in the combined stats' `windowSeconds`, counting
    /// frames finished by any chunk.
    var statsWindowSize = 10_000

    /// The frame range split into `chunks` contiguous, near-equal parts.
    static func chunkRanges(frameCount: Int, chunks: Int) -> [Range<Int>] {
        let chunks = max(1, min(chunks, frameCount))
        return (0..<chunks).map { index in
            (index * frameCount / chunks)..<((index + 1) * frameCount / chunks)
        }
    }

    /// Writes `frameCount` frames split across `urls`. `drawFrame` gets
    /// the frame's index in the whole sequence, with the same contract as
    /// `AlphaMovieWriter.write`. Returns stats for the whole write (waits
    /// and times summed over the chunks' writers) and for each chunk.
    ///
    /// `progress` gets the number of frames finished across all chunks,
    /// from whichever chunk's task finished one.
    func write(
        frameCount: Int,
        progress: (@Sendable (Int) -> Void)? = nil,
        drawFrame: @escaping (Int, CGContext) -> Void
    ) async throws -> (combined: AlphaMovieWriterStats, chunks: [AlphaMovieWriterStats]) {
        let started = ContinuousClock.now
        let ranges = Self.chunkRanges(frameCount: frameCount, chunks: urls.count)
        let perChunkConcurrency = max(1, concurrency / ranges.count)

        // Frames finished across every chunk, for the combined windows.
        let windowSize = statsWindowSize
        let windows = WindowCounter(size: statsWindowSize, started: started)

        // The caller's closure isn't Sendable, but its contract (see
        // `AlphaMovieWriter.write`) already requires tolerating concurrent
        // calls with distinct contexts, which is all the chunks add.
        nonisolated(unsafe) let draw = drawFrame
        let chunkStats = try await withThrowingTaskGroup(
            of: (Int, AlphaMovieWriterStats).self
        ) { group in
            for (index, range) in ranges.enumerated() {
                var writer = AlphaMovieWriter(
                    url: urls[index], width: width, height: height,
                    framesPerSecond: framesPerSecond)
                writer.concurrency = perChunkConcurrency
                writer.statsWindowSize = windowSize
                let chunkWriter = writer
                group.addTask {
                    var last = 0
                    let stats = try await chunkWriter.write(
                        frameCount: range.count,
                        progress: { done in
                            let total = windows.add(done - last)
                            last = done
                            progress?(total)
                        },
                        drawFrame: { index, context in
                            draw(range.lowerBound + index, context)
                        })
                    return (index, stats)
                }
            }
            var results = [AlphaMovieWriterStats](
                repeating: AlphaMovieWriterStats(), count: ranges.count)
            for try await (index, stats) in group {
                results[index] = stats
            }
            return results
        }

        var combined = AlphaMovieWriterStats(windowSize: windowSize)
        combined.frames = frameCount
        for stats in chunkStats {
            combined.encoderWait += stats.encoderWait
            combined.drawWait += stats.drawWait
            combined.appendTime += stats.appendTime
            combined.drawTime += stats.drawTime
            combined.finishTime += stats.finishTime
        }
        combined.windowSeconds = windows.seconds
        combined.wall = started.duration(to: .now)
        return (combined, chunkStats)
    }
}

/// Times windows of frames finished by any of several concurrent writers.
private final class WindowCounter: Sendable {
    private struct State {
        var done = 0
        var windowStarted: ContinuousClock.Instant
        var seconds: [Double] = []
    }

    private let size: Int
    private let state: Mutex<State>

    init(size: Int, started: ContinuousClock.Instant) {
        self.size = size
        state = Mutex(State(windowStarted: started))
    }

    /// Adds frames just finished; returns the total finished so far.
    @discardableResult
    func add(_ frames: Int) -> Int {
        state.withLock { state in
            for _ in 0..<max(0, frames) {
                state.done += 1
                if state.done % size == 0 {
                    let now = ContinuousClock.now
                    state.seconds.append(state.windowStarted.duration(to: now).seconds)
                    state.windowStarted = now
                }
            }
            return state.done
        }
    }

    var seconds: [Double] { state.withLock { $0.seconds } }
}
