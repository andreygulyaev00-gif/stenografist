#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=".build/Стенографист.app"
codesign --verify --strict --deep "$app"
version="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
name="Stenografist-$version-macOS-arm64"
stage="$(mktemp -d .build/package.XXXXXXXX)"
bundle="$stage/$name"
mkdir -p "$bundle/Runtime"
/usr/bin/ditto --norsrc "$app" "$bundle/Стенографист.app"
cp -p LICENSE README.md THIRD_PARTY.md SECURITY.md setup.sh "$bundle/"
cp -R Docs "$bundle/"
cp -p Runtime/worker.py Runtime/requirements.txt "$bundle/Runtime/"
codesign --verify --deep --strict "$bundle/Стенографист.app"
ditto -c -k --norsrc --keepParent "$bundle" "$stage/$name.zip"
mkdir -p .build/release
mv "$stage/$name.zip" .build/release/
cd .build/release
shasum -a 256 "$name.zip" > SHA256SUMS
shasum -a 256 -c SHA256SUMS
