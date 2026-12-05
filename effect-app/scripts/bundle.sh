#!/bin/sh
# Builds Nanospot.app from core/ (Zig), ui/ (Effect UI bundle) and the Swift host.
# CONFIGURATION=debug keeps DevTools in the binary; release strips it.
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$here/.." && pwd)
configuration=${CONFIGURATION:-release}
zig=${ZIG:-"$repo/.tools/bin/zig"}

(cd "$repo/core" && "$zig" build --release=fast -Dtarget=aarch64-macos.14.0)
(cd "$here/ui" && bun run bundle)
(cd "$here" && swift build -c "$configuration" --product nanospot)

app="$here/.build/Nanospot.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$here/.build/$configuration/nanospot" "$app/Contents/MacOS/nanospot"
cp "$here/Info.plist" "$app/Contents/Info.plist"
cp "$here/ui/dist/nanospot.js" "$app/Contents/Resources/nanospot.js"
for icon in "$repo/app/zig-out/Nanospot.app/Contents/Resources/Nanospot.icns" /Applications/Nanospot.app/Contents/Resources/Nanospot.icns; do
  if [ -f "$icon" ]; then cp "$icon" "$app/Contents/Resources/"; break; fi
done
codesign --force --sign - "$app" >/dev/null
echo "$app"
