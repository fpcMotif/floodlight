#!/bin/bash
# Tests and builds Bloodlight on this Mac, then times it against the Zig core on the same files.
# Everything it makes goes to blood/build. It opens no windows.
set -euo pipefail
unset CDPATH
cd "$(dirname "$0")"
[ "$(uname -sm)" = "Darwin arm64" ] || { echo "This needs an Apple silicon Mac."; exit 1; }
xcrun --find clang >/dev/null || { echo "Install Xcode's command line tools first: xcode-select --install"; exit 1; }
. ./blood.sh
out=build
mkdir -p "$out"
"$blood" --version
"$blood" pkg fetch
"$blood" check --all-errors
failed=0
for part in core app; do
    echo "== tests: $part"
    "$blood" test "$part" || failed=1
done

echo "== build"
"$blood" build bloodlight.main --release --opt z --lto full --strip-blame -o "$out/bloodlight-cli"
app="$out/Bloodlight.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
cp -R licenses "$app/Resources/"
"$blood" build bloodlight.app.main --release --opt z --lto full --strip-blame -o "$app/MacOS/bloodlight"
cat > "$app/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>bloodlight</string>
<key>CFBundleIdentifier</key><string>local.bloodlight</string>
<key>CFBundleName</key><string>Bloodlight</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
codesign --force --sign - "$out/Bloodlight.app"

echo "== the folder that holds your projects, read by both"
projects=$(cd ../.. && pwd)
"$out/bloodlight-cli" index "$projects" "$out/projects.flix"
zig=
for one in "$projects"/floodlight/core/zig-out/bin/nscore "$projects"/floodlight/.build/core/bin/nscore; do
    if [ -z "$zig" ] && [ -x "$one" ]; then zig=$one; fi
done
if [ -n "$zig" ]; then
    "$zig" index "$projects" "$out/projects-zig.flix"
    "$zig" synth "$out/million.flix" 1000000
    echo "== do both find the same?"
    for q in r read main.zig lib/x "doc tax"; do
        if [ "$("$zig" search "$out/million.flix" $q | awk '{print $1}')" = "$("$out/bloodlight-cli" search "$out/million.flix" $q | awk '{print "+" $1}' | sed 's/+-/-/')" ]
        then echo "  SAME scores: $q"; else echo "  DIFFERENT: $q"; failed=1; fi
    done
    echo "== speed"
    ./compare.sh "$zig" "$out/bloodlight-cli" "$out/million.flix" "$out/projects.flix" | tee "$out/speed.txt" || failed=1
else
    echo "No built nscore in floodlight, so there is nothing to compare with. Run make there first."
fi

echo "== clipboard history, on made-up copies"
# floodlight's own way of finding the Zig it is built with.
zigc=$(cd "$projects/floodlight" && SCRIPT_DIR="$PWD/scripts" bash -c '. ./scripts/tools.sh && resolve_tool zig "$NANOSPOT_ZIG_VERSION" version' 2>/dev/null) || zigc=$(command -v zig) || zigc=
if [ -n "$zigc" ]; then compare/clips.sh "$out/bloodlight-cli" "$zigc" "$projects/floodlight/app/src/clipboard.zig" | tee "$out/clipboard.txt" || failed=1
else echo "No Zig found, so there is nothing to compare with."; fi

echo "== pictures"
"$app/MacOS/bloodlight" --pose "$out/projects.flix" main --headless-render "$out/bloodlight.png" --frames 30 || failed=1
rm -rf "$out/demo"
"$out/bloodlight-cli" clips-demo "$out/demo"
"$app/MacOS/bloodlight" --pose-clips "$out/demo" "" --headless-render "$out/clipboard.png" --frames 30 || failed=1
[ "$failed" = 0 ] && echo "All checks passed." || echo "Something failed, see above."
echo "Try it: open $PWD/$out/Bloodlight.app    then Control-Option-Space hides and shows it, Control-Option-C shows what you copied, Command-Q quits."
exit "$failed"
