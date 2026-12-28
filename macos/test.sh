#!/bin/sh
# Runs the core tests. With only the Command Line Tools installed, SwiftPM
# doesn't find the swift-testing macro plugin by itself: point it there.
#   test.sh                      all the tests
#   test.sh --sanitize=thread    the same, looking for data races
#   test.sh --sanitize=address   the same, looking for memory errors
# Other options go to `swift test` (--filter SyncTests...).
set -e
cd "$(dirname "$0")"
# Each sanitizer builds in its own folder: they'd rebuild everything in turn.
for arg in "$@"; do
  case "$arg" in
    --sanitize=*) set -- --scratch-path ".build/sanitize-${arg#--sanitize=}" "$@" ;;
  esac
done
plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
if [ -d "$plugins" ]; then
  exec swift test -Xswiftc -plugin-path -Xswiftc "$plugins" "$@"
fi
exec swift test "$@"
