import ArgumentParser
import Foundation

extension DriveBuilder {
    struct Dials: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Build the combined telemetry video for a journey.",
            discussion: "Composites every dial into dials.mov, frame by frame (written as "
                + "--writers chunk movies in dials-chunks/ at once, which dials.mov plays in order), "
                + "rather than writing each dial's movie separately; use the individual "
                + "dial commands to inspect one dial on its own. Run RouteMap separately "
                + "for the route summary clip. Renders at a fixed 30 fps, interpolating "
                + "telemetry sampled at 10 Hz; the --fps option does not apply.")

        @OptionGroup var telemetry: TelemetryOptions

        @OptionGroup var video: VideoOptions

        @OptionGroup var map: MapOptions

        @Option(
            help: "Movies to write at once, each on its own hardware encoder; dials.mov then plays them in order. 1 writes a single file.")
        var writers = DialsMovie.defaultWriterCount

        func validate() throws {
            // The composite's layout derives the inter-dial gap from the two
            // default edge lengths; a single override can't describe both.
            if writers < 1 { throw ValidationError("--writers must be at least 1.") }
            if video.pixelSize != nil {
                throw ValidationError(
                    "--size does not apply to the combined telemetry video; "
                        + "use the individual dial commands to render at another size.")
            }
        }

        mutating func run() async throws {
            var renderer = JourneyRenderer(
                journeyID: telemetry.journeyID,
                databasePath: try TelemetryOptions.databasePath())
            renderer.frameLimit = video.frameLimit
            renderer.mapDirectory = map.mapDirectory
            renderer.dialsWriterCount = writers
            _ = try await renderer.renderDials()
        }
    }
}
