#!/usr/bin/env bash
# Exercise the shipped update branch with mocked ECS responses, including ambiguous outcomes.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
awk '/# BEGIN daytona-update-outcome/{on=1} on{print} /# END daytona-update-outcome/{on=0}' \
  "$repo_root/.github/workflows/deliver.yml" | sed -E 's/^ {12}//' > "$work/update.sh"
grep -q 'END daytona-update-outcome' "$work/update.sh"

run_case() { # name, promotion, family, update result, describe result, JSON, expected exit, expected describe count
  local name="$1" promotion="$2" service="$3" update="$4" describe="$5" response="$6" expected="$7" reads="$8"
  local rc=0
  : > "$work/calls"
  TEST_LOG="$work/calls" TEST_UPDATE="$update" TEST_DESCRIBE="$describe" TEST_RESPONSE="$response" \
    DAYTONA_PROMOTION="$promotion" family="$service" CLUSTER=cluster arn=target \
    bash -euo pipefail -c '
      count=()
      aws() {
        printf "%s:%s\n" "$2" "${AWS_MAX_ATTEMPTS:-default}" >> "$TEST_LOG"
        case "$2" in
          update-service) test "$TEST_UPDATE" = ok ;;
          describe-services) test "$TEST_DESCRIBE" = ok || return 1; printf "%s\n" "$TEST_RESPONSE" ;;
          *) return 1 ;;
        esac
      }
      . "$1"
    ' _ "$work/update.sh" > "$work/output" 2>&1 || rc=$?
  if { test "$expected" = ok && test "$rc" != 0; } || { test "$expected" = fail && test "$rc" = 0; }; then
    echo "FAIL $name: rc=$rc" >&2; exit 1
  fi
  test "$(grep -c '^update-service:' "$work/calls" || true)" = 1 \
    && test "$(grep -c '^describe-services:' "$work/calls" || true)" = "$reads" \
    || { echo "FAIL $name: unexpected ECS calls" >&2; exit 1; }
  if test "$promotion" = true && test "$service" = membl-runner-control-prod; then
    grep -qx 'update-service:1' "$work/calls" || { echo "FAIL $name: update retries not disabled" >&2; exit 1; }
    if test "$reads" = 1; then grep -qx 'describe-services:1' "$work/calls" || { echo "FAIL $name: describe retries not disabled" >&2; exit 1; }; fi
    if test "$expected" = fail; then grep -q 'UPDATE_OUTCOME_UNKNOWN.*CloudTrail' "$work/output" || { echo "FAIL $name: missing recovery guidance" >&2; exit 1; }; fi
  else
    grep -qx 'update-service:default' "$work/calls" || { echo "FAIL $name: ordinary update changed" >&2; exit 1; }
  fi
  echo "ok $name"
}

adopted='{"services":[{"serviceName":"membl-runner-control-prod","status":"ACTIVE","taskDefinition":"target"}],"failures":[]}'
wrong_target='{"services":[{"serviceName":"membl-runner-control-prod","status":"ACTIVE","taskDefinition":"old"}],"failures":[]}'
wrong_service='{"services":[{"serviceName":"other","status":"ACTIVE","taskDefinition":"target"}],"failures":[]}'
inactive='{"services":[{"serviceName":"membl-runner-control-prod","status":"INACTIVE","taskDefinition":"target"}],"failures":[]}'
multiple='{"services":[{"serviceName":"membl-runner-control-prod","status":"ACTIVE","taskDefinition":"target"},{"serviceName":"other","status":"ACTIVE","taskDefinition":"target"}],"failures":[]}'
failures='{"services":[{"serviceName":"membl-runner-control-prod","status":"ACTIVE","taskDefinition":"target"}],"failures":[{"reason":"MISSING"}]}'
run_case success true membl-runner-control-prod ok ok "$adopted" ok 0
run_case adopted true membl-runner-control-prod fail ok "$adopted" ok 1
run_case old-revision true membl-runner-control-prod fail ok "$wrong_target" fail 1
run_case wrong-service true membl-runner-control-prod fail ok "$wrong_service" fail 1
run_case inactive true membl-runner-control-prod fail ok "$inactive" fail 1
run_case multiple true membl-runner-control-prod fail ok "$multiple" fail 1
run_case failure-list true membl-runner-control-prod fail ok "$failures" fail 1
run_case missing-failures true membl-runner-control-prod fail ok '{"services":[]}' fail 1
run_case malformed true membl-runner-control-prod fail ok 'invalid json' fail 1
run_case describe-failed true membl-runner-control-prod fail fail '' fail 1
run_case off-success false membl-runner-control-prod ok ok "$adopted" ok 0
run_case off-failure false membl-runner-control-prod fail ok "$adopted" fail 0
run_case other-service true another-service-prod fail ok "$adopted" fail 0
