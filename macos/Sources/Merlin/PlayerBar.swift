import MerlinCore
import SwiftUI

/// What's playing, at the bottom of the window.
struct PlayerBar: View {
  private static let titleWidth: CGFloat = 220
  private static let playWidth: CGFloat = 24
  private static let elapsedWidth: CGFloat = 52
  /// Wider: it starts with a minus sign.
  private static let remainingWidth: CGFloat = 58

  @Environment(AppModel.self) private var app
  @ViewState private var scrubbing: Double?

  var body: some View {
    let player = app.player
    if let track = player.current, let library = app.library {
      HStack(spacing: Layout.Spacing.medium) {
        LocalCover(
          url: (track.cover ?? player.folder?.cover).map(library.url), symbol: "music.note", size: Layout.Cover.player,
          version: app.libraryVersion)
        VStack(alignment: .leading, spacing: Layout.Spacing.line) {
          Text(track.title).lineLimit(1).font(.callout.weight(.medium))
          Text([track.artist, player.folder?.title].compactMap { $0 }.joined(separator: " — "))
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: Self.titleWidth, alignment: .leading)

        HStack(spacing: Layout.Spacing.header) {
          Button {
            player.previous()
          } label: {
            Image(systemName: "backward.fill")
          }
          .help("Previous (⌘←)")
          Button {
            player.toggle()
          } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title2).frame(width: Self.playWidth)
          }
          .help(player.isPlaying ? "Pause" : "Play")
          Button {
            player.next()
          } label: {
            Image(systemName: "forward.fill")
          }
          .disabled(!player.hasNext)
          .help("Next (⌘→)")
        }
        .buttonStyle(.borderless)

        Text(Self.clock(scrubbing ?? player.time)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
          .frame(width: Self.elapsedWidth, alignment: .trailing)
        Slider(
          value: Binding(get: { scrubbing ?? player.time }, set: { scrubbing = $0 }),
          in: 0...max(player.duration, 1)
        ) { editing in
          if !editing, let t = scrubbing {
            player.seek(to: t)
            scrubbing = nil
          }
        }
        .controlSize(.small)
        .disabled(player.duration <= 0)
        Text("-" + Self.clock(max(0, player.duration - (scrubbing ?? player.time))))
          .font(.caption).monospacedDigit().foregroundStyle(.secondary)
          .frame(width: Self.remainingWidth, alignment: .leading)

        Text("\(player.index + 1)/\(player.queue.count)").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
        Button {
          player.stop()
        } label: {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .help("Stop")
      }
      .padding(.horizontal, Layout.Spacing.medium)
      .padding(.vertical, Layout.Spacing.small)
      .background(.bar)
      .overlay(alignment: .top) { Divider() }
    }
  }

  static func clock(_ seconds: Double) -> String {
    let s = Int(seconds.rounded(.down))
    let (hours, minutes, seconds) = CatalogFormat.parts(s)
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%d:%02d", minutes, seconds)
  }
}
