#!/bin/sh
# Lays the Swift code out with swift-format, which comes with Swift (settings:
# .swift-format). What the code does is up to SwiftLint: see lint.sh.
#   format.sh           rewrite the files
#   format.sh --check   only report what it would change, as errors
set -e
cd "$(dirname "$0")/.."
if [ "$1" = --check ]; then
  exec swift format lint --strict --parallel --recursive macos/Package.swift macos/Sources macos/Tests macos/Resources
fi
exec swift format format --in-place --parallel --recursive macos/Package.swift macos/Sources macos/Tests macos/Resources
