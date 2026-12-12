import AVFoundation
import Foundation

/// dials.mov as several chunk movies, written concurrently so each can use
/// its own hardware ProRes encoder (see `ChunkedAlphaMovieWriter`), plus a
/// small QuickTime reference movie that plays them in order.
///
/// On disk, beside each other in the journey's output directory:
///
///     dials.mov                  reference movie, a few KB
///     dials-chunks/dials.0.mov   the frames, in order
///     dials-chunks/dials.1.mov
///     ...
///
/// The reference movie keeps `dials.mov` meaningful to everything that
/// knows it by name — render records and staleness checks, Studio's
/// status grid and player, QuickTime Player — and is written last, so its
/// presence means the chunks are complete.
///
/// AVFoundation stores a reference movie's sources as *absolute* file
/// URLs, so moving a journey's folder (e.g. to the external drive) breaks
/// it. DriveBuilder therefore never relies on those references itself:
/// `asset(at:)` rebuilds the sequence in memory from the chunk files
/// beside `dials.mov`, wherever it now is, and rewrites a stale reference
/// movie (keeping its modification date, which render records track) so
/// other players work again too.
///
/// A dials.mov without a chunk folder is an older single-file render and
/// is used as is.
package enum DialsMovie {
    static let chunkDirectoryName = "dials-chunks"

    /// Concurrent writers for a dials render: four ProRes engines on an
    /// M1 Ultra; measured 2.42x faster than one on the internal SSD
    /// (docs/dials-performance-plan.md, E4).
    static let defaultWriterCount = 4

    static func chunkDirectory(beside dialsURL: URL) -> URL {
        dialsURL.deletingLastPathComponent().appending(
            path: chunkDirectoryName, directoryHint: .isDirectory)
    }

    /// Where `count` chunks of the movie at `dialsURL` are written.
    static func chunkURLs(beside dialsURL: URL, count: Int) -> [URL] {
        let directory = chunkDirectory(beside: dialsURL)
        let stem = dialsURL.deletingPathExtension().lastPathComponent
        return (0..<count).map { directory.appending(path: "\(stem).\($0).mov") }
    }

    /// The chunk files beside `dialsURL`, in playback order; empty for a
    /// single-file render (or none).
    static func existingChunks(beside dialsURL: URL) -> [URL] {
        let directory = chunkDirectory(beside: dialsURL)
        let stem = dialsURL.deletingPathExtension().lastPathComponent
        let names =
            (try? FileManager.default.contentsOfDirectory(
                atPath: directory.path(percentEncoded: false))) ?? []
        // "dials.<n>.mov", ordered by n rather than as strings, so a
        // tenth chunk wouldn't sort before the second.
        let indexed = names.compactMap { name -> (Int, String)? in
            guard name.hasPrefix(stem + "."), name.hasSuffix(".mov") else { return nil }
            let middle = name.dropFirst(stem.count + 1).dropLast(4)
            return Int(middle).map { ($0, name) }
        }
        return indexed.sorted { $0.0 < $1.0 }.map { directory.appending(path: $0.1) }
    }

    /// Deletes the movie at `dialsURL` and any chunks beside it, so a new
    /// render (or a cancelled one) never leaves a mix of old and new.
    static func removeOutputs(at dialsURL: URL) throws {
        let manager = FileManager.default
        for url in [dialsURL, chunkDirectory(beside: dialsURL)]
        where manager.fileExists(atPath: url.path(percentEncoded: false)) {
            try manager.removeItem(at: url)
        }
    }

    /// The chunks played back to back as one in-memory movie.
    static func sequence(of chunks: [URL]) async throws -> AVMutableMovie {
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        var track: AVMutableMovieTrack?
        for url in chunks {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else {
                throw DialsMovieError.noVideoTrack(url)
            }
            let range = try await source.load(.timeRange)
            if track == nil {
                movie.timescale = try await source.load(.naturalTimeScale)
                track = movie.addMutableTrack(
                    withMediaType: .video, copySettingsFrom: source, options: nil)
            }
            guard let track else { throw DialsMovieError.cannotAddTrack }
            // Referenced, not copied: the movie only points at the chunks.
            try track.insertTimeRange(
                range, of: source, at: track.timeRange.end, copySampleData: false)
        }
        return movie
    }

    /// Writes the reference movie playing `chunks` in order to `url`.
    static func writeReference(to url: URL, chunks: [URL]) async throws {
        let movie = try await sequence(of: chunks)
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: url)
        }
        try movie.writeHeader(to: url, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
    }

    /// dials.mov ready to read: the chunks beside it as one sequence, or
    /// the file itself for a single-file render. Repairs a reference movie
    /// left pointing at a folder the journey has since moved from.
    ///
    /// The sequence is a composition rather than an in-memory movie: an
    /// `AVMutableMovie` without a file fails (-12780) as the source of
    /// another composition, which is how the final video uses dials.mov.
    package static func asset(at dialsURL: URL) async throws -> AVAsset {
        let chunks = existingChunks(beside: dialsURL)
        guard !chunks.isEmpty else { return AVURLAsset(url: dialsURL) }
        let composition = AVMutableComposition()
        guard
            let track = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw DialsMovieError.cannotAddTrack }
        for url in chunks {
            // The composition keeps what it needs from each source once
            // inserted, but the track is only valid while its asset lives.
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else {
                throw DialsMovieError.noVideoTrack(url)
            }
            let range = try await source.load(.timeRange)
            try track.insertTimeRange(range, of: source, at: composition.duration)
            withExtendedLifetime(asset) {}
        }
        try? await repairReference(at: dialsURL, chunks: chunks)
        return composition
    }

    /// Rewrites the reference movie at `dialsURL` if it doesn't point at
    /// `chunks` where they are now, keeping its modification date so the
    /// render isn't mistaken for a new one.
    static func repairReference(at dialsURL: URL, chunks: [URL]) async throws {
        let path = dialsURL.path(percentEncoded: false)
        guard let first = chunks.first,
            let header = FileManager.default.contents(atPath: path)
        else { return }
        // The header stores each chunk's absolute URL as text, so finding
        // the first chunk's current URL means the references still hold.
        guard header.range(of: Data(first.absoluteURL.absoluteString.utf8)) == nil else { return }

        let modified = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate]
        try await writeReference(to: dialsURL, chunks: chunks)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        }
    }
}

enum DialsMovieError: Error, CustomStringConvertible {
    case noVideoTrack(URL)
    case cannotAddTrack

    var description: String {
        switch self {
        case .noVideoTrack(let url): "No video track in \(url.lastPathComponent)."
        case .cannotAddTrack: "Could not add a video track to the dials sequence."
        }
    }
}
