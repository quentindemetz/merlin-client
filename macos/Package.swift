// swift-tools-version:6.2
import PackageDescription

// Native macOS app for the Merlin speaker. Build the .app with ./build-app.sh,
// run the tests with ./test.sh (both work with the Command Line Tools alone).
// Strict: Swift 6 mode (data races are errors) and no warnings, except
// deprecations, which depend on the SDK (this Mac's and CI's differ).
let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .treatWarning("DeprecatedDeclaration", as: .warning),
]

let package = Package(
  name: "Merlin",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "Merlin", targets: ["Merlin"]),
    .library(name: "MerlinCore", targets: ["MerlinCore"]),
  ],
  targets: [
    // Everything that isn't UI: speaker protocol, cloud API, sync, Wi-Fi,
    // traffic filter, local library. Blocking code, run off the main thread.
    // Resources: the official covers of Merlin's sections (see SpeakerPlaylist).
    .target(
      name: "MerlinCore", resources: [.copy("Resources/SectionCovers")], swiftSettings: strict,
      linkerSettings: [.linkedLibrary("sqlite3")]),
    .executableTarget(name: "Merlin", dependencies: ["MerlinCore"], swiftSettings: strict),
    .testTarget(name: "MerlinCoreTests", dependencies: ["MerlinCore"], swiftSettings: strict),
  ],
  swiftLanguageModes: [.v6]
)
