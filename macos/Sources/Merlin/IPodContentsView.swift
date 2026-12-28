import MerlinCore
import SwiftUI

/// What an iPod holds, from the snapshot taken when it was last connected:
/// albums and playlists on the left, tracks on the right.
struct IPodContentsView: View {
  @Environment(AppModel.self) private var app
  @ViewState private var selectedIPod: String?
  @ViewState private var selectedGroup: String?
  @ViewState private var searchText = ""
  @ViewState private var planning = false

  /// One line of the left list.
  struct Group: Identifiable {
    let id: String
    let name: String
    let detail: String?
    let symbol: String
    let tracks: [IPodSnapshot.Track]
  }

  /// A track in a group; a playlist can hold the same one twice.
  struct Row: Identifiable {
    let id: Int
    let track: IPodSnapshot.Track
  }

  private var snapshot: IPodSnapshot? {
    let all = app.ipodSnapshots
    let connected = Set(app.ipods.map(\.syncID))
    return all.first { $0.id == selectedIPod } ?? all.first { connected.contains($0.id) } ?? all.first
  }

  var body: some View {
    if let snapshot {
      content(snapshot)
        .toolbar {
          // With an iPod connected, IPodView's own picker leads to the copy.
          if app.ipods.isEmpty {
            Picker("View", selection: $planning) {
              Text("On This iPod").tag(false)
              Text("Next Copy").tag(true)
            }
            .pickerStyle(.segmented)
          }
        }
    } else {
      ContentUnavailableView(
        "Nothing read yet", systemImage: "ipod",
        description: Text("The iPod's contents show here once Merlin has read its music database."))
    }
  }

  private func content(_ snapshot: IPodSnapshot) -> some View {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    let shown =
      query.isEmpty
      ? snapshot.tracks
      : snapshot.tracks.filter { t in
        [t.title, t.artist, t.album].contains { $0?.localizedStandardContains(query) == true }
      }
    let ids = Set(shown.map(\.id))
    let all = Group(id: "all", name: "All Tracks", detail: nil, symbol: "music.note.list", tracks: shown)
    let albums = snapshot.albums.compactMap { a in
      makeGroup("album:\(a.tracks[0].id)", a.name.isEmpty ? "No Album" : a.name, a.artist, "square.stack", a.tracks.filter { ids.contains($0.id) })
    }
    let playlists = snapshot.playlists.enumerated().compactMap { i, p in
      makeGroup(
        "playlist:\(i)", p.name, nil, "music.note.list",
        p.tracks.filter { ids.contains($0) && snapshot.tracks.indices.contains($0) }.map { snapshot.tracks[$0] })
    }
    let current = (albums + playlists).first { $0.id == selectedGroup } ?? all
    return VStack(spacing: 0) {
      header(snapshot)
      Divider()
      if planning && app.ipods.isEmpty {
        plan(snapshot)
      } else if snapshot.tracks.isEmpty {
        ContentUnavailableView("No music on this iPod", systemImage: "ipod")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        HSplitView {
          VStack(spacing: 0) {
            SearchField(prompt: "Search this iPod", text: $searchText).padding(Layout.Spacing.row)
            Divider()
            List(selection: Binding(get: { current.id }, set: { selectedGroup = $0 })) {
              row(all)
              if !albums.isEmpty { Section("Albums") { ForEach(albums) { row($0) } } }
              if !playlists.isEmpty { Section("Playlists") { ForEach(playlists) { row($0) } } }
            }
          }
          .frame(minWidth: Layout.Width.listMin, idealWidth: Layout.Width.listIdeal, maxWidth: Layout.Width.listMax)
          tracks(current, query: query).frame(minWidth: Layout.Width.contentMin, maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
  }

  /// Choosing what the iPod gets next time, while it's away.
  private func plan(_ snapshot: IPodSnapshot) -> some View {
    let _ = app.libraryVersion
    let changes = app.library.map(snapshot.changes)
    return ScrollView {
      VStack(alignment: .leading, spacing: Layout.Spacing.section) {
        Text(
          "Check the library folders this iPod should have. Your choice is saved now and applied the next time you connect the iPod and click Copy to iPod. Your own music on it stays."
        )
        .fixedSize(horizontal: false, vertical: true)
        if let changes {
          VStack(alignment: .leading, spacing: Layout.Spacing.tight) {
            Label(
              changes.isEmpty
                ? "No tracks to add or remove"
                : "Next copy: \(changes.added.count) track(s) to add, \(changes.removed.count) to remove",
              systemImage: changes.isEmpty ? "checkmark.circle" : "arrow.triangle.2.circlepath"
            )
            .bold()
            if changes.size > changes.room {
              Text("This may not fit: about \(bytes(changes.size)) checked, and room for \(bytes(changes.room)).").foregroundStyle(.red)
            }
          }
        }
        SyncSelection(target: IPodContent.target(syncID: snapshot.id))
      }
      .padding(Layout.Spacing.page)
      .frame(maxWidth: Layout.Width.page, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .frame(maxHeight: .infinity)
  }

  private func makeGroup(_ id: String, _ name: String, _ detail: String?, _ symbol: String, _ tracks: [IPodSnapshot.Track]) -> Group? {
    // An empty playlist still shows, except in a search.
    if tracks.isEmpty && !searchText.isEmpty { return nil }
    return Group(id: id, name: name, detail: detail, symbol: symbol, tracks: tracks)
  }

  private func header(_ snapshot: IPodSnapshot) -> some View {
    HStack(spacing: Layout.Spacing.header) {
      Image(systemName: "ipod").font(.system(size: Layout.Symbol.deviceHeader)).foregroundStyle(.tint)
      VStack(alignment: .leading, spacing: Layout.Spacing.line) {
        if app.ipodSnapshots.count > 1 {
          Picker(
            "iPod",
            selection: Binding(
              get: { snapshot.id },
              set: {
                selectedIPod = $0; selectedGroup = nil
              })
          ) {
            ForEach(app.ipodSnapshots) { Text($0.name).tag($0.id) }
          }
          .labelsHidden()
          .fixedSize()
        } else {
          Text(snapshot.name).font(.title2.bold())
        }
        Text(details(snapshot)).font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      if app.ipods.contains(where: { $0.syncID == snapshot.id }) {
        Label("Connected", systemImage: "cable.connector").font(.callout).foregroundStyle(.secondary)
      } else {
        VStack(alignment: .trailing, spacing: Layout.Spacing.line) {
          Text("Not connected").font(.callout)
          Text("As of \(snapshot.date.formatted(date: .abbreviated, time: .shortened))").font(.caption)
        }
        .foregroundStyle(.secondary)
      }
    }
    .padding(Layout.Spacing.medium)
  }

  private func details(_ s: IPodSnapshot) -> String {
    let merlin = s.tracks.filter { $0.libraryID != nil }.count
    return [
      s.modelName, "\(s.tracks.count) track(s)", merlin > 0 ? "\(merlin) from Merlin" : nil,
      "\(bytes(s.freeSpace)) free of \(bytes(s.totalSpace))",
    ].compactMap { $0 }.joined(separator: " · ")
  }

  private func row(_ g: Group) -> some View {
    HStack(spacing: Layout.Spacing.row) {
      LocalCover(
        url: g.id.hasPrefix("album:") ? g.tracks.lazy.compactMap(cover).first : nil, symbol: g.symbol, size: Layout.Cover.album,
        version: app.libraryVersion)
      VStack(alignment: .leading, spacing: Layout.Spacing.line) {
        Text(g.name).lineLimit(2)
        Text([g.detail, "\(g.tracks.count) track\(g.tracks.count == 1 ? "" : "s")"].compactMap { $0 }.joined(separator: " · "))
          .font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
    }
    .padding(.vertical, Layout.Spacing.line)
    .tag(g.id)
  }

  @ViewBuilder
  private func tracks(_ g: Group, query: String) -> some View {
    if g.tracks.isEmpty {
      if query.isEmpty { ContentUnavailableView("Empty playlist", systemImage: "music.note.list") } else { ContentUnavailableView.search(text: query) }
    } else {
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: Layout.Spacing.tight) {
          Text(g.name).font(.title2.bold()).lineLimit(2)
          Text(
            [
              g.detail, "\(g.tracks.count) track(s)", CatalogFormat.duration(g.tracks.reduce(0) { $0 + $1.durationMS } / Units.millisecondsPerSecond),
              bytes(g.tracks.reduce(0) { $0 + Int64($1.size) }),
            ].compactMap { $0 }.joined(separator: " · ")
          )
          .foregroundStyle(.secondary)
        }
        .padding(Layout.Spacing.medium)
        Divider()
        Table(g.tracks.enumerated().map { Row(id: $0, track: $1) }) {
          TableColumn("#") { r in Text("\(r.id + 1)").foregroundStyle(.secondary).monospacedDigit() }.width(Layout.Width.position)
          TableColumn("Title") { r in
            VStack(alignment: .leading, spacing: Layout.Spacing.hairline) {
              Text(r.track.title).lineLimit(1)
              Text([r.track.artist, r.track.album].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          TableColumn("Plays") { r in Text(r.track.plays > 0 ? "\(r.track.plays)" : "").monospacedDigit().foregroundStyle(.secondary) }.width(
            Layout.Width.plays)
          TableColumn("Time") { r in
            Text(CatalogFormat.duration(r.track.durationMS / Units.millisecondsPerSecond) ?? "").monospacedDigit().foregroundStyle(.secondary)
          }
          .width(Layout.Width.time)
        }
      }
    }
  }

  /// The cover in the library of a track Merlin copied, if it's still there.
  private func cover(_ t: IPodSnapshot.Track) -> URL? {
    guard let library = app.library, let track = t.libraryID.flatMap(library.track) else { return nil }
    return (library.folder(track.folderID)?.cover ?? track.cover).map(library.url)
  }

  private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}
