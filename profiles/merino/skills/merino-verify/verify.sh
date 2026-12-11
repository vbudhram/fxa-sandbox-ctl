#!/usr/bin/env bash
# verify.sh [--quick|--live|--integration]   merino-py's quality tasks and tests, then the server and its API. See SKILL.md.
set -uo pipefail
S=/home/agent/merino-py LOG=/home/agent/.merino.log
rows=() rc=0
row() { rows+=("$(printf '%-5s %s' "$1" "$2")"); [ "$1" = PASS ] || rc=1; }
[ -f /run/fxa-profile/ready ] || { echo "FAIL: the profile is not ready: $(cat /run/fxa-profile/failed 2>/dev/null || echo 'see /var/log/profile-boot.log')"; exit 1; }
cd "$S" || exit 2
source /etc/agent-env.sh

verdict() { echo; echo "== verdict"; printf '%s\n' "${rows[@]}"; exit "$rc"; }
if [ "${1:-}" = --integration ]; then
  docker info > /dev/null 2>&1 || { row FAIL "Docker does not answer: this runner is not from the team's image"; verdict; }
  # The tests start their own containers on the ports of the local services.
  moon run workspace:services-down > /dev/null 2>&1
  echo "== integration tests (about 15 min)"
  timeout 2400 moon run merino:integration-test > /tmp/merino-verify-integration.log 2>&1; irc=$?
  grep -E ' (passed|failed|error)' /tmp/merino-verify-integration.log | tail -4
  [ "$irc" = 0 ] && row PASS "moon run merino:integration-test" \
    || { grep -E ' (FAILED|ERROR) ' /tmp/merino-verify-integration.log | head -30; row FAIL "moon run merino:integration-test (log: /tmp/merino-verify-integration.log)"; }
  verdict
fi

if [ "${1:-}" != --live ]; then
  # A changed lockfile or a new package: the tasks run with --no-sync.
  uv sync -q --frozen --all-groups --all-packages || row FAIL "uv sync --frozen"
  echo "== quality"
  moon run ':#quality' > /tmp/merino-verify-quality.log 2>&1 && row PASS "moon run ':#quality'" \
    || { grep -vE 'annotation-unchecked' /tmp/merino-verify-quality.log | tail -40; row FAIL "moon run ':#quality' (log: /tmp/merino-verify-quality.log)"; }
  echo "== unit tests"
  aff=(); [ "${1:-}" = --quick ] && aff=(--affected)
  moon run :unit-test "${aff[@]}" > /tmp/merino-verify-unit.log 2>&1; urc=$?
  grep -E ' (passed|failed|error)' /tmp/merino-verify-unit.log | tail -8
  [ "$urc" = 0 ] && row PASS "moon run :unit-test ${aff[*]:-}" \
    || { grep -E 'FAILED|ERROR' /tmp/merino-verify-unit.log | head -30; row FAIL "moon run :unit-test (log: /tmp/merino-verify-unit.log)"; }
fi

if [ "${1:-}" != --quick ]; then
  # With no local services, Merino retries fake-GCS for minutes before it answers.
  echo "== local services"
  moon run workspace:services-up > /tmp/merino-verify-services.log 2>&1 && row PASS "moon run workspace:services-up" \
    || { tail -15 /tmp/merino-verify-services.log; row FAIL "moon run workspace:services-up (log: /tmp/merino-verify-services.log)"; }
  echo "== Merino on :8000"
  # By name, never -f: the agent's own command line can hold this path.
  pkill -u agent -x fastapi; sleep 1
  nohup setsid uv run --frozen --no-sync fastapi run apps/merino/merino/main.py > "$LOG" 2>&1 < /dev/null &
  code() { curl -s -o /tmp/merino-verify-body -m 10 -w '%{http_code}' "localhost:8000$1"; }
  for _ in $(seq 120); do [ "$(code /__heartbeat__)" = 200 ] && break; sleep 2; done
  [ "$(code /__heartbeat__)" = 200 ] && row PASS "Merino started, and /__heartbeat__ answers 200" \
    || { tail -30 "$LOG"; row FAIL "Merino did not answer on :8000 (log: $LOG)"; }
  [ "$(code /api/v1/providers)" = 200 ] && jq -e 'length > 0' /tmp/merino-verify-body > /dev/null \
    && row PASS "/api/v1/providers lists $(jq length /tmp/merino-verify-body) providers" || row FAIL "/api/v1/providers"
  [ "$(code '/api/v1/suggest?q=mozilla')" = 200 ] && jq -e '.suggestions | type == "array"' /tmp/merino-verify-body > /dev/null \
    && row PASS "/api/v1/suggest?q=mozilla answers 200 with a suggestions list" || row FAIL "/api/v1/suggest?q=mozilla"
  grep -q 'Traceback' "$LOG" && row FAIL "the server log has a traceback (log: $LOG)" || row PASS "no traceback in the server log"
fi
echo "NOTE  not run here: the integration tests (verify.sh --integration), the coverage gate and the image builds (the repo's CI)."
verdict
