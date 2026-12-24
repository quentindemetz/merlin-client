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
  /// The magazines, in Merlin's order, with their number of episodes.
  public static func magazines(_ items: [JSONObject]) -> [(name: String, episodes: Int)] {
    var order: [String] = []
    var counts: [String: Int] = [:]
    for item in items {
      let name = item.text("magazine") ?? "Magazine"
      if counts[name] == nil { order.append(name) }
      counts[name, default: 0] += Set(item.objs("contentList").compactMap { $0.text("title") ?? $0.id("id") }).count
    }
    return order.map { ($0, counts[$0] ?? 0) }
  }

  /// One magazine's episodes, issue by issue as Merlin lists them (newest
  /// first). Merlin lists some episodes twice in an issue (same title, same
  /// audio; one copy isn't downloadable): `pick` chooses among such copies.
  public static func episodes(_ items: [JSONObject], magazine: String, pick: ([String]) -> String) -> [MagazineEpisode] {
    var out: [MagazineEpisode] = []
    for item in items where (item.text("magazine") ?? "Magazine") == magazine {
      var titles: [String] = []
      var copies: [String: [String]] = [:]
      for c in item.objs("contentList") {
        guard let id = c.id("id") else { continue }
        let title = c.text("title") ?? "Épisode"
        if copies[title] == nil { titles.append(title) }
        copies[title, default: []].append(id)
      }
      for title in titles {
        let ids = copies[title]!
        out.append(MagazineEpisode(id: ids.count == 1 ? ids[0] : pick(ids), title: title, magazine: magazine, number: item.int("numero")))
      }
    }
    return out
  }
}
