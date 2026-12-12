import AVFoundation
import CoreGraphics
import Foundation
import Testing

@testable import DriveBuilder

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "dials-movie-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Grey level of frame `index`: distinct for every frame of a short movie.
private func level(_ index: Int) -> Double { Double(index * 6) / 255 }

private func drawLevel(_ index: Int, _ context: CGContext) {
    context.setFillColor(CGColor(gray: level(index), alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
}

/// The same frames as one single-file movie, to compare the chunked
/// playback against (grey is colour-converted on the way, so the decoded
/// levels aren't `level(index)` itself).
private func writeSingleFile(at url: URL, frameCount: Int) async throws {
    let writer = AlphaMovieWriter(url: url, width: 32, height: 32, framesPerSecond: 30)
    try await writer.write(frameCount: frameCount, drawFrame: drawLevel)
}

/// Writes `frameCount` frames as `chunks` chunk movies plus dials.mov,
/// each frame a flat grey of `level(index)`.
private func writeChunkedDials(at dialsURL: URL, frameCount: Int, chunks count: Int) async throws {
    let chunks = DialsMovie.chunkURLs(beside: dialsURL, count: count)
    try FileManager.default.createDirectory(
        at: DialsMovie.chunkDirectory(beside: dialsURL), withIntermediateDirectories: true)
    let writer = ChunkedAlphaMovieWriter(urls: chunks, width: 32, height: 32, framesPerSecond: 30)
    _ = try await writer.write(frameCount: frameCount, drawFrame: drawLevel)
    try await DialsMovie.writeReference(to: dialsURL, chunks: chunks)
}

/// The grey level (0...255) of frame `index` of `asset`.
private func grey(of asset: AVAsset, frame index: Int) async throws -> Int {
    // Test-only: each generator is used by just this call.
    nonisolated(unsafe) let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    // Mid-frame, so rounding can't land on a neighbour.
    let time = CMTime(value: CMTimeValue(index * 2 + 1), timescale: 60)
    let image = try await generator.image(at: time).image
    let context = try LayerCompositor.bitmapContext(width: 1, height: 1)
    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    return Int(pixel[1])
}

@Test func chunkRangesCoverTheFramesContiguously() {
    for (frames, chunks) in [(10, 4), (116_659, 4), (3, 4), (7, 1), (240, 2)] {
        let ranges = ChunkedAlphaMovieWriter.chunkRanges(frameCount: frames, chunks: chunks)
        #expect(ranges.count == min(chunks, frames))
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == frames)
        #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        #expect(ranges.allSatisfy { !$0.isEmpty })
    }
}

@Test func existingChunksAreOrderedByNumberNotName() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dialsURL = directory.appending(path: "dials.mov")
    let chunkDirectory = DialsMovie.chunkDirectory(beside: dialsURL)
    try FileManager.default.createDirectory(at: chunkDirectory, withIntermediateDirectories: true)
    for name in ["dials.10.mov", "dials.2.mov", "dials.0.mov", "dials.1.mov", "notes.txt", ".DS_Store"] {
        FileManager.default.createFile(atPath: chunkDirectory.appending(path: name).path, contents: nil)
    }
    #expect(
        DialsMovie.existingChunks(beside: dialsURL).map(\.lastPathComponent)
            == ["dials.0.mov", "dials.1.mov", "dials.2.mov", "dials.10.mov"])
}

@Test(.timeLimit(.minutes(1)))
func chunksPlayBackToBackThroughTheReferenceMovie() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dialsURL = directory.appending(path: "dials.mov")
    try await writeChunkedDials(at: dialsURL, frameCount: 40, chunks: 4)
    let single = AVURLAsset(url: directory.appending(path: "single.mov"))
    try await writeSingleFile(at: single.url, frameCount: 40)

    // The reference movie is tiny: it only points at the chunks.
    let size = try #require(
        try FileManager.default.attributesOfItem(atPath: dialsURL.path)[.size] as? Int)
    #expect(size < 100_000)

    for asset in [AVURLAsset(url: dialsURL), try await DialsMovie.asset(at: dialsURL)] {
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 40.0 / 30) < 0.001)
        // Either side of each chunk boundary (every 10 frames).
        for index in [0, 9, 10, 19, 20, 29, 30, 39] {
            let expected = try await grey(of: single, frame: index)
            let actual = try await grey(of: asset, frame: index)
            #expect(actual == expected, "frame \(index): \(actual), expected \(expected)")
        }
    }
}

@Test(.timeLimit(.minutes(1)))
func aMovedJourneyStillPlaysAndItsReferenceMovieIsRepaired() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = directory.appending(path: "before")
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
    try await writeChunkedDials(
        at: original.appending(path: "dials.mov"), frameCount: 20, chunks: 2)
    let single = AVURLAsset(url: directory.appending(path: "single.mov"))
    try await writeSingleFile(at: single.url, frameCount: 20)
    let expected = try await grey(of: single, frame: 15)

    // Pretend the render happened a while ago: the repair must keep this.
    let renderedAt = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes(
        [.modificationDate: renderedAt],
        ofItemAtPath: original.appending(path: "dials.mov").path)

    let moved = directory.appending(path: "after, moved")
    try FileManager.default.moveItem(at: original, to: moved)
    let dialsURL = moved.appending(path: "dials.mov")

    // Read from the chunks where they are now.
    let asset = try await DialsMovie.asset(at: dialsURL)
    #expect(try await grey(of: asset, frame: 15) == expected)

    // ...and dials.mov now points there too, for other players.
    let header = try Data(contentsOf: dialsURL)
    let chunkURL = DialsMovie.chunkURLs(beside: dialsURL, count: 2)[0]
    #expect(header.range(of: Data(chunkURL.absoluteURL.absoluteString.utf8)) != nil)
    #expect(try await grey(of: AVURLAsset(url: dialsURL), frame: 15) == expected)
    let modified = try FileManager.default.attributesOfItem(atPath: dialsURL.path)[.modificationDate]
    #expect(modified as? Date == renderedAt)
}

@Test func aSingleFileRenderIsUsedAsIs() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dialsURL = directory.appending(path: "dials.mov")
    let asset = try await DialsMovie.asset(at: dialsURL)
    #expect((asset as? AVURLAsset)?.url == dialsURL)
}

@Test(.timeLimit(.minutes(1)))
func removingOutputsTakesTheReferenceMovieAndItsChunks() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dialsURL = directory.appending(path: "dials.mov")
    try await writeChunkedDials(at: dialsURL, frameCount: 8, chunks: 2)

    try DialsMovie.removeOutputs(at: dialsURL)
    #expect(!FileManager.default.fileExists(atPath: dialsURL.path))
    #expect(!FileManager.default.fileExists(atPath: DialsMovie.chunkDirectory(beside: dialsURL).path))
    // Nothing there is fine too.
    try DialsMovie.removeOutputs(at: dialsURL)
}
