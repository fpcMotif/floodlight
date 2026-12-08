#!/bin/sh
# Downloads the pinned Zig toolchain into .tools and links .tools/bin/zig.
#
# Pinned by version and SHA-256, verified before anything is unpacked. A Zig
# already on PATH at the pinned version is used as-is.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

. "$SCRIPT_DIR/tools.sh"

if tool_at_version zig "$NANOSPOT_ZIG_VERSION" version; then
    echo "install-zig: zig $NANOSPOT_ZIG_VERSION already present"
    exit 0
fi

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) platform=aarch64-macos sha=$NANOSPOT_ZIG_SHA256_MACOS_ARM64 ;;
    Darwin-x86_64) platform=x86_64-macos sha=$NANOSPOT_ZIG_SHA256_MACOS_X86_64 ;;
    Linux-x86_64) platform=x86_64-linux sha=$NANOSPOT_ZIG_SHA256_LINUX_X86_64 ;;
    *)
        echo "install-zig: no pinned Zig for $(uname -s)-$(uname -m)" >&2
        exit 1
        ;;
esac

name=zig-$platform-$NANOSPOT_ZIG_VERSION
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/nanospot-zig.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT INT TERM
archive="$work_dir/$name.tar.xz"

case "$NANOSPOT_ZIG_VERSION" in
    *-dev.*) official_url="https://ziglang.org/builds/$name.tar.xz" ;;
    *) official_url="https://ziglang.org/download/$NANOSPOT_ZIG_VERSION/$name.tar.xz" ;;
esac
mirrors=$(curl --fail --location --silent --connect-timeout 10 --max-time 20 \
    https://ziglang.org/download/community-mirrors.txt || true)

archive_sha256() {
    # macOS ships shasum, most Linux images ship sha256sum; either answers.
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$archive" | cut -d' ' -f1
    else
        sha256sum "$archive" | cut -d' ' -f1
    fi
}

actual=
for source in $mirrors official; do
    if [ "$source" = official ]; then
        url=$official_url
    else
        url="$source/$name.tar.xz?source=nanospot-install-zig"
    fi
    echo "install-zig: fetching $url"
    curl --fail --location --silent --show-error --connect-timeout 10 --max-time 600 \
        "$url" --output "$archive" || continue
    actual=$(archive_sha256)
    [ "$actual" = "$sha" ] && break
    echo "install-zig: checksum mismatch for $name from $url" >&2
    echo "  expected $sha" >&2
    echo "  actual   $actual" >&2
done
if [ "$actual" != "$sha" ]; then
    echo "install-zig: no source served $name with the pinned checksum" >&2
    exit 1
fi

mkdir -p "$TOOLS_BIN"
rm -rf "$PROJECT_DIR/.tools/$name"
tar -xJf "$archive" -C "$PROJECT_DIR/.tools"
ln -sf "../$name/zig" "$TOOLS_BIN/zig"
echo "install-zig: installed $("$TOOLS_BIN/zig" version)"
