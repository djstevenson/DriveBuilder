import ArgumentParser
import AVFoundation
import Foundation

extension DriveBuilder {
    /// Times the final video's export over a short stretch of the drive,
    /// in variants that change one thing at a time, to find what the
    /// export spends its time on.
    ///
    /// Each variant runs `--repeats` times, interleaved (a, b, a, b, ...),
    /// so slow drift affects every variant alike. Movies go to a scratch
    /// directory, never the journey's output, and are deleted after each
    /// run unless --keep is given.
    struct FinalBenchmark: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "final-benchmark",
            abstract: "Time the final video's export.",
            discussion: """
                Variants: chunked (dials.mov's chunks joined in memory, as a \
                real render reads them), file (dials.mov opened directly as \
                one movie, as an older single-file render was), and \
                either with -bare appended to leave out the camera slot's Core \
                Animation shadow and labels; chunked-prores, chunked-h264, \
                chunked-hevc4k and chunked-hevc1080 export with another \
                preset; chunked-composite (10-bit), chunked-composite8 and \
                chunked-compositebgra composite the frames without encoding \
                them. Findings: docs/dials-performance-plan.md.
                """,
            shouldDisplay: false)

        @OptionGroup var telemetry: TelemetryOptions

        @Option(help: "Drive seconds at which the timed stretch starts.")
        var at = 300.0

        @Option(help: "Drive seconds to export.")
        var seconds = 60.0

        @Option(parsing: .upToNextOption, help: "Variants to run, in order within each repeat.")
        var variants = ["chunked", "file", "chunked-bare"]

        @Option(help: "How many times to run each variant.")
        var repeats = 2

        @Option(help: "Where to write the movies.")
        var output = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Caches/DriveBuilder/FinalBenchmark")
            .path(percentEncoded: false)

        @Flag(help: "Keep each movie rather than deleting it after measuring.")
        var keep = false

        func validate() throws {
            if seconds <= 0 { throw ValidationError("--seconds must be positive.") }
            if at < 0 { throw ValidationError("--at can't be negative.") }
            if repeats < 1 { throw ValidationError("--repeats must be at least 1.") }
            let known = ["chunked", "file", "chunked-bare", "file-bare", "chunked-prores", "chunked-h264", "chunked-composite", "chunked-composite8", "chunked-compositebgra", "chunked-hevc4k", "chunked-hevc1080"]
            if let unknown = variants.first(where: { !known.contains($0) }) {
                throw ValidationError("Unknown variant \(unknown); use \(known.joined(separator: ", ")).")
            }
        }

        mutating func run() async throws {
            let renderer = JourneyRenderer(
                journeyID: telemetry.journeyID,
                databasePath: try TelemetryOptions.databasePath())
            let base = try renderer.finalComposer()

            let outputDirectory = URL(filePath: output)
            try FileManager.default.createDirectory(
                at: outputDirectory, withIntermediateDirectories: true)
            try FileManager.default.excludeFromBackup(outputDirectory)

            print(
                String(
                    format: "final-benchmark: journey %d, drive %.0f-%.0fs, variants %@, output %@",
                    telemetry.journeyID, at, at + seconds, variants.joined(separator: " "), output))

            var results: [String: [Double]] = [:]
            for run in 1...repeats {
                for variant in variants {
                    var composer = base
                    composer.exportDriveWindow = (at, seconds)
                    composer.cameraSlotOverlay = !variant.hasSuffix("-bare")
                    if variant.hasPrefix("file") { composer.dialsFileOverride = base.dialsURL }
                    if variant.hasSuffix("-prores") {
                        composer.exportPreset = AVAssetExportPresetAppleProRes422LPCM
                    }
                    composer.compositeOnly = variant.contains("-composite")
                    if variant.hasSuffix("-composite8") {
                        composer.compositePixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    }
                    if variant.hasSuffix("-compositebgra") {
                        composer.compositePixelFormat = kCVPixelFormatType_32BGRA
                    }
                    if variant.hasSuffix("-hevc1080") {
                        composer.exportPreset = AVAssetExportPresetHEVC1920x1080
                    }
                    if variant.hasSuffix("-hevc4k") {
                        composer.exportPreset = AVAssetExportPresetHEVC3840x2160
                    }
                    if variant.hasSuffix("-h264") {
                        composer.exportPreset = AVAssetExportPreset3840x2160
                    }
                    let url = outputDirectory.appending(path: "\(variant).\(run).mov")

                    let started = ContinuousClock.now
                    try await composer.writeMovie(to: url)
                    let wall = started.duration(to: .now) / .seconds(1)
                    if !keep { try? FileManager.default.removeItem(at: url) }

                    let fps = seconds * Double(base.framesPerSecond) / wall
                    results[variant, default: []].append(wall)
                    print(
                        String(
                            format: "final-benchmark: %@ #%d: %.1fs, %.0f fps, %.1fx real time",
                            variant, run, wall, fps, seconds / wall))
                }
            }

            print("final-benchmark: summary (mean wall seconds)")
            for variant in variants {
                let walls = results[variant] ?? []
                let mean = walls.reduce(0, +) / Double(max(walls.count, 1))
                print(
                    String(
                        format: "  %-14@ %.1fs  %.0f fps  [%@]", variant, mean,
                        seconds * Double(base.framesPerSecond) / mean,
                        walls.map { String(format: "%.1f", $0) }.joined(separator: " ")))
            }
        }
    }
}
