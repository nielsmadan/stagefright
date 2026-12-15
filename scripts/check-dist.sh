#!/bin/bash
set -euo pipefail

app=build/Stagefright.app
contents="$app/Contents"
sparkle="$contents/Frameworks/Sparkle.framework"
fail() { printf 'check-dist: %s\n' "$*" >&2; exit 1; }

[ -d "$app" ] && [ -f dist/Stagefright.zip ] && [ -f dist/Stagefright.dmg ] \
    || fail "run just build release and just package-dist first"
[ -d "$sparkle" ] || fail "Sparkle.framework is not embedded"
[[ "$(/usr/bin/otool -l "$contents/MacOS/StagefrightApp")" == *'path @executable_path/../Frameworks '* ]] \
    || fail "StagefrightApp has no @executable_path/../Frameworks rpath"
for binary in "$contents/MacOS/StagefrightApp" "$contents/Helpers/stagefright"; do
    archs="$(/usr/bin/lipo -archs "$binary")"
    [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || fail "${binary##*/} is not universal ($archs)"
done
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
"$contents/Helpers/stagefright" --help >/dev/null || fail "the embedded helper does not run"

team() { /usr/bin/codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
expected="$(team "$app")"
for code in "$sparkle/Versions/B/XPCServices/Installer.xpc" "$sparkle/Versions/B/XPCServices/Downloader.xpc" \
    "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle" "$contents/Helpers/stagefright"; do
    [ "$(team "$code")" = "$expected" ] || fail "${code#"$app/"} is not signed like the app"
    if [ "$expected" != "not set" ]; then
        details="$(/usr/bin/codesign -dv "$code" 2>&1)"
        [[ "$details" =~ flags=[^$'\n']*runtime ]] || fail "${code#"$app/"} lacks the hardened runtime"
        [[ "$details" == *$'\nTimestamp='* ]] || fail "${code#"$app/"} lacks a secure timestamp"
    fi
done

[[ "$(/usr/bin/unzip -l dist/Stagefright.zip)" == *' Stagefright.app/Contents/Frameworks/Sparkle.framework/'* ]] \
    || fail "dist/Stagefright.zip does not hold the app"
/usr/bin/hdiutil verify -quiet dist/Stagefright.dmg

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$contents/Info.plist")"
python3 "$(dirname "$0")/render-homebrew-cask.py" render "$version" "$app" dist/Stagefright.dmg dist/stagefright.rb
ruby -c dist/stagefright.rb >/dev/null
printf 'Verified Stagefright %s: app, zip, DMG and cask\n' "$version"
