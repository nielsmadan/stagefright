#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
args=(--scratch-path .build/design-workbench --configuration debug -Xswiftc -DSTAGEFRIGHT_WORKBENCH)
swift build "${args[@]}" --product StagefrightApp
bin=$(swift build "${args[@]}" --show-bin-path)
"$bin/StagefrightApp" "$PWD/design/catalog.json" "$1" --check
if [[ "$1" == --check ]]; then exit 0; fi
bundle="$PWD/build/Stagefright Design Workbench.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
binary=$(mktemp "$bundle/Contents/MacOS/.workbench.XXXXXXXX")
trap 'rm -f "$binary"' EXIT
install -m 755 "$bin/StagefrightApp" "$binary"
mv -f "$binary" "$bundle/Contents/MacOS/DesignWorkbench"
shopt -s nullglob
for resource in "$bin"/*.bundle; do
    ditto "$resource" "$bundle/Contents/Resources/${resource##*/}"
done
mkdir -p "$bundle/Contents/Frameworks"
rm -rf "$bundle/Contents/Frameworks/Sparkle.framework"
ditto "$bin/Sparkle.framework" "$bundle/Contents/Frameworks/Sparkle.framework"
cp design/catalog.json "$bundle/Contents/Resources/catalog.json"
cp design/Info.plist "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
open -n "$bundle" --args "$PWD/design/catalog.json" "$1"
