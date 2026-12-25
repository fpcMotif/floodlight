#!/bin/bash
# Times the Zig core and Bloodlight on the same index files, taking turns so that neither gets the
# quieter machine. Usage: compare.sh NSCORE BLOODLIGHT INDEX...
set -euo pipefail
zig=$1 blood=$2
shift 2
queries=(r re rea read readme pkg main.zig conf png lib/x tax/2024 "doc tax" "tax 2024 report" zzzq)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
slower=0
for index in "$@"; do
    : > "$work/times"
    for _ in 1 2 3; do
        "$zig" bench "$index" "${queries[@]}" | sed -nE 's/^query=(.*[^ ]) +hits=.* par_p50_us= *([0-9.]+).*/zig|\1|\2/p' >> "$work/times"
        "$blood" bench "$index" "${queries[@]}" | sed -nE 's/^query=(.*[^ ]) +hits=.* par_p50_ms= *([0-9.]+).*/blood|\1|\2/p' >> "$work/times"
    done
    echo "$(basename "$index"): best middle time of 3 rounds, in milliseconds"
    awk -F'|' '
        { ms = $1 == "zig" ? $3 / 1000 : $3 + 0; k = $1 "|" $2; if (!(k in best) || ms < best[k]) best[k] = ms
          if ($1 == "zig" && !($2 in seen)) { seen[$2] = 1; order[++n] = $2 } }
        END {
            printf "  %-18s %8s %11s %8s\n", "search", "Zig", "Bloodlight", "speedup"
            for (i = 1; i <= n; i++) {
                q = order[i]; z = best["zig|" q]; b = best["blood|" q]
                if (z == "" || b == "") { print "  no time for " q; bad = 1; continue }
                if (z == 0 || b == 0) { print "  too quick to time: " q; continue }
                printf "  %-18s %8.3f %11.3f %7.1fx\n", q, z, b, z / b
                sum += log(z / b); timed++; if (b > z) slower++
            }
            if (n == 0) { print "  no times"; exit 1 }
            printf "  typical speedup %.1fx, slower on %d of %d\n", timed ? exp(sum / timed) : 1, slower, timed
            exit bad
        }' "$work/times"
done
