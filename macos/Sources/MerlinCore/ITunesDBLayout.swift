// Where the fields are in the iTunesDB's records (offsets from the start of
// the record, from libgpod's itdb_itunesdb.c), and the lengths of the headers
// Merlin writes.

/// What every record starts with.
enum Chunk {
  static let headerLength = 4
  /// The record's total length; for a list, its number of items.
  static let length = 8
  /// Records: the number of children, or the type (mhsd, mhod).
  static let childCount = 12
  static let type = 12
  static let minimumHeader = 12
}

/// The database.
enum MHBD {
  static let header = 244
  static let version = 0x10
  static let sectionCount = 0x14
  static let databaseID = 0x18
  static let databaseIDEnd = 0x20
  /// An id every track repeats.
  static let id0x24 = 0x24
  static let hashingScheme = 0x30
  static let unknown0x32 = 0x32
  static let language = 0x46
  static let hash58 = 0x58
  static let hash58End = 0x6C
  static let timeZone = 0x6C
  static let hash72 = 0x72
  static let hash72End = 0xA0
  static let hashAB = 0xAB
  static let hashABEnd = 0xE4
}

/// A section, holding one list.
enum MHSD {
  static let header = 96
  static let tracks: UInt32 = 1
  static let playlists: UInt32 = 2
  static let podcasts: UInt32 = 3
  static let albums: UInt32 = 4
  static let smartPlaylists: UInt32 = 5
  static let emptyTracks6: UInt32 = 6
  static let artists: UInt32 = 8
  static let emptyTracks10: UInt32 = 10
}

/// The header of a list (mhlt, mhlp, mhla, mhli).
enum MHList {
  static let header = 92
}

/// A track.
enum MHIT {
  static let header = 0x248
  static let id = 0x10
  static let rating = 0x1F
  static let size = 0x24
  static let duration = 0x28
  static let trackNumber = 0x2C
  static let playCount = 0x50
  static let playCount2 = 0x54
  static let lastPlayed = 0x58
  static let discNumber = 0x5C
  static let added = 0x68
  static let bookmark = 0x6C
  static let dbid = 0x70
  static let artworkCount = 0x7C
  static let artworkSize = 0x80
  static let skipCount = 0x9C
  static let lastSkipped = 0xA0
  static let hasArtwork = 0xA4
  static let albumID = 0x120
  static let id0x24 = 0x124
  static let sizeCopy = 0x12C
  static let unknown0x134 = 0x134
  /// The image (mhii) in the ArtworkDB.
  static let imageID = 0x160
  static let imageIDEnd = 0x164
  static let unknown0x168 = 0x168
  static let unknown0x16C = 0x16C
  static let artistID = 0x1E0
  static let composerID = 0x1F4
  static let composerIDEnd = 0x1F8

  /// Fixed values libgpod writes, for an MP3 where it depends on the format.
  static let fileTypeMP3: UInt32 = 0x4D50_3320 // "MP3 "
  static let unknown126MP3: UInt16 = 0xFFFF
  static let unknown144MP3: UInt16 = 0x000C
  static let unknown0x134Value: UInt64 = 0x8080_8080_8080
  static let artworkYes: UInt8 = 1
  static let artworkNo: UInt8 = 2
  static let mediaTypeAudio: UInt32 = 1
}

/// A playlist.
enum MHYP {
  static let header = 108
  static let itemCount = 16
  static let isMaster = 20
  static let id = 28
  static let sortManual: UInt32 = 1
}

/// A playlist item.
enum MHIP {
  static let header = 76
  /// Not 0: a podcast group's header, not a track.
  static let groupFlag = 16
  static let trackID = 24
}

/// An album, or an artist.
enum MHIA {
  static let header = 88
  static let artistHeader = 80
  static let id = 0x10
  static let unknownValue: UInt32 = 2
}

/// The "Play Counts" file: a header, then one entry per track.
enum MHDP {
  static let minimumHeader = 0x60
  /// Entries grew over time: rating, then skips.
  static let minimumEntry = 0x0C
  static let entryWithRating = 0x10
  static let entryWithSkips = 0x1C
  static let entryLength = 8
  static let entryCount = 12
  // In an entry
  static let lastPlayed = 4
  static let bookmark = 8
  static let rating = 12
  static let skipCount = 20
  static let lastSkipped = 24
}

/// An On-The-Go playlist file: a header, then track positions.
enum MHPO {
  static let minimumHeader = 0x14
  static let entryLength = 8
  static let entryCount = 12
}
