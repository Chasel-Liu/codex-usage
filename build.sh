#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out_dir="${1:-$PWD/build}"
mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd -P)"
bundle="$out_dir/Codex Usage.app"
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"

set --
compiler="$(/usr/bin/xcrun --find swiftc)"
swift_headers="${compiler%/bin/swiftc}/include/swift"
old_map="$swift_headers/module.modulemap"
new_map="$swift_headers/bridging.modulemap"

# Some upgrades leave an older copy of SwiftBridging in the Command Line Tools.
# When the maps only differ in their comments, hide the old copy for this build.
if [[ -f "$old_map" && -f "$new_map" ]] &&
    /usr/bin/grep -q '^module SwiftBridging ' "$old_map" &&
    /usr/bin/cmp -s <(/usr/bin/sed '/^\/\//d' "$old_map") <(/usr/bin/sed '/^\/\//d' "$new_map"); then
    overlay="$out_dir/swift-bridging-overlay.json"
    replacement="$out_dir/empty.modulemap"
    printf '// SwiftBridging is already declared by bridging.modulemap.\n' > "$replacement"
    /usr/bin/python3 - "$old_map" "$replacement" > "$overlay" <<'PY'
import json
import sys

source, replacement = sys.argv[1:]
print(json.dumps({
    "version": 0,
    "use-external-names": False,
    "roots": [{"type": "file", "name": source, "external-contents": replacement}],
}))
PY
    set -- -vfsoverlay "$overlay" -Xcc -ivfsoverlay -Xcc "$overlay"
fi

/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -O -parse-as-library \
    -target "$(/usr/bin/uname -m)-apple-macos14.0" "$@" \
    Sources/*.swift -o "$bundle/Contents/MacOS/CodexUsage"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
printf '%s\n' "$bundle"
