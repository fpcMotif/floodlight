#!/bin/bash
# Times and measures floodlight's clipboard store and Bloodlight's on the same 5,000 made-up copies,
# taking turns. Your own clipboard history is not read. 
# Usage: clips.sh BLOODLIGHT ZIG FLOODLIGHT/app/src/clipboard.zig
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
blood=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
queries=("" meeting zebra "note 4321" "lantern marble" "1024×768" 4999 a)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/zig" "$work/blood"
(cd "$work" && "$2" build-exe -OReleaseFast -lc -lsqlite3 --dep clipboard "-Mroot=$here/clips_bench.zig" "-Mclipboard=$3" -femit-bin="$work/clips-zig")
"$work/clips-zig" fill "$work/zig"
"$blood" clips-fill "$work/blood" > /dev/null
"$work/clips-zig" dump "$work/zig" "${queries[@]}" 2> "$work/zig.txt"
"$blood" clips-dump "$work/blood" "${queries[@]}" > "$work/blood.txt"
cmp "$work/zig.txt" "$work/blood.txt" || { echo "The two do not list the same copies."; exit 1; }
echo "Both list the same copies, in the same order."
: > "$work/times"
: > "$work/memory"
run() { # NAME COMMAND...
    local name=$1; shift
    rm -rf "$work/run"; cp -R "$work/$name" "$work/run"
    if [ "$(uname)" = Darwin ]; then
        /usr/bin/time -l "$@" "$work/run" "${queries[@]}" 2>&1 | tee -a "$work/$name.out" | sed -nE "s/^query=(.*) hits=.* p50_ms=([0-9.]+).*/$name|\1|\2/p; s/^add p50_ms=([0-9.]+).*/$name|a new copy|\1/p; s/^open_ms=([0-9.]+).*/$name|opening|\1/p" >> "$work/times"
        sed -nE "s/^ *([0-9]+) +peak memory footprint.*/$name \1/p" "$work/$name.out" >> "$work/memory"
    else
        "$@" "$work/run" "${queries[@]}" 2>&1 | sed -nE "s/^query=(.*) hits=.* p50_ms=([0-9.]+).*/$name|\1|\2/p; s/^add p50_ms=([0-9.]+).*/$name|a new copy|\1/p; s/^open_ms=([0-9.]+).*/$name|opening|\1/p" >> "$work/times"
    fi
}
for _ in 1 2 3; do
    run zig "$work/clips-zig" bench
    run blood "$blood" clips-bench
done
echo "best middle time of 3 rounds, in milliseconds"
awk -F'|' '
    { k = $1 "|" $2; if (!(k in best) || $3 + 0 < best[k]) best[k] = $3 + 0
      if ($1 == "zig" && !($2 in seen)) { seen[$2] = 1; order[++n] = $2 } }
    END {
        printf "  %-18s %8s %11s %8s\n", "", "Zig", "Bloodlight", "speedup"
        for (i = 1; i <= n; i++) {
            q = order[i]; z = best["zig|" q]; b = best["blood|" q]
            if (z == "" || b == "") { print "  no time for " q; bad = 1; continue }
            if (z == 0 || b == 0) { print "  too quick to time: " q; continue }
            printf "  %-18s %8.3f %11.3f %7.1fx\n", (q == "" ? "everything" : q), z, b, z / b
        }
        if (n == 0) { print "  no times"; bad = 1 }
        exit bad
    }' "$work/times"
[ ! -s "$work/memory" ] || awk '{ if (!($1 in low) || $2 < low[$1]) low[$1] = $2 } END { printf "memory of its own at most: Zig %.1f MB, Bloodlight %.1f MB\n", low["zig"] / 1048576, low["blood"] / 1048576 }' "$work/memory"
