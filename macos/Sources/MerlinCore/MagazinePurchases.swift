import Foundation

/// An episode of a magazine issue the account's Bayard subscription gives
/// (users/bayard/purchased_items).
public struct MagazineEpisode: Equatable, Sendable {
  public let id: String
  public let title: String
  public let magazine: String
  public let number: Int

  public init(id: String, title: String, magazine: String, number: Int) {
    self.id = id
    self.title = title
    self.magazine = magazine
    self.number = number
  }
}

public enum MagazinePurchases {
  /// The magazines, in Merlin's order, each with its episodes as the ids
  /// of their copies (Merlin lists some episodes twice in an issue).
  public static func magazines(_ items: [JSONObject]) -> [(name: String, episodes: [[String]])] {
    var order: [String] = []
    var episodes: [String: [[String]]] = [:]
    for item in items {
      let name = item.text("magazine") ?? "Magazine"
      if episodes[name] == nil { order.append(name) }
      episodes[name, default: []] += stories(item).map(\.ids)
    }
    return order.map { ($0, episodes[$0] ?? []) }
  }

  /// One magazine's episodes, issue by issue as Merlin lists them (newest
  /// first). Of an episode listed twice (same title, same audio; one copy
  /// isn't downloadable), `pick` chooses the copy.
  public static func episodes(_ items: [JSONObject], magazine: String, pick: ([String]) -> String) -> [MagazineEpisode] {
    items.filter { ($0.text("magazine") ?? "Magazine") == magazine }.flatMap { item in
      stories(item).map { s in
        MagazineEpisode(id: s.ids.count == 1 ? s.ids[0] : pick(s.ids), title: s.title, magazine: magazine, number: item.int("numero"))
      }
    }
  }

  /// An issue's stories in order, each with the ids of its copies.
  private static func stories(_ issue: JSONObject) -> [(title: String, ids: [String])] {
    var titles: [String] = []
    var copies: [String: [String]] = [:]
    for c in issue.objs("contentList") {
      guard let id = c.id("id") else { continue }
      let title = c.text("title") ?? "Épisode"
      if copies[title] == nil { titles.append(title) }
      copies[title, default: []].append(id)
    }
    return titles.map { ($0, copies[$0] ?? []) }
  }
}
