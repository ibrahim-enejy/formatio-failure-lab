#!/usr/bin/env bash
set -euo pipefail

TARGET_URL="${1:-http://localhost:3000}"
CONCURRENCY=20
HEALTHY=0

for arg in "${@:2}"; do
  if [ "$arg" = "--healthy" ]; then
    HEALTHY=1
  elif [[ "$arg" =~ ^[0-9]+$ ]]; then
    CONCURRENCY="$arg"
  else
    echo "Usage: $0 [TARGET_URL] [CONCURRENCY] [--healthy]" >&2
    exit 1
  fi
done

ENDPOINT="${TARGET_URL%/}/api/lab/scenarios/05-pool-lockup"
MODE_LABEL="broken (N+1 queries holding DB pool=5)"
if [ "$HEALTHY" -eq 1 ]; then
  ENDPOINT="${ENDPOINT}?healthy=1"
  MODE_LABEL="healthy (batched ANY(\$1) query)"
fi

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "=========================================================="
echo "Scenario 05: PostgreSQL Connection Pool Starvation"
echo "Mode:        ${MODE_LABEL}"
echo "Concurrency: ${CONCURRENCY} simultaneous requests"
echo "Target:      ${ENDPOINT}"
echo "=========================================================="

START_EPOCH="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"

echo "1. Launching ${CONCURRENCY} parallel POST requests..."
PIDS=()
for i in $(seq 1 "$CONCURRENCY"); do
  (
    curl -sS -o /dev/null -w "%{http_code} %{time_total}\n" -X POST "${ENDPOINT}" > "${TMPDIR}/req_${i}.out" || echo "000 0.000" > "${TMPDIR}/req_${i}.out"
  ) &
  PIDS+=("$!")
done

sleep 0.4
echo ""
echo "2. Probing /api/lab/status mid-burst (pool saturation snapshot)..."
STATUS_FILE="${TMPDIR}/status.json"
if curl -sS --max-time 5 "${TARGET_URL%/}/api/lab/status" > "${STATUS_FILE}"; then
  if command -v node >/dev/null 2>&1; then
    node -e '
      const fs = require("fs");
      try {
        const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const mem = d.memory || {};
        const pool = d.db_pool || {};
        console.log(`   status:  ${d.status || "unknown"} | heap_used_mb: ${mem.heap_used_mb ?? "?"} MB`);
        console.log(`   db_pool: ${pool.name || "?"} | max: ${pool.max ?? "?"} | in_use: ${pool.in_use ?? "?"} | waiting: ${pool.waiting ?? "?"} | timeout_ms: ${pool.acquire_timeout_ms ?? "?"}`);
      } catch (_err) {
        console.log("   " + fs.readFileSync(process.argv[1], "utf8").trim());
      }
    ' "${STATUS_FILE}"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c '
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read().strip()
try:
    d = json.loads(raw)
    mem = d.get("memory") or {}
    pool = d.get("db_pool") or {}
    print(f"   status:  {d.get(\"status\", \"unknown\")} | heap_used_mb: {mem.get(\"heap_used_mb\", \"?\")} MB")
    print(f"   db_pool: {pool.get(\"name\", \"?\")} | max: {pool.get(\"max\", \"?\")} | in_use: {pool.get(\"in_use\", \"?\")} | waiting: {pool.get(\"waiting\", \"?\")} | timeout_ms: {pool.get(\"acquire_timeout_ms\", \"?\")}")
except Exception:
    print("   " + raw)
' "${STATUS_FILE}"
  else
    echo "   $(cat "${STATUS_FILE}")"
  fi
else
  echo "   status:  unreachable"
fi

for pid in "${PIDS[@]}"; do
  wait "$pid" || true
done

END_EPOCH="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"

echo ""
echo "3. Burst result summary:"
awk -v start="$START_EPOCH" -v end="$END_EPOCH" '
  BEGIN { ok=0; err503=0; other=0; min=999999; max=0; count=0 }
  {
    code=$1+0; t=$2+0; count++;
    if (code==200) ok++;
    else if (code==503) err503++;
    else other++;
    if (t < min) min=t;
    if (t > max) max=t;
  }
  END {
    elapsed = end - start;
    if (count == 0) { min = 0; max = 0; }
    printf "   HTTP 200 (OK):                       %d / %d\n", ok, count;
    printf "   HTTP 503 (PoolAcquireTimeoutError):  %d / %d\n", err503, count;
    printf "   Other HTTP status:                   %d / %d\n", other, count;
    printf "   Latency range (min / max):           %.3fs / %.3fs\n", min, max;
    printf "   Total wall time:                     %.3fs\n", elapsed;
  }
' "${TMPDIR}"/req_*.out
echo ""
echo "Check Tools > Traces, Tools > Errors, and Metrics in Formatio Dashboard."
