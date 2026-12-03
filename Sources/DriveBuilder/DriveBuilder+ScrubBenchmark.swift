import ArgumentParser
import AVFoundation
import Foundation

extension DriveBuilder {
    /// Times how quickly a journey's drive preview (see `DrivePreview`)
    /// answers the seeks a timeline makes - from far and near, exact and
    /// loose, single frame steps, across segment joins, and a simulated
    /// scrub - each measured until the decoded frame is available, not just
    /// until the seek returns. For deciding whether the timeline can scrub
    /// the original footage or needs a proxy.
    struct ScrubBenchmark: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "scrub-benchmark",
            abstract: "Time seeks and frame steps on a journey's drive preview.",
            shouldDisplay: false)

        @Option(help: "The journey to measure.")
        var journey: Int64

        @Option(help: "The telemetry database.")
        var database: String = TelemetryDatabase.sourceTreePath

        @Option(help: "How many seeks or steps each test makes.")
        var samples = 30

        mutating func run() async throws {
            let preview = try await JourneyLibrary(databasePath: database)
                .drivePreview(journeyID: journey)
            print(
                String(
                    format: "Drive preview: %.1fs, %d segment(s) starting at %@, %.3f fps.",
                    preview.duration, preview.segmentStarts.count,
                    preview.segmentStarts.map { String(format: "%.1fs", $0) }
                        .joined(separator: ", "),
                    preview.framesPerSecond))
            try await ScrubBench(preview: preview).runAll(samples: samples)
        }
    }
}

/// Drives an `AVPlayer` over a drive preview, with a video output attached
/// so it can tell when a frame has actually been decoded.
@MainActor
private final class ScrubBench {
    let preview: DrivePreview
    let item: AVPlayerItem
    let player: AVPlayer
    let output: AVPlayerItemVideoOutput
    var random = SplitMix64(seed: 2026)
    /// The item time of the frame last taken from the output: what a
    /// player would be showing.
    var shownFrame: CMTime?
    /// Seeks and steps that landed on the frame already shown, so had no
    /// new frame to wait for.
    var alreadyShown = 0

    init(preview: DrivePreview) {
        self.preview = preview
        // The decoder's native format, as a player layer would get, so the
        // timings don't include a conversion to RGB.
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        item = AVPlayerItem(asset: preview.asset)
        item.add(output)
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
    }

    func runAll(samples: Int) async throws {
        let ready = ContinuousClock.now
        while item.status != .readyToPlay {
            if item.status == .failed {
                throw RenderSetupError(
                    message: "The preview failed to load: \(String(describing: item.error)).")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        report("Ready to play", [ready.duration(to: .now)])
        _ = await seekAndWait(to: 1, tolerance: .zero)

        let duration = preview.duration
        let exact = CMTime.zero
        let loose = CMTime.positiveInfinity

        // Anywhere in the drive: jumping to an item, or clicking the ruler.
        let far = (0..<samples).map { _ in random.next(in: 1...(duration - 1)) }
        report("Far exact seek", await far.asyncMap { await seekAndWait(to: $0, tolerance: exact) })
        report("Far loose seek", await far.asyncMap { await seekAndWait(to: $0, tolerance: loose) })

        // Within a few seconds of the last: nudging while editing.
        var base = random.next(in: 60...(duration - 60))
        var near: [Duration] = []
        for _ in 0..<samples {
            base = min(max(base + random.next(in: -5...5), 1), duration - 1)
            near.append(await seekAndWait(to: base, tolerance: exact))
        }
        report("Near exact seek (\u{00B1}5s)", near)

        // Frame stepping, somewhere mid-drive.
        _ = await seekAndWait(to: random.next(in: 60...(duration - 60)), tolerance: exact)
        report("Step +1 frame", await (0..<samples).asyncMap { _ in await step(by: 1) })
        report("Step \u{2212}1 frame", await (0..<samples).asyncMap { _ in await step(by: -1) })

        // Across each join between segments, where the source file (or the
        // place in it) changes.
        for (index, join) in preview.segmentStarts.enumerated().dropFirst() {
            let frame = 1 / preview.framesPerSecond
            _ = await seekAndWait(to: join - 3 * frame, tolerance: exact)
            let forward = await (0..<6).asyncMap { _ in await step(by: 1) }
            let backward = await (0..<6).asyncMap { _ in await step(by: -1) }
            let landed = await [join - frame, join].asyncMap {
                await seekAndWait(to: $0, tolerance: exact)
            }
            report("Join \(index): steps forward over it", forward)
            report("Join \(index): steps back over it", backward)
            report("Join \(index): exact seeks either side", landed)
        }

        // A drag of the playhead: 60s of drive swept in 3s, each seek issued
        // once the last has delivered its frame (coalescing, as the timeline
        // will). Reports how many distinct frames the drag shows per second.
        // Seek latencies here include ones that landed on the frame already
        // shown, which cost only the seek.
        for (name, tolerance) in [("loose", loose), ("exact", exact)] {
            let from = random.next(in: 60...(duration - 120))
            let started = ContinuousClock.now
            let sweep = Duration.seconds(3)
            var frames = Set<CMTime>()
            var latencies: [Duration] = []
            while started.duration(to: .now) < sweep {
                let fraction = started.duration(to: .now) / sweep
                latencies.append(await seekAndWait(to: from + 60 * fraction, tolerance: tolerance))
                if let shownFrame { frames.insert(shownFrame) }
            }
            report("Scrub (\(name)): \(String(format: "%.1f", Double(frames.count) / 3)) frames/s", latencies)
        }
    }

    /// Seeks to `seconds` and waits for its frame; how long that took.
    func seekAndWait(to seconds: Double, tolerance: CMTime) async -> Duration {
        let started = ContinuousClock.now
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        _ = await player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
        await waitForFrame(at: item.currentTime())
        return started.duration(to: .now)
    }

    /// Steps `count` frames and waits for the new frame; how long that took.
    func step(by count: Int) async -> Duration {
        let started = ContinuousClock.now
        let before = item.currentTime()
        item.step(byCount: count)
        while item.currentTime() == before, started.duration(to: .now) < .seconds(5) {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(1))
        }
        await waitForFrame(at: item.currentTime())
        return started.duration(to: .now)
    }

    /// Waits (up to 3s, reporting if it gives up) until the video output
    /// has the frame for `time`, or returns at once if that frame is the
    /// one already shown - the output only hands over new frames.
    func waitForFrame(at time: CMTime) async {
        if let shownFrame, time >= shownFrame,
            time.seconds < shownFrame.seconds + 1 / preview.framesPerSecond - 0.001
        {
            alreadyShown += 1
            return
        }
        let started = ContinuousClock.now
        while started.duration(to: .now) < .seconds(3) {
            if output.hasNewPixelBuffer(forItemTime: time) {
                var display = CMTime.invalid
                _ = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &display)
                shownFrame = display
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        print(
            String(
                format: "  (no frame at %.4fs after 3s; showing %.4fs)", time.seconds,
                shownFrame?.seconds ?? -1))
    }

    func report(_ name: String, _ durations: [Duration]) {
        defer { alreadyShown = 0 }
        let ms = durations.map { $0 / .milliseconds(1) }.sorted()
        guard !ms.isEmpty else { return }
        func percentile(_ p: Double) -> Double { ms[min(ms.count - 1, Int(Double(ms.count) * p))] }
        print(
            String(
                format: "%-40@ median %6.1f ms  p90 %6.1f ms  max %6.1f ms  (n=%d%@)",
                name as NSString, percentile(0.5), percentile(0.9), ms.last!, ms.count,
                alreadyShown > 0 ? ", \(alreadyShown) already shown" as NSString : ""))
    }
}

/// A small seeded generator, so runs seek to the same places.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func next(in range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }
}

extension Sequence {
    fileprivate func asyncMap<T>(_ transform: (Element) async -> T) async -> [T] {
        var results: [T] = []
        for element in self { results.append(await transform(element)) }
        return results
    }
}
