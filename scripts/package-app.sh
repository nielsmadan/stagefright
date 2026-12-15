#!/bin/bash
set -euo pipefail

configuration="${1:-debug}"
case "$configuration" in
    debug | release) ;;
    *) printf 'Use debug or release.\n' >&2; exit 2 ;;
esac
identity="${STAGEFRIGHT_SIGN_IDENTITY:--}"
build=(--configuration "$configuration")
if [ "$configuration" = release ]; then
    build+=(--arch arm64 --arch x86_64)
fi
swift build "${build[@]}"
products="$(swift build "${build[@]}" --show-bin-path)"

mkdir -p build
work="$(mktemp -d build/.package.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT

app="$work/Stagefright.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Frameworks" "$resources"
cp Packaging/Info.plist "$contents/Info.plist"
install -m 755 "$products/StagefrightApp" "$contents/MacOS/StagefrightApp"
install -m 755 "$products/stagefright" "$contents/Helpers/stagefright"
/usr/bin/ditto "$products/Sparkle.framework" "$contents/Frameworks/Sparkle.framework"

shopt -s nullglob
for resource in "$products"/*.bundle; do
    /usr/bin/ditto "$resource" "$resources/${resource##*/}"
done

mark="$(cat Artwork/Stagefright.svg)"
mark="${mark#*>}"
mark="${mark%</svg>}"
cat > "$work/app-icon.svg" <<SVG
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="backdrop" x1="0" x2="1" y1="0" y2="1">
      <stop stop-color="#4B3762"/>
      <stop offset="1" stop-color="#241B34"/>
    </linearGradient>
  </defs>
  <rect x="99" y="106" width="826" height="826" rx="188" fill="#191325"/>
  <rect x="99" y="95" width="826" height="826" rx="188" fill="url(#backdrop)" stroke="#705987" stroke-width="2"/>
  <g transform="translate(181 177) scale(7.7) translate(-7 -7)" fill="#31233D">
    <rect x="7" y="7" width="86" height="86" rx="2.4" fill="#F9ECD8"/>
    $mark
  </g>
</svg>
SVG

iconset="$work/Stagefright.iconset"
mkdir "$iconset"
/usr/bin/sips -s format png "$work/app-icon.svg" --out "$iconset/icon_512x512@2x.png" >/dev/null
for size in 16 32 128 256 512; do
    /usr/bin/sips -z "$size" "$size" "$iconset/icon_512x512@2x.png" \
        --out "$iconset/icon_${size}x$size.png" >/dev/null
    if [ "$size" -lt 512 ]; then
        doubled=$((size * 2))
        /usr/bin/sips -z "$doubled" "$doubled" "$iconset/icon_512x512@2x.png" \
            --out "$iconset/icon_${size}x$size@2x.png" >/dev/null
    fi
done
/usr/bin/iconutil --convert icns --output "$resources/Stagefright.icns" "$iconset"

if [ "$identity" = - ]; then
    sign=(/usr/bin/codesign --force --sign - --timestamp=none)
else
    sign=(/usr/bin/codesign --force --sign "$identity" --options runtime --timestamp)
fi
# Inside-out, as Sparkle documents for signing outside Xcode; never --deep.
sparkle="$contents/Frameworks/Sparkle.framework"
"${sign[@]}" "$sparkle/Versions/B/XPCServices/Installer.xpc"
"${sign[@]}" --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
"${sign[@]}" "$sparkle/Versions/B/Autoupdate"
"${sign[@]}" "$sparkle/Versions/B/Updater.app"
"${sign[@]}" "$sparkle"
"${sign[@]}" "$contents/Helpers/stagefright"
"${sign[@]}" "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"

rm -rf build/Stagefright.app
mv "$app" build/Stagefright.app
printf 'Built %s/build/Stagefright.app\n' "$PWD"
