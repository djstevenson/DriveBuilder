import AVKit
import DriveBuilder
import SwiftUI

/// In-app preview of a rendered clip. Alpha-channel components (dials,
/// annotations) composite over the player's black backing here, like they
/// would in QuickTime Player.
struct MoviePlayerView: View {
    let url: URL
    let title: String

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(.appHeadline)
                Text(url.lastPathComponent)
                    .font(.appCaption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
            VideoPlayer(player: player)
                .frame(minWidth: 960, minHeight: 540)
        }
        .task {
            // dials.mov may be a reference to chunk movies; read those from
            // wherever the journey now is (see `DialsMovie`).
            let asset: AVAsset =
                url.lastPathComponent == "dials.mov"
                ? ((try? await DialsMovie.asset(at: url)) ?? AVURLAsset(url: url))
                : AVURLAsset(url: url)
            let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause()
        }
    }
}
