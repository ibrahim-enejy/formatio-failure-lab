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
curl -sS --max-time 5 "${TARGET_URL%/}/api/lab/status" || echo '{"status":"unreachable"}'
echo ""

for pid in "${PIDS[@]}"; do
  wait "$pid" || true
done

END_EPOCH="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"

SUMMARY="$(awk -v start="$START_EPOCH" -v end="$END_EPOCH" '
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
    printf "count=%d ok_200=%d timeout_503=%d other=%d min_s=%.3f max_s=%.3f wall_s=%.3f", count, ok, err503, other, min, max, elapsed;
  }
' "${TMPDIR}"/req_*.out)"

echo ""
echo "3. Burst result summary:"
echo "   ${SUMMARY}"
echo ""
echo "Check Tools > Traces, Tools > Errors, and Metrics in Formatio Dashboard."
