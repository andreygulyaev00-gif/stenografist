#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
sources=()
for f in Sources/*.swift; do
    if [[ "$f" != Sources/Stenografist.swift ]]; then sources+=("$f"); fi
done
Tools/compile.sh -parse-as-library "${sources[@]}" Tools/Preview.swift -o .build/preview
cp Resources/Radio.png .build/
.build/preview
Tools/compile.sh -parse-as-library "${sources[@]}" Tools/MarkSheet.swift -o .build/marks
.build/marks
