#!/usr/bin/env bash
# Runs load_tests/copa_scanners.js against the isolated copy, after preflight.
# Writes the k6 scanner summary JSON and start/end timestamps (UTC) next to each other,
# so collect_results.py (--scanners / --scanner-times) can include scanner results in the verdict.
#
#   export HAFAPASS_RUSH_TARGET=rush-copy.onrender.com
#   export ISOLATED_LOAD_TARGET_ACK=I_ACKNOWLEDGE_THIS_CREATES_TEST_ORDERS_IN_AN_ISOLATED_ENVIRONMENT
#   export CLERK_SECRET_KEY=sk_test_...
#   export ORGANIZATION_ID=... SCANNER_EVENT_SLUG=... SCANNER_SESSIONS=sess_1,... SCANNER_VUS=5
#   export RUN_LABEL=copa-1
#   scripts/rush_test/run_scanners.sh
#
# Output goes to ./rush-results/<RUN_LABEL>.scanners.summary.json (override with RESULTS_DIR).
# Nothing is run if preflight fails or CLERK_SECRET_KEY is a live key.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

: "${CLERK_SECRET_KEY:?set CLERK_SECRET_KEY to the Clerk development sk_test_... secret key}"
case "$CLERK_SECRET_KEY" in
  sk_live_*)
    echo "FAIL  Refusing live Clerk secret key (sk_live_). Use a Clerk development sk_test_ key." >&2
    exit 2
    ;;
  sk_test_*) ;;
  *)
    echo "FAIL  CLERK_SECRET_KEY must start with sk_test_." >&2
    exit 2
    ;;
esac

if [[ -n "${SCANNER_EVENT_SLUG:-}" && -z "${EVENT_SLUG:-}" ]]; then
  export EVENT_SLUG="$SCANNER_EVENT_SLUG"
fi

"$here/preflight.sh"

: "${ISOLATED_LOAD_TARGET_ACK:?set ISOLATED_LOAD_TARGET_ACK (see load_tests/README.md)}"
label="${RUN_LABEL:-scanners-$(date -u +%m%d-%H%M%S)}"
label="$(printf '%s' "$label" | tr -c 'A-Za-z0-9_-' '_')"
results_dir="${RESULTS_DIR:-./rush-results}"
mkdir -p "$results_dir"
export BASE_URL="${BASE_URL:-https://$HAFAPASS_RUSH_TARGET}"
export SUMMARY_OUT="$results_dir/$label.scanners.summary.json"
rm -f "$SUMMARY_OUT" "$results_dir/$label.scanners.times.json"

k6_bin="${K6_BIN:-}"
if [[ -z "$k6_bin" ]]; then
  if command -v k6 >/dev/null 2>&1; then k6_bin="$(command -v k6)"; else k6_bin="$(mise exec k6@2.4.0 -- which k6)"; fi
fi

vus="$(python3 -c '
import os
explicit = os.environ.get("SCANNER_VUS", "").strip()
if explicit:
    print(explicit)
else:
    sessions = [item.strip() for item in os.environ.get("SCANNER_SESSIONS", "").split(",") if item.strip()]
    users = [item.strip() for item in os.environ.get("CLERK_USER_IDS", "").split(",") if item.strip()]
    print(len(sessions) or len(users) or 5)
')"
duration="${SCANNER_DURATION:-90s}"
started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "k6 scanners start $started  vus=$vus duration=$duration label=$label target=$HAFAPASS_RUSH_TARGET"
status=0
"$k6_bin" run "$repo/load_tests/copa_scanners.js" || status=$?
ended="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
python3 -c '
import json, sys
label, vus_raw, duration, started, ended, status_raw = sys.argv[1:7]
vus_val = int(vus_raw) if vus_raw.isdigit() else vus_raw
payload = {
    "label": label,
    "scenario": "copa_scanners",
    "scanner_vus": vus_val,
    "duration": duration,
    "started_utc": started,
    "ended_utc": ended,
    "k6_exit_status": int(status_raw),
}
print(json.dumps(payload, separators=(",", ":")))
' "$label" "$vus" "$duration" "$started" "$ended" "$status" > "$results_dir/$label.scanners.times.json"
echo "k6 scanners end   $ended  exit=$status (summary: $SUMMARY_OUT)"
exit "$status"
