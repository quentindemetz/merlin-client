import MerlinCore
import SwiftUI

/// Which library folders a device gets (all of them unless unchecked).
struct SyncSelection: View {
  let target: String
  /// What the device holds at most (its card size), when known.
  var capacity: Int64?
  /// Whether the cursor is in the search field: the screen's default button
  /// must not take Return then.
  var searchFocus: FocusState<Bool>.Binding?
  @Environment(AppModel.self) private var app
  @ViewState private var searchText = ""

  var body: some View {
    let _ = app.libraryVersion
    if let library = app.library {
      let folders = library.folders()
      let stats = library.folderStats()
      let excluded = library.excludedFolders(target)
      let chosen = folders.filter { !excluded.contains($0.id) && (stats[$0.id]?.tracks ?? 0) > 0 }
      let tracks = chosen.reduce(0) { $0 + (stats[$1.id]?.tracks ?? 0) }
      let size = chosen.reduce(0) { $0 + (stats[$1.id]?.size ?? 0) }
      // While searching: the folders found, with how many of their tracks.
      let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
      let found = query.isEmpty ? nil : library.search(query)
      let listed = found?.map(\.folder) ?? folders
      let matches = Dictionary(uniqueKeysWithValues: (found ?? []).map { ($0.folder.id, $0.tracks.count) })
      GroupBox {
        VStack(alignment: .leading, spacing: 0) {
          HStack {
            Text("\(tracks) track(s) in \(chosen.count) folder(s) · \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))")
              .bold()
            if let capacity, Int64(size) > capacity {
              Text("— more than the device holds (\(ByteCountFormatter.string(fromByteCount: capacity, countStyle: .file)))")
                .foregroundStyle(.red)
            }
            Spacer()
            Button("All") { app.edit("Selection") { try $0.setIncluded(true, folders: listed.map(\.id), target: target) } }
              .help(found == nil ? "Check every folder" : "Check the folders found")
            Button("None") { app.edit("Selection") { try $0.setIncluded(false, folders: listed.map(\.id), target: target) } }
              .help(found == nil ? "Uncheck every folder" : "Uncheck the folders found")
          }
          .padding(.bottom, Layout.Spacing.small)
          if folders.isEmpty {
            Text("Your library is empty: download episodes from the catalog or import files first.")
              .foregroundStyle(.secondary)
              .padding(.vertical, Layout.Spacing.snug)
          } else {
            SearchField(prompt: "Search the library", text: $searchText, focus: searchFocus)
              .padding(.bottom, Layout.Spacing.small)
            Divider()
            if listed.isEmpty {
              Text("No folder or track matches “\(query)”.").foregroundStyle(.secondary).padding(.vertical, Layout.Spacing.snug)
            }
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(listed) { f in
                  let n = stats[f.id]?.tracks ?? 0
                  Toggle(
                    isOn: Binding(
                      get: { !excluded.contains(f.id) },
                      set: { on in
                        app.edit("Selection") { try $0.setIncluded(on, folders: [f.id], target: target) }
                      })
                  ) {
                    HStack(spacing: Layout.Spacing.small) {
                      LocalCover(url: f.cover.map(library.url), symbol: "folder", size: Layout.Cover.checklist, version: app.libraryVersion)
                      Text(f.title).lineLimit(1)
                      Text(f.section).font(.caption).foregroundStyle(.secondary)
                      if let m = matches[f.id], m < n {
                        Text("\(m) matching track\(m == 1 ? "" : "s")").font(.caption).foregroundStyle(.tint)
                      }
                      Spacer()
                      Text("\(n) · \(ByteCountFormatter.string(fromByteCount: Int64(stats[f.id]?.size ?? 0), countStyle: .file))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                  }
                  .toggleStyle(.checkbox)
                  .disabled(n == 0)
                  .padding(.vertical, Layout.Spacing.tight)
                }
              }
            }
            .frame(minHeight: listed.isEmpty ? 0 : Layout.Height.checklistMin, maxHeight: Layout.Height.checklistMax)
          }
        }
        .padding(Layout.Spacing.tight)
      } label: {
        Text("What to send")
      }
    }
  }
}
