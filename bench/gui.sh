#!/bin/sh
set -eu

if [ $# -lt 3 ]; then
  echo "usage: gui.sh FRAMEWORK EXECUTABLE BUNDLE_OR_EXECUTABLE [APP ARGUMENTS]" >&2
  exit 2
fi
framework=$1
executable=$2
bundle=$3
shift 3
launches=${LAUNCHES:-10}
actions=${ACTIONS:-100}
idle_seconds=${IDLE_SECONDS:-10}
scratch=$(mktemp -d)
pid=
trap 'if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi; rm -rf "$scratch"' EXIT

now_ms() { perl -MTime::HiRes=time -e 'printf "%.0f\n", time * 1000'; }

percentile() {
  sort -n "$1" | awk -v p="$2" '{ v[NR] = $1 } END { if (NR == 0) { print "null"; exit } i = int((NR * p + 99) / 100); if (i < 1) i = 1; printf "%.3f\n", v[i] }'
}

cpu_seconds() {
  ps -o cputime= -p "$1" | awk '{ n = split($1, t, ":"); s = 0; for (i = 1; i <= n; i++) s = s * 60 + t[i]; print s }'
}

footprint_mb() {
  vmmap --summary "$1" 2>/dev/null | awk '/^Physical footprint:/ { v = $3; u = substr(v, length(v)); n = substr(v, 1, length(v) - 1); if (u == "K") n /= 1024; if (u == "G") n *= 1024; printf "%.1f\n", n; exit }'
}

: > "$scratch/launch"
i=0
while [ "$i" -lt "$launches" ]; do
  i=$((i + 1))
  : > "$scratch/out"
  started=$(now_ms)
  "$executable" --bench-ready "$@" > "$scratch/out" 2> "$scratch/err" &
  pid=$!
  tries=0
  until grep -q '^ready_at_ms=' "$scratch/out"; do
    tries=$((tries + 1))
    if [ "$tries" -gt 3000 ] || ! kill -0 "$pid" 2>/dev/null; then
      echo "$framework printed no ready_at_ms line" >&2
      cat "$scratch/err" >&2
      exit 1
    fi
    sleep 0.01
  done
  awk -F= -v s="$started" '/^ready_at_ms=/ { print $2 - s; exit }' "$scratch/out" >> "$scratch/launch"
  if [ "$i" -lt "$launches" ]; then
    kill "$pid"
    wait "$pid" 2>/dev/null || true
    pid=
  fi
done

sleep 3
before=$(cpu_seconds "$pid")
sleep "$idle_seconds"
after=$(cpu_seconds "$pid")
idle_cpu=$(awk -v a="$after" -v b="$before" -v s="$idle_seconds" 'BEGIN { printf "%.2f", (a - b) * 100 / s }')
idle_mb=$(footprint_mb "$pid")
kill "$pid"
wait "$pid" 2>/dev/null || true
pid=

"$executable" --bench "$actions" "$@" > "$scratch/out"
awk -F= '/^action_ms=/ { print $2 }' "$scratch/out" > "$scratch/actions"
frame=$(awk -F= '/^frame=/ { print $2; exit }' "$scratch/out")
count=$(awk 'END { print NR }' "$scratch/actions")
if [ "$count" -ne "$actions" ]; then
  echo "$framework printed $count action_ms lines, not $actions" >&2
  exit 1
fi
size_mb=$(du -sk "$bundle" | awk '{ printf "%.1f", $1 / 1024 }')

printf '{"framework":"%s","machine":"%s","macos":"%s","frame":"%s","launch_p50_ms":%s,"launch_p95_ms":%s,"action_p50_ms":%s,"action_p95_ms":%s,"idle_cpu_pct":%s,"idle_mb":%s,"size_mb":%s}\n' \
  "$framework" "$(sysctl -n machdep.cpu.brand_string)" "$(sw_vers -productVersion)" "${frame:-unknown}" \
  "$(percentile "$scratch/launch" 50)" "$(percentile "$scratch/launch" 95)" \
  "$(percentile "$scratch/actions" 50)" "$(percentile "$scratch/actions" 95)" \
  "$idle_cpu" "${idle_mb:-null}" "$size_mb"
