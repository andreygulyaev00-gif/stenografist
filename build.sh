#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
app="$PWD/.build/Стенографист.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
if [[ ! -f .build/Stenografist.icns || Tools/Icon.swift -nt .build/Stenografist.icns ]]; then
    Tools/compile.sh Tools/Icon.swift -o .build/icon
    .build/icon .build
fi
Tools/compile.sh -O -parse-as-library Sources/*.swift -o .build/Stenografist
/usr/bin/install -m 700 .build/Stenografist "$app/Contents/MacOS/"
/usr/bin/install -m 600 Resources/Info.plist "$app/Contents/"
/usr/bin/install -m 600 .build/Stenografist.icns Resources/Radio.png "$app/Contents/Resources/"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
echo "$app"
