#!/usr/bin/env bash
# Exercise the guard shipped in Deliver and assert the activation hold and hook order.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
workflow="$repo_root/.github/workflows/deliver.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
awk '/# BEGIN daytona-context/{on=1} on{print} /# END daytona-context/{on=0}' "$workflow" | sed -E 's/^ {10}//' > "$work/context.sh"
grep -q 'END daytona-context' "$work/context.sh"

check() {
  local expected="$1"; shift
  local rc=0
  env GITHUB_REPOSITORY=Palmetto-Interactive-LLC/membl-runner GITHUB_EVENT_NAME=workflow_dispatch \
    GITHUB_REF=refs/heads/main REF_PROTECTED=true APP=membl-runner MODE=release DIGEST= \
    ENVIRONMENT=production SERVICES='["membl-runner-control","membl-runner-ingest"]' "$@" \
    bash -euo pipefail "$work/context.sh" >/dev/null 2>&1 || rc=$?
  if { test "$expected" = pass && test "$rc" != 0; } || { test "$expected" = fail && test "$rc" = 0; }; then
    echo "FAIL context expected $expected: $*" >&2; exit 1
  fi
}
check pass
check pass ENVIRONMENT=
check fail GITHUB_REPOSITORY=other/repo
check fail APP=other
check fail MODE=staging
check fail DIGEST=sha256:bad
check fail ENVIRONMENT=staging
check fail GITHUB_EVENT_NAME=push
check fail GITHUB_REF=refs/heads/branch
check fail REF_PROTECTED=false
check fail SERVICES='[]'
check fail SERVICES='["membl-runner-control","membl-runner-control"]'
check fail SERVICES='not json'

awk '/# BEGIN daytona-provenance-hold/{on=1} on{print} /# END daytona-provenance-hold/{on=0}' "$workflow" | sed -E 's/^ {10}//' > "$work/hold.sh"
grep -q 'END daytona-provenance-hold' "$work/hold.sh"
cat > "$work/python3" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$TEST_MODE"
STUB
chmod +x "$work/python3"
for mode in off on invalid; do
  rc=0
  PATH="$work:$PATH" TEST_MODE="$mode" bash -euo pipefail "$work/hold.sh" >/dev/null 2>&1 || rc=$?
  if { test "$mode" = off && test "$rc" != 0; } || { test "$mode" != off && test "$rc" = 0; }; then
    echo "FAIL provenance hold mode=$mode rc=$rc" >&2; exit 1
  fi
done

python3 - "$workflow" <<'PY'
import pathlib, re, sys
s = pathlib.Path(sys.argv[1]).read_text()
assert 'daytona-v2-promotion:\n' in s
assert re.search(r'(?ms)^      daytona-v2-promotion:\n(?:(?!^      \S).)*^        type: boolean\n        default: false$', s)
assert "if: inputs.daytona-v2-promotion" in s
assert s.count('IMPORT_PROVENANCE_UNAVAILABLE') == 2
assert s.index('Read Daytona promotion mode') < s.index('Cut the release (tag and GitHub Release)')
assert 'grant actions: read here and on' in s
assert s.index('Hold Daytona activation without trusted import provenance') < s.index('Require the deploy switch and wiring')
assert s.index('Capture live control baseline for Daytona promotion') < s.index('Configure image credentials for Daytona release proof')
assert s.index('Configure image credentials for Daytona release proof') < s.index('release_daytona_promotion.py prove')
assert s.index('release_daytona_promotion.py prove') < s.index('Restore ECS credentials after Daytona release proof')
assert s.index('Restore ECS credentials after Daytona release proof') < s.index('release_daytona_promotion.py prepare')
assert s.index('release_daytona_promotion.py prepare') < s.index('write_receipt registering') < s.index('aws ecs register-task-definition --cli-input-json', s.index('write_receipt registering'))
assert s.index('write_receipt registered') < s.index('release_daytona_promotion.py registered')
assert s.index('release_daytona_promotion.py admit') < s.index('aws ecs update-service')
assert s.index('aws ecs update-service') < s.index('release_daytona_promotion.py verify')
assert 'steps.daytona-mode.outputs.active == \'true\'' in s
assert 'test "$family" = membl-runner-control-prod' in s
assert '--include TAGS' in s and 'registration_unknown' in s
assert 'actions/cache/save@caa296126883cff596d87d8935842f9db880ef25' in s
assert 'Inspect CloudTrail RegisterTaskDefinition' in s
print('Daytona guard, hold, scope and lifecycle checks passed')
PY
