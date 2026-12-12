import ArgumentParser
import CoreGraphics
import Darwin
import Foundation

extension DriveBuilder {
    /// Times the dials render's drawing and encoding, separately and
    /// together, for the experiments in docs/dials-performance-plan.md.
    ///
    /// The artwork (including the Mapnik tiles) is built once, then each
    /// mode runs `--repeats` times, interleaved (draw, encode, full, draw,
    /// ...), so slow drift such as thermal back-off affects every mode
    /// alike. Each run prints a summary and appends a row to
    /// `benchmarks.csv` in the output directory.
    struct DialsBenchmark: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "dials-benchmark",
            abstract: "Time the dials render's drawing and encoding.",
            discussion: """
                Modes: draw (draw frames, no encoder), encode (encode a ring of \
                pre-drawn frames, so drawing costs only a blit), full (the real \
                render). Output defaults to the internal SSD; movies are deleted \
                after each run unless --keep is given.
                """,
            shouldDisplay: false)

        enum Mode: String, CaseIterable, ExpressibleByArgument {
            case draw, encode, full
        }

        @OptionGroup var telemetry: TelemetryOptions

        @OptionGroup var map: MapOptions

        @Option(help: "Frames to render, or \"all\" for the rest of the drive.")
        var frames = "10000"

        @Option(help: "The drive frame to start from.")
        var start = 0

        @Option(
            parsing: .upToNextOption,
            help: "Modes to run, in order within each repeat: draw, encode, full.")
        var modes: [Mode] = Mode.allCases

        @Option(help: "How many times to run each mode.")
        var repeats = 3

        @Option(help: "Frames composited at once (the writer's batch size).")
        var drawConcurrency = ProcessInfo.processInfo.activeProcessorCount

        @Option(
            parsing: .upToNextOption,
            help: "Concurrent writer counts to try in turn (encode and full modes); each writer writes a contiguous chunk to its own movie.")
        var writers: [Int] = [1]

        @Option(help: "Frames per throughput window, to spot slowdowns over a run.")
        var window = 10_000

        @Option(help: "Where to write the movies and benchmarks.csv.")
        var output = Self.defaultOutputDirectory

        @Option(help: "A note for this configuration, recorded in the CSV.")
        var label = "baseline"

        @Option(help: "Process name whose CPU time is also measured, e.g. an encoder service.")
        var watchProcess = "VTEncoderXPCService"

        @Option(
            help: "Encode mode's ring: frames between the pre-drawn frames; 0 spreads them evenly over the whole range.")
        var ringStride = 1

        @Flag(help: "Keep each full-mode movie rather than deleting it after measuring.")
        var keep = false

        static var defaultOutputDirectory: String {
            FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Caches/DriveBuilder/DialsBenchmark")
                .path(percentEncoded: false)
        }

        func validate() throws {
            if frames != "all", (Int(frames) ?? 0) <= 0 {
                throw ValidationError("--frames must be a positive number or \"all\".")
            }
            if repeats < 1 { throw ValidationError("--repeats must be at least 1.") }
            if start < 0 { throw ValidationError("--start can't be negative.") }
            if ringStride < 0 { throw ValidationError("--ring-stride can't be negative.") }
            if writers.isEmpty || writers.contains(where: { $0 < 1 }) { throw ValidationError("--writers must be at least 1.") }
            if drawConcurrency < 1 { throw ValidationError("--draw-concurrency must be at least 1.") }
        }

        mutating func run() async throws {
            var journeyRenderer = JourneyRenderer(
                journeyID: telemetry.journeyID,
                databasePath: try TelemetryOptions.databasePath())
            journeyRenderer.mapDirectory = map.mapDirectory
            let renderer = try journeyRenderer.dialsRenderer()

            let allFrames = renderer.expandedRecords
            guard start < allFrames.count else {
                throw ValidationError("--start is past the drive's \(allFrames.count) frames.")
            }
            var frameRecords = Array(allFrames[start...])
            if let limit = Int(frames), limit < frameRecords.count {
                frameRecords = Array(frameRecords.prefix(limit))
            }
            let frameCount = frameRecords.count

            let outputDirectory = URL(filePath: output)
            try FileManager.default.createDirectory(
                at: outputDirectory, withIntermediateDirectories: true)
            try FileManager.default.excludeFromBackup(outputDirectory)

            print(
                "dials-benchmark: journey \(telemetry.journeyID), \(frameCount) of "
                    + "\(allFrames.count) frames from \(start), \(renderer.width)x\(renderer.height), "
                    + "\(drawConcurrency)-way drawing, writers \(writers.map(String.init).joined(separator: "/")), output \(output)")

            let setupStarted = ContinuousClock.now
            let artwork = try renderer.makeArtwork(frames: frameRecords)
            print(String(format: "  artwork ready in %.1fs", setupStarted.duration(to: .now).seconds))

            // Encode mode's frames: real frames drawn once up front, so the
            // encoder sees representative content. Consecutive by default:
            // the encoder turns out to be faster when each frame resembles
            // the one before, as in a real render.
            var ring: [CGImage] = []
            if modes.contains(.encode) {
                let ringSize = min(64, frameCount)
                let stride = ringStride == 0 ? frameCount / ringSize : ringStride
                let context = try LayerCompositor.bitmapContext(
                    width: renderer.width, height: renderer.height)
                for slot in 0..<ringSize {
                    renderer.draw(
                        frameIndex: min(slot * stride, frameCount - 1), into: context, artwork: artwork)
                    guard let image = context.makeImage() else {
                        throw SVGRasterizerError.contextUnavailable
                    }
                    ring.append(image)
                }
            }

            let csv = CSVLog(url: outputDirectory.appending(path: "benchmarks.csv"))
            for repeatIndex in 1...repeats {
                for mode in modes {
                    // Drawing alone doesn't involve writers.
                    for writerCount in mode == .draw ? [1] : writers {
                        let result = try await measure(
                            mode: mode, writerCount: writerCount, renderer: renderer,
                            artwork: artwork, frameCount: frameCount, ring: ring,
                            outputDirectory: outputDirectory)
                        report(result, mode: mode, run: repeatIndex)
                        try csv.append(row(for: result, mode: mode, run: repeatIndex))
                    }
                }
            }
            print("  results appended to \(csv.url.path(percentEncoded: false))")
        }

        // MARK: - Measuring

        struct Result {
            var stats: AlphaMovieWriterStats
            var processCPU: Duration
            var watchedCPU: Duration
            var bytes: Int64?
            var thermalState: ProcessInfo.ThermalState
            var writers: Int
        }

        private func measure(
            mode: Mode, writerCount: Int, renderer: TelemetryVideoRenderer,
            artwork: TelemetryVideoRenderer.Artwork, frameCount: Int, ring: [CGImage],
            outputDirectory: URL
        ) async throws -> Result {
            // One movie, or one per chunk with --writers.
            let urls =
                writerCount == 1
                ? [outputDirectory.appending(path: "benchmark-\(mode.rawValue).mov")]
                : (0..<writerCount).map {
                    outputDirectory.appending(path: "benchmark-\(mode.rawValue).\($0).mov")
                }
            var writer = AlphaMovieWriter(
                url: urls[0], width: renderer.width, height: renderer.height,
                framesPerSecond: ProgressMapZoomedRenderer.framesPerSecond)
            writer.concurrency = drawConcurrency
            writer.statsWindowSize = window
            var chunked = ChunkedAlphaMovieWriter(
                urls: urls, width: renderer.width, height: renderer.height,
                framesPerSecond: ProgressMapZoomedRenderer.framesPerSecond)
            chunked.concurrency = drawConcurrency
            chunked.statsWindowSize = window

            // Encode mode's frames cost only a blit, from the ring.
            let bounds = CGRect(x: 0, y: 0, width: renderer.width, height: renderer.height)
            let drawFrame: (Int, CGContext) -> Void =
                mode == .encode
                ? { index, context in
                    context.setBlendMode(.copy)
                    context.draw(ring[index % ring.count], in: bounds)
                }
                : { index, context in
                    renderer.draw(frameIndex: index, into: context, artwork: artwork)
                }

            let thermalState = ProcessInfo.processInfo.thermalState
            let cpuBefore = CPUTime.ofThisProcess()
            let watchedBefore = CPUTime.ofProcesses(named: watchProcess)

            let stats: AlphaMovieWriterStats
            var chunkStats: [AlphaMovieWriterStats] = []
            switch mode {
            case .draw:
                stats = try writer.drawOnly(frameCount: frameCount, drawFrame: drawFrame)
            case .encode, .full:
                if writerCount == 1 {
                    stats = try await writer.write(frameCount: frameCount, drawFrame: drawFrame)
                } else {
                    (stats, chunkStats) = try await chunked.write(
                        frameCount: frameCount, drawFrame: drawFrame)
                }
            }

            let processCPU = CPUTime.ofThisProcess() - cpuBefore
            // A service that started or exited mid-run would skew this;
            // clamp rather than report negative time.
            let watchedCPU = max(.zero, CPUTime.ofProcesses(named: watchProcess) - watchedBefore)

            var bytes: Int64?
            if mode != .draw {
                var total: Int64 = 0
                for url in urls {
                    let size = try FileManager.default.attributesOfItem(
                        atPath: url.path(percentEncoded: false))[.size] as? NSNumber
                    total += size?.int64Value ?? 0
                    if !keep { try FileManager.default.removeItem(at: url) }
                }
                bytes = total
            }
            for (index, chunk) in chunkStats.enumerated() {
                print(
                    String(
                        format: "    chunk %d: %d frames in %.1fs = %.0f fps; encoder wait %.1fs, "
                            + "draw wait %.1fs",
                        index, chunk.frames, chunk.wall.seconds, chunk.framesPerSecond,
                        chunk.encoderWait.seconds, chunk.drawWait.seconds))
            }
            return Result(
                stats: stats, processCPU: processCPU, watchedCPU: watchedCPU, bytes: bytes,
                thermalState: thermalState, writers: writerCount)
        }

        // MARK: - Reporting

        private func report(_ result: Result, mode: Mode, run: Int) {
            let stats = result.stats
            let wall = stats.wall.seconds
            var line = String(
                format: "  %@ x%d #%d: %d frames in %.1fs = %.0f fps; waits: encoder %.1fs, draw %.1fs; "
                    + "append %.1fs, finish %.1fs; drawing %.1f cores; process %.1f cores, %@ %.1f cores",
                mode.rawValue, result.writers, run, stats.frames, wall, stats.framesPerSecond,
                stats.encoderWait.seconds, stats.drawWait.seconds, stats.appendTime.seconds,
                stats.finishTime.seconds, stats.drawTime.seconds / wall,
                result.processCPU.seconds / wall, watchProcess, result.watchedCPU.seconds / wall)
            if let bytes = result.bytes {
                line += String(format: "; %.2f MB/frame", Double(bytes) / Double(max(stats.frames, 1)) / 1e6)
            }
            if result.thermalState != .nominal {
                line += "; thermal state \(Self.name(of: result.thermalState))"
            }
            print(line)
            if stats.windowSeconds.count >= 3 {
                let rates = stats.windowSeconds.map { String(format: "%.0f", Double(stats.windowSize) / $0) }
                print("    fps per \(stats.windowSize) frames: \(rates.joined(separator: " "))")
            }
        }

        private func row(for result: Result, mode: Mode, run: Int) -> [String] {
            let stats = result.stats
            let wall = stats.wall.seconds
            let windowRates = stats.windowSeconds.map { Double(stats.windowSize) / $0 }
            func number(_ value: Double, _ digits: Int = 2) -> String {
                String(format: "%.\(digits)f", value)
            }
            return [
                Date.now.formatted(.iso8601),
                String(telemetry.journeyID),
                label,
                mode.rawValue,
                String(run),
                String(start),
                String(stats.frames),
                String(result.writers),
                String(drawConcurrency),
                number(wall),
                number(stats.framesPerSecond, 1),
                number(stats.encoderWait.seconds),
                number(stats.drawWait.seconds),
                number(stats.appendTime.seconds),
                number(stats.drawTime.seconds),
                number(stats.finishTime.seconds),
                number(result.processCPU.seconds / wall),
                number(result.watchedCPU.seconds / wall),
                result.bytes.map { number(Double($0) / Double(max(stats.frames, 1))  / 1e6, 3) } ?? "",
                windowRates.min().map { number($0, 0) } ?? "",
                windowRates.max().map { number($0, 0) } ?? "",
                windowRates.last.map { number($0, 0) } ?? "",
                Self.name(of: result.thermalState),
                output,
            ]
        }

        private static func name(of state: ProcessInfo.ThermalState) -> String {
            switch state {
            case .nominal: "nominal"
            case .fair: "fair"
            case .serious: "serious"
            case .critical: "critical"
            @unknown default: "unknown"
            }
        }
    }
}

/// Appends rows to a CSV file, writing the header first if it's new.
private struct CSVLog {
    let url: URL

    static let header = [
        "date", "journey", "label", "mode", "run", "start", "frames", "writers", "draw_concurrency", "wall_s",
        "fps", "encoder_wait_s", "draw_wait_s", "append_s", "draw_cpu_s", "finish_s",
        "process_cores", "watched_cores", "mb_per_frame", "window_fps_min", "window_fps_max",
        "window_fps_last", "thermal", "output",
    ]

    func append(_ fields: [String]) throws {
        let path = url.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            try (Self.line(Self.header)).write(to: url, atomically: true, encoding: .utf8)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(Self.line(fields).utf8))
    }

    private static func line(_ fields: [String]) -> String {
        fields.map { field in
            field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" })
                ? "\"\(field.replacing("\"", with: "\"\""))\"" : field
        }
        .joined(separator: ",") + "\n"
    }
}

/// CPU time (user plus system) used by processes, for working out how
/// many cores a run kept busy.
private enum CPUTime {
    static func ofThisProcess() -> Duration {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return duration(usage.ru_utime) + duration(usage.ru_stime)
    }

    /// The summed CPU time of every running process with this name, such
    /// as the out-of-process VideoToolbox encoder service.
    static func ofProcesses(named name: String) -> Duration {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(
            proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        var total = Duration.zero
        for pid in pids.prefix(max(0, count)) where pid > 0 {
            var nameBuffer = [CChar](repeating: 0, count: 256)
            let length = Int(proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)))
            guard length > 0,
                String(decoding: nameBuffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    == name
            else { continue }
            var info = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard status == 0 else { continue }
            total += machTime(info.ri_user_time) + machTime(info.ri_system_time)
        }
        return total
    }

    private static func duration(_ time: timeval) -> Duration {
        .seconds(Int64(time.tv_sec)) + .microseconds(Int64(time.tv_usec))
    }

    /// `proc_pid_rusage` reports CPU times in Mach absolute time units,
    /// not nanoseconds, on Apple silicon.
    private static func machTime(_ value: UInt64) -> Duration {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nanoseconds = Double(value) * Double(timebase.numer) / Double(timebase.denom)
        return .nanoseconds(Int64(nanoseconds))
    }
}
