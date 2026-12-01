#!/usr/bin/env bash
# Exercise the guard shipped in Deliver and assert the promotion hook order.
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
  bash -euo pipefail -c '
    context="$1"; shift
    GITHUB_REPOSITORY=Palmetto-Interactive-LLC/membl-runner; GITHUB_EVENT_NAME=workflow_dispatch
    GITHUB_REF=refs/heads/main; REF_PROTECTED=true; APP=membl-runner; MODE=release; DIGEST=
    ENVIRONMENT=production; SERVICES="[\"membl-runner-control\",\"membl-runner-ingest\"]"
    for assignment in "$@"; do printf -v "${assignment%%=*}" "%s" "${assignment#*=}"; done
    . "$context"
  ' _ "$work/context.sh" "$@" >/dev/null 2>&1 || rc=$?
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

awk '/# BEGIN daytona-mode/{on=1} on{print} /# END daytona-mode/{on=0}' "$workflow" | sed -E 's/^ {10}//' > "$work/mode.sh"
grep -q 'END daytona-mode' "$work/mode.sh"
cat > "$work/python3" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$TEST_MODE"
STUB
chmod +x "$work/python3"
for mode in off on invalid; do
  rc=0
  : > "$work/output"
  PATH="$work:$PATH" TEST_MODE="$mode" GITHUB_OUTPUT="$work/output" bash -euo pipefail "$work/mode.sh" >/dev/null 2>&1 || rc=$?
  if test "$mode" = invalid; then
    test "$rc" != 0 || { echo 'FAIL invalid mode accepted' >&2; exit 1; }
  else
    active=false; test "$mode" != on || active=true
    test "$rc" = 0 && grep -qx "active=$active" "$work/output" || { echo "FAIL mode=$mode rc=$rc" >&2; exit 1; }
  fi
done

awk '/# BEGIN daytona-transition/{on=1} on{print} /# END daytona-transition/{on=0}' "$workflow" | sed -E 's/^ {10}//' > "$work/transition.sh"
grep -q 'END daytona-transition' "$work/transition.sh"
mkdir -p "$work/daytona-promotion"
printf 'baseline\n' > "$work/daytona-promotion/baseline"
cat > "$work/python3" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$TEST_LOG"
test "$TEST_TRANSITION" != failure || exit 1
printf '%s\n' "$TEST_TRANSITION"
STUB
chmod +x "$work/python3"
for transition in true false invalid failure; do
  rc=0
  : > "$work/output"
  PATH="$work:$PATH" TEST_TRANSITION="$transition" TEST_LOG="$work/call" RUNNER_TEMP="$work" GITHUB_OUTPUT="$work/output" \
    bash -euo pipefail "$work/transition.sh" >/dev/null 2>&1 || rc=$?
  if test "$transition" = true || test "$transition" = false; then
    test "$rc" = 0 && grep -qx "pending=$transition" "$work/output" || { echo "FAIL transition=$transition rc=$rc" >&2; exit 1; }
    grep -q -- 'transition --baseline baseline --source ' "$work/call" || { echo 'FAIL transition did not receive locked baseline' >&2; exit 1; }
  else
    test "$rc" != 0 || { echo "FAIL transition=$transition accepted" >&2; exit 1; }
  fi
done

python3 - "$workflow" <<'PY'
import pathlib, re, sys
s = pathlib.Path(sys.argv[1]).read_text()
assert 'daytona-v2-promotion:\n' in s
assert re.search(r'(?ms)^      daytona-v2-promotion:\n(?:(?!^      \S).)*^        type: boolean\n        default: false$', s)
assert re.search(r'(?ms)^      daytona-v2-proof:\n(?:(?!^      \S).)*^        type: string\n        default: ""$', s)
assert "inputs.daytona-v2-proof != '' && !inputs.daytona-v2-promotion" in s
assert "if: inputs.daytona-v2-promotion" in s
assert s.index('Read Daytona promotion mode') < s.index('Cut the release (tag and GitHub Release)')
assert 'actions: read # Daytona importer provenance and competing-writer checks' in s
assert s.index('release_daytona_promotion.py prove-import') < s.index('Cut the release (tag and GitHub Release)')
assert "steps.guard-daytona-mode.outputs.active == 'true' && steps.head.outputs.stale == 'true'" in s
assert "steps.daytona-mode.outputs.active == 'true' && steps.recheck.outputs.skip == 'true'" in s
assert 'release_daytona_promotion.py check-skip' in s
assert s.index('Capture live control baseline for Daytona promotion') < s.index('release_daytona_promotion.py transition') < s.index('release_daytona_promotion.py prove-import')
for name in ('Prove Daytona import provenance before release creation', 'Receive bounded Daytona preflight proof', 'Verify Daytona release against preflight proof'):
    assert "if: steps.daytona-transition.outputs.pending == 'true'" in s.split('- name: ' + name, 1)[1].split('\n      - name:', 1)[0]
assert 'release_daytona_promotion.py check-matched --baseline' in s
assert 'test "$DAYTONA_TRANSITION" = false' in s
assert s.index('Capture live control baseline for Daytona promotion') < s.index('release_daytona_promotion.py receive')
assert s.index('release_daytona_promotion.py receive') < s.index('Cut the release (tag and GitHub Release)')
assert 'release_daytona_promotion.py receive --baseline "$(cat "$workdir/baseline")"' in s
assert '--source "$workdir/source.json" --proof "$workdir/proof.json"' in s
assert s.index('Cut the release (tag and GitHub Release)') < s.index('release_daytona_promotion.py prove --target-release') < s.index('release_daytona_promotion.py prepare')
assert 'Configure image credentials for Daytona release proof' not in s
assert 'Restore ECS credentials after Daytona release proof' not in s
assert 'DAYTONA_PROOF_JSON: ${{ inputs.daytona-v2-proof }}' in s
assert s.index('release_daytona_promotion.py prepare') < s.index('write_receipt registering') < s.index('aws ecs register-task-definition --cli-input-json', s.index('write_receipt registering'))
assert s.index('write_receipt registered') < s.index('release_daytona_promotion.py registered')
assert s.index('release_daytona_promotion.py admit') < s.index('aws ecs update-service')
assert s.index('aws ecs update-service') < s.index('release_daytona_promotion.py verify')
assert 'steps.daytona-mode.outputs.active == \'true\'' in s
assert 'test "$family" = membl-runner-control-prod' in s
assert '--include TAGS' in s and 'registration_unknown' in s
assert 'actions/cache/save@caa296126883cff596d87d8935842f9db880ef25' in s
assert 'Inspect CloudTrail RegisterTaskDefinition' in s
print('Daytona guard, mode, scope and lifecycle checks passed')
PY
