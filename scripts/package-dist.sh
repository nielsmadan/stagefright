#!/bin/bash
set -euo pipefail

app=build/Stagefright.app
[ -d "$app" ] || { printf 'Build %s first: just build release\n' "$app" >&2; exit 1; }
rm -rf dist
mkdir -p dist
work="$(mktemp -d dist/.package.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" dist/Stagefright.zip

mkdir "$work/image"
/usr/bin/ditto "$app" "$work/image/Stagefright.app"
ln -s /Applications "$work/image/Applications"
/usr/bin/hdiutil create -quiet -volname Stagefright -srcfolder "$work/image" -fs HFS+ -format UDZO -ov dist/Stagefright.dmg
printf 'Packaged %s/dist/Stagefright.zip and Stagefright.dmg\n' "$PWD"
