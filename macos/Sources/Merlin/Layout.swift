import SwiftUI

/// The sizes the views share, in points. A size only one view uses is named
/// in that view.
enum Layout {
  /// Gaps between views, and padding inside them.
  enum Spacing {
    static let hairline: CGFloat = 1
    /// A title and the line under it.
    static let line: CGFloat = 2
    static let tight: CGFloat = 4
    static let compact: CGFloat = 5
    static let snug: CGFloat = 6
    static let field: CGFloat = 7
    static let small: CGFloat = 8
    static let row: CGFloat = 10
    static let medium: CGFloat = 12
    static let header: CGFloat = 14
    static let large: CGFloat = 16
    static let section: CGFloat = 20
    static let steps: CGFloat = 22
    /// Around a page, and around a centred prompt.
    static let page: CGFloat = 28
    static let prompt: CGFloat = 40
  }

  /// The side of covers and symbols.
  enum Cover {
    static let checklist: CGFloat = 24
    static let track: CGFloat = 28
    static let album: CGFloat = 32
    static let folder: CGFloat = 36
    static let player: CGFloat = 40
    static let folderHeader: CGFloat = 64
    static let catalogHeader: CGFloat = 96
    /// Corner radius and placeholder symbol, relative to the side.
    static let cornerRatio: CGFloat = 1.0 / 6 // swiftlint:disable:this no_magic_numbers
    static let symbolRatio: CGFloat = 0.42
  }

  enum Symbol {
    static let badge: CGFloat = 15
    static let deviceHeader: CGFloat = 36
    static let pageHeader: CGFloat = 44
    static let login: CGFloat = 56
    static let prompt: CGFloat = 64
  }

  enum Width {
    /// A list next to its content.
    static let listMin: CGFloat = 200
    static let listIdeal: CGFloat = 240
    static let listMax: CGFloat = 340
    static let contentMin: CGFloat = 360
    static let window: CGFloat = 820
    static let sidebarIdeal: CGFloat = 230
    // Dialogs and forms
    static let form: CGFloat = 360
    static let smallDialog: CGFloat = 400
    static let paragraph: CGFloat = 420
    static let steps: CGFloat = 440
    static let dialog: CGFloat = 460
    static let wideDialog: CGFloat = 480
    // Main buttons
    static let button: CGFloat = 120
    static let copyButton: CGFloat = 140
    static let transferButton: CGFloat = 160
    /// Text pages and explanations.
    static let page: CGFloat = 640
    static let explanation: CGFloat = 520
    // Table columns
    static let number: CGFloat = 32
    /// A position in a playlist, which can be longer than a track number.
    static let position: CGFloat = 36
    static let plays: CGFloat = 44
    static let time: CGFloat = 56
  }

  enum Height {
    static let window: CGFloat = 520
    /// The steps, and the log under them.
    static let syncPane: CGFloat = 140
    static let checklistMin: CGFloat = 120
    static let checklistMax: CGFloat = 280
  }

  static let fieldRadius: CGFloat = 8
  /// The outline of a drop target.
  static let dropRadius: CGFloat = 12
  static let dropLineWidth: CGFloat = 3
  static let fieldOpacity = 0.6
  /// The numbers of the steps to follow.
  static let stepBadge: CGFloat = 28
  static let stepOpacity = 0.2
  static let tagOpacity = 0.18
}

/// How many names a message lists before it stops.
enum NamesListed {
  static let failures = 3
  static let missingTracks = 5
}

/// How long the views wait.
enum Delay {
  /// Groups quick changes (log lines, progress) into one refresh.
  static let refresh = 0.1
  /// Lets a field appear before it takes the focus.
  static let focus = 0.15
  static let notification: Duration = .seconds(6) // swiftlint:disable:this no_magic_numbers
  static let usbPoll: Duration = .seconds(2)
}
