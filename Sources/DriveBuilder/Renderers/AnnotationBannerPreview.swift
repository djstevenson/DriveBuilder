import CoreGraphics
import Foundation

/// An annotation's banner as the final video shows it, for previewing over
/// the drive footage in Studio without rendering the movie: the banner's
/// frame at any moment of its run, and where it sits in the final frame.
///
/// The final video scales the front footage to fill its frame and pins the
/// banner, at its native size, `FinalVideoComposer.defaultEdgeInset` from
/// the frame's bottom-left corner (see `FinalVideoComposer`), so placing
/// `image(atSeconds:)` at `placementInFrame` over the same footage matches
/// it.
package final class AnnotationBannerPreview: @unchecked Sendable {
    // Immutable after init; the artwork is a CGImage.
    private let renderer: AnnotationRenderer
    private let artwork: AnnotationRenderer.Artwork

    /// The final video's frame: the 4K frame the route map sets, which the
    /// banner's width is laid out on (see `AnnotationRenderer.defaultWidth`).
    static let finalFrameSize = CGSize(width: 3840, height: 2160)

    /// The banner for `text`; nil for text with nothing to scroll.
    package init?(text: String) {
        let text = DriveBuilder.Annotations.normalizedText(text)
        guard !text.isEmpty else { return nil }
        renderer = AnnotationRenderer(text: text)
        guard let artwork = try? renderer.makeArtwork() else { return nil }
        self.artwork = artwork
    }

    /// How long the banner runs: from opening to the transparent frame
    /// after it closes.
    package var durationSeconds: Double { renderer.durationSeconds }

    /// Where the banner sits in the final frame, as fractions of the
    /// frame's width and height, measured from its top-left corner.
    package static var placementInFrame: CGRect {
        let frame = finalFrameSize
        let inset = FinalVideoComposer.defaultEdgeInset
        let width = Double(AnnotationRenderer.defaultWidth)
        let height = Double(AnnotationRenderer.defaultHeight)
        return CGRect(
            x: inset / frame.width, y: (frame.height - inset - height) / frame.height,
            width: width / frame.width, height: height / frame.height)
    }

    /// The banner's frame `seconds` into its run; nil outside it.
    package func image(atSeconds seconds: Double) -> CGImage? {
        guard seconds >= 0 else { return nil }
        let index = Int(seconds * Double(renderer.framesPerSecond))
        guard index < renderer.frameCount,
            let context = try? LayerCompositor.bitmapContext(
                width: renderer.width, height: renderer.height)
        else { return nil }
        renderer.draw(frameIndex: index, into: context, artwork: artwork)
        return context.makeImage()
    }
}
