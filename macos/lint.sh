#!/bin/sh
# Checks the Swift code with SwiftLint (rules: .swiftlint.yml). Uses the
# installed swiftlint if it's the right version, or downloads it: Homebrew's
# needs Xcode, this works with the Command Line Tools alone.
#   lint.sh         report problems
#   lint.sh --fix   correct what can be, then report
set -e
version=0.65.1
sha256=c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0 # portable_swiftlint.zip
cd "$(dirname "$0")/.."

swiftlint="$(command -v swiftlint || true)"
if [ -z "$swiftlint" ] || [ "$("$swiftlint" version)" != "$version" ]; then
  if [ "$(uname)" != Darwin ]; then
    echo "lint.sh: SwiftLint $version isn't installed" >&2
    exit 1
  fi
  dir="macos/.build/swiftlint-$version"
  swiftlint="$dir/swiftlint"
  if [ ! -x "$swiftlint" ]; then
    echo "Downloading SwiftLint $version" >&2
    mkdir -p "$dir"
    tmp="$(mktemp -d "$dir/download.XXXXXX")"
    trap 'rm -rf "$tmp"' EXIT
    curl -fsSL -o "$tmp/swiftlint.zip" \
      "https://github.com/realm/SwiftLint/releases/download/$version/portable_swiftlint.zip"
    echo "$sha256  $tmp/swiftlint.zip" | shasum -a 256 -c - >/dev/null
    unzip -q "$tmp/swiftlint.zip" swiftlint -d "$tmp"
    mv "$tmp/swiftlint" "$swiftlint"
  fi
fi

# Without Xcode, SwiftLint doesn't find the compiler's SourceKit by itself.
if [ "$(uname)" = Darwin ]; then
  developer="$(xcode-select -p)"
  if [ -d "$developer/usr/lib/sourcekitdInProc.framework" ]; then
    export DYLD_FRAMEWORK_PATH="$developer/usr/lib" TOOLCHAIN_DIR="$developer"
  fi
fi

if [ "$1" = --fix ]; then
  "$swiftlint" lint --fix --quiet
  shift
fi
"$swiftlint" lint --strict --quiet "$@"
