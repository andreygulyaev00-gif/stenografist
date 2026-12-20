#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
build="$PWD/.build"
mkdir -p "$build"
flags=(-swift-version 5 -target arm64-apple-macosx15.0 -sdk "$(/usr/bin/xcrun --show-sdk-path)" -module-cache-path "$build/cache")
# Some Command Line Tools releases contain two maps for the same SwiftBridging module.
inc="$(/usr/bin/xcode-select -p)/usr/include/swift"
if [[ -f "$inc/bridging.modulemap" && -f "$inc/module.modulemap" ]] && /usr/bin/grep -q SwiftBridging "$inc/module.modulemap" && /usr/bin/grep -q SwiftBridging "$inc/bridging.modulemap"; then
   touch "$build/blank.modulemap"
   /usr/bin/printf '{"version":0,"roots":[{"type":"file","name":"%s/module.modulemap","external-contents":"%s/blank.modulemap"}]}' "$inc" "$build" > "$build/overlay.json"
   flags+=(-vfsoverlay "$build/overlay.json" -Xcc -ivfsoverlay -Xcc "$build/overlay.json")
fi
/usr/bin/xcrun swiftc "${flags[@]}" "$@"
