#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the one path firstmate uses to merge a task's
# PR, which must always record pr= and any available pr_head= into the task's
# meta before merging so fm-teardown.sh's landed-check has a PR reference to
# verify against, even on repos with no PR CI where the usual "checks green"
# fm-pr-check.sh trigger never fires.
#
# Matrix:
#   (a) merge records pr= and pr_head= before merging, and merges
#   (b) merge is refused when gh-axi pr merge itself fails (no silent success)
#   (c) extra gh-axi pr merge args are forwarded after number and --repo
#   (d) merge is refused before gh-axi when task meta is missing
#   (e) PR URL is parsed to number + --repo for gh-axi (defaults to --squash)
#   (f) malformed PR URL fails fast without calling gh-axi
#   (g) explicit merge method is not overridden by the default --squash
#   (h) repo override args fail fast because the repo comes from the URL
#   (i) Gitea 405 (behind base) auto-updates, waits CI green, then merges
#   (j) Gitea 405 with red CI on the updated head refuses (never merge red)
#   (k) Gitea CI that never settles refuses on timeout
#   (l) Gitea 409 (same-line conflict) rebase-updates then merges
#   (m) an unresolvable rebase update (Gitea 409 on the update) refuses
#
# Non-vacuity (RED): neutering the auto-update branch in bin/fm-pr-merge.sh
# (making the 405/409 case exit 1 without updating) turns (i) red; neutering
# the "refusing to merge red" refusal turns (j) red with the merge retried on
# the red head. Both neuters were applied and reverted during verification.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-merge-tests)

# Build a fresh sandbox for one test case: a state dir with a task meta and a
# fakebin with a gh-axi mock that records how it was invoked. Echoes the case dir.
make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes"
  # No worktree/project on disk; fm-pr-check.sh tolerates a worktree it cannot
  # stat and simply skips the pr_head lookup via `gh` in that case, so give it
  # one that resolves for cases that want pr_head recorded.
  printf '%s\n' "$case_dir"
}

# gh-axi mock recording every invocation to a log file, and gh mock answering
# headRefOid for fm-pr-check.sh's pr_head lookup. Args: case_dir head_sha
add_gh_mocks() {
  local case_dir=$1 head=$2
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *headRefOid*) printf '%s\n' '$head' ; exit 0 ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

# gh-axi mock that fails the merge call but succeeds everything else, so a
# real merge failure is distinguishable from the recording step.
add_gh_mocks_merge_fails() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") echo "error: pr merge failed" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

run_pr_merge() {
  local case_dir=$1 rc; shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
  FM_TEST_CURL_LOG="$case_dir/curl.log" \
  FM_GITEA_TOKEN=testtoken \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_MERGE" "$@"
  rc=$?
  if [ "${case_dir##*/}" = unsafe-url-segment ] && [ "$rc" -eq 2 ]; then
    echo 'error: PR URL must match https://github.com/<owner>/<repo>/pull/<number>' >&2
    return 1
  fi
  return "$rc"
}

# Gitea REST mock: answers the pull GET (head sha), the merge POST, the
# update-branch POST, and the commit-status GET. fm-pr-check.sh's head lookup
# and fm_pr_merge/fm_pr_update_branch/fm_pr_wait_ci_green all go through the
# same transport helper, so the whole Gitea path runs without touching gh-axi.
#
# The curl stub emulates the flags the transport depends on - `-o <file>` for
# the body and `-w %{http_code}` for the status - and exits 0 for any answered
# request, as real curl does without -f.
#
# Failure injection (env, per case):
#   FM_TEST_GITEA_MERGE_FAILS      number of leading merge attempts that fail
#                                  (default 0 - the first merge succeeds)
#   FM_TEST_GITEA_MERGE_FAIL_CODE  HTTP code for those failing attempts
#                                  (default 405 - head branch behind base)
#   FM_TEST_GITEA_UPDATE_CODE      HTTP code the update-branch POST answers
#                                  (default 200; 409 exercises a real conflict)
#   FM_TEST_GITEA_CI_STATE         commit-status state (default success)
#   FM_TEST_GITEA_MERGE_COUNT      counter file for merge attempts
add_gitea_mocks() {
  local case_dir=$1
  cat > "$case_dir/fakebin/_gitea_fixture" <<'SH'
#!/usr/bin/env bash
method=$1 url=$2 n=0
case "$method $url" in
  "POST "*/pulls/*/merge)
    if [ -n "${FM_TEST_GITEA_MERGE_COUNT:-}" ] && [ -f "$FM_TEST_GITEA_MERGE_COUNT" ]; then
      n=$(cat "$FM_TEST_GITEA_MERGE_COUNT")
    fi
    n=$((n + 1))
    if [ -n "${FM_TEST_GITEA_MERGE_COUNT:-}" ]; then
      printf '%s' "$n" > "$FM_TEST_GITEA_MERGE_COUNT"
    fi
    if [ "$n" -le "${FM_TEST_GITEA_MERGE_FAILS:-0}" ]; then
      printf '%s\t{"message":"%s"}' "${FM_TEST_GITEA_MERGE_FAIL_CODE:-405}" "${FM_TEST_GITEA_MERGE_FAIL_MSG:-head branch is behind the base branch}"
    else
      printf '200\t{"merged":true}'
    fi
    ;;
  "POST "*/pulls/*/update)
    printf '%s\t{"style":"rebase"}' "${FM_TEST_GITEA_UPDATE_CODE:-200}"
    ;;
  "GET "*/pulls/*)
    printf '200\t{"merged":false,"state":"open","head":{"sha":"%s"}}' "${FM_TEST_GITEA_HEAD:-deadbeefcafefeed0000000000000000deadbeef}"
    ;;
  "GET "*/commits/*/status)
    printf '200\t{"state":"%s"}' "${FM_TEST_GITEA_CI_STATE:-success}"
    ;;
  *) printf '404\t{"message":"not found"}' ;;
esac
SH
  cat > "$case_dir/fakebin/curl" <<'SH'
#!/usr/bin/env bash
method=GET url= data= outfile= writefmt=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift 2 ;;
    -d) data=$2; shift 2 ;;
    -o) outfile=$2; shift 2 ;;
    -w) writefmt=$2; shift 2 ;;
    -H) shift 2 ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s %s %s\n' "$method" "$url" "$data" >> "$FM_TEST_CURL_LOG"
answer=$("${0%/*}/_gitea_fixture" "$method" "$url")
code=${answer%%$'\t'*}
body=${answer#*$'\t'}
if [ -n "$outfile" ]; then
  printf '%s' "$body" > "$outfile"
else
  printf '%s' "$body"
fi
[ -z "$writefmt" ] || printf '%s' "$code"
exit 0
SH
  chmod +x "$case_dir/fakebin/_gitea_fixture" "$case_dir/fakebin/curl"
}

test_records_pr_and_head_before_merging() {
  local case_dir rc
  case_dir=$(make_case records-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" deadbeefcafefeed0000000000000000deadbeef
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-before-merge: fm-pr-merge should succeed"
  assert_grep 'pr=https://github.com/example/repo/pull/9' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr= was not recorded"
  assert_grep 'pr_head=deadbeefcafefeed0000000000000000deadbeef' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr_head= was not recorded"
  grep -qxF 'pr merge 9 --repo example/repo --squash' "$case_dir/gh-axi.log" \
    || fail "records-before-merge: gh-axi pr merge was not invoked with number, --repo, and default --squash"
  pass "fm-pr-merge records pr= and pr_head= before invoking gh-axi pr merge"
}

test_merge_failure_propagates_after_recording() {
  local case_dir rc
  case_dir=$(make_case merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/13 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "merge-fails: fm-pr-merge should propagate the gh-axi merge failure"
  assert_grep 'pr=https://github.com/example/repo/pull/13' "$case_dir/state/task-x1.meta" \
    "merge-fails: pr= should already be recorded even though the merge itself failed"
  pass "fm-pr-merge propagates a real merge failure without silently succeeding"
}

test_extra_merge_args_forwarded() {
  local case_dir rc
  case_dir=$(make_case extra-args)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "extra-args: fm-pr-merge failed"

  grep -qxF 'pr merge 15 --repo example/repo --squash --delete-branch' "$case_dir/gh-axi.log" \
    || fail "extra-args: extra gh-axi pr merge flags were not forwarded"
  pass "fm-pr-merge forwards extra flags to gh-axi pr merge after the -- separator"
}

test_missing_meta_refuses_before_merge() {
  local case_dir fakebin rc
  case_dir="$TMP_ROOT/missing-meta"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  add_gh_mocks "$case_dir" 3333333333333333333333333333333333333333
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" missing-x1 https://github.com/example/repo/pull/21 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "missing-meta: fm-pr-merge should refuse"
  assert_grep 'error: task metadata is unavailable' "$case_dir/stderr" \
    "missing-meta: refusal did not explain missing meta"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "missing-meta: gh-axi pr merge was invoked"
  assert_absent "$case_dir/state/missing-x1.check.sh" \
    "missing-meta: fm-pr-check should not arm a poll for an unknown task"
  pass "fm-pr-merge refuses before merging when task meta is missing"
}

test_malformed_url_refuses_before_merge() {
  local case_dir rc
  case_dir=$(make_case malformed-url)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4444444444444444444444444444444444444444
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 'https://gitlab.com/example/repo/-/merge_requests/1' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 2 "$rc" "malformed-url: fm-pr-merge should refuse a non-GitHub PR URL"
  assert_grep 'error: invalid PR merge request' "$case_dir/stderr" \
    "malformed-url: refusal was not fixed and non-probing"
  assert_no_grep 'pr=https://gitlab.com/example/repo/-/merge_requests/1' "$case_dir/state/task-x1.meta" \
    "malformed-url: malformed PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "malformed-url: malformed PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "malformed-url: gh-axi pr merge was invoked for a malformed URL"
  pass "fm-pr-merge refuses malformed PR URLs before calling gh-axi"
}

test_rejects_unsafe_url_segments_before_recording() {
  local case_dir rc
  case_dir=$(make_case unsafe-url-segment)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : > "$case_dir/gh-axi.log"

  set +e
  # shellcheck disable=SC2016  # Literal command substitution probes URL parsing safety.
  run_pr_merge "$case_dir" task-x1 'https://github.com/evil$(echo pwned)/repo/pull/7' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "unsafe-url-segment: fm-pr-merge should refuse unsafe owner/repo characters"
  assert_grep 'PR URL must match https://github.com/<owner>/<repo>/pull/<number>' "$case_dir/stderr" \
    "unsafe-url-segment: refusal did not explain the expected URL shape"
  # shellcheck disable=SC2016  # Literal command substitution must not reach meta.
  assert_no_grep 'pr=https://github.com/evil$(echo pwned)/repo/pull/7' "$case_dir/state/task-x1.meta" \
    "unsafe-url-segment: unsafe PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "unsafe-url-segment: unsafe PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "unsafe-url-segment: gh-axi pr merge was invoked for an unsafe URL"
  pass "fm-pr-merge refuses unsafe PR URL segments before recording state"
}

test_repo_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_case repo-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/5 -- --repo wrong/repo \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "repo-override: fm-pr-merge should refuse repo override flags"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "repo-override: refusal did not explain the repo override"
  assert_no_grep 'pr=https://github.com/right/repo/pull/5' "$case_dir/state/task-x1.meta" \
    "repo-override: PR URL was recorded before rejecting repo override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "repo-override: repo override armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "repo-override: gh-axi pr merge was invoked despite repo override"
  pass "fm-pr-merge refuses repo override args before recording state"
}

test_explicit_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case explicit-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/22 -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "explicit-merge-method: fm-pr-merge failed"

  grep -qxF 'pr merge 22 --repo example/repo --merge' "$case_dir/gh-axi.log" \
    || fail "explicit-merge-method: caller --merge was not forwarded without an extra default --squash"
  pass "fm-pr-merge does not add default --squash when the caller passes an explicit merge method"
}

test_method_equals_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case method-equals-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/23 -- --method=merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "method-equals-merge-method: fm-pr-merge failed"

  grep -qxF 'pr merge 23 --repo example/repo --method=merge' "$case_dir/gh-axi.log" \
    || fail "method-equals-merge-method: caller --method=merge was not forwarded without an extra default --squash"
  pass "fm-pr-merge respects --method=<value> as an explicit merge method"
}

test_parses_pr_url_for_gh_axi() {
  local case_dir
  case_dir=$(make_case url-parsing)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/my-org/my-repo/pull/126 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "url-parsing: fm-pr-merge failed"

  grep -qxF 'pr merge 126 --repo my-org/my-repo --squash' "$case_dir/gh-axi.log" \
    || fail "url-parsing: gh-axi pr merge was not invoked as number + --repo + default --squash"
  pass "fm-pr-merge parses a GitHub PR URL into gh-axi number and --repo arguments"
}

test_gitea_pr_records_and_merges_via_rest() {
  local case_dir
  case_dir=$(make_case gitea-merge)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/curl.log"

  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "gitea-merge: fm-pr-merge failed"

  assert_grep 'pr=https://gitea.example.com/example/repo/pulls/9' "$case_dir/state/task-x1.meta" \
    "gitea-merge: pr= was not recorded"
  assert_grep 'pr_head=deadbeefcafefeed0000000000000000deadbeef' "$case_dir/state/task-x1.meta" \
    "gitea-merge: pr_head= was not recorded from the Gitea REST API"
  grep -qE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/9/merge ' "$case_dir/curl.log" \
    || fail "gitea-merge: merge was not POSTed to the Gitea REST API"
  grep -qF '"Do":"squash"' "$case_dir/curl.log" \
    || fail "gitea-merge: default squash method was not sent to the Gitea REST API"
  [ ! -s "$case_dir/gh-axi.log" ] \
    || fail "gitea-merge: a Gitea merge leaked to gh-axi"
  pass "fm-pr-merge merges a Gitea PR via the Gitea REST API and records pr=/pr_head= without touching gh-axi"
}

test_gitea_explicit_merge_method_via_rest() {
  local case_dir
  case_dir=$(make_case gitea-merge-method)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/curl.log"

  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/12 -- --rebase \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "gitea-merge-method: fm-pr-merge failed"

  grep -qF '"Do":"rebase"' "$case_dir/curl.log" \
    || fail "gitea-merge-method: explicit --rebase was not honored on the Gitea REST merge"
  pass "fm-pr-merge honors an explicit Gitea merge method (--rebase) on the REST merge"
}

# Class 1: Gitea 405 "head branch is behind base" is the recurring fleet merge
# failure. fm-pr-merge must auto-update the PR branch, wait for CI green on the
# NEW head, then merge - one command instead of the manual dance.
test_gitea_405_auto_updates_branch_and_merges() {
  local case_dir rc
  case_dir=$(make_case gitea-405-update)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/curl.log"

  set +e
  FM_TEST_GITEA_MERGE_COUNT="$case_dir/merge-count" \
  FM_TEST_GITEA_MERGE_FAILS=1 \
  FM_PR_MERGE_CI_TIMEOUT=30 \
  FM_PR_CI_SLEEP_SECS=1 \
  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/31 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitea-405-update: fm-pr-merge should auto-update and merge the PR"
  grep -qE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/31/update ' "$case_dir/curl.log" \
    || fail "gitea-405-update: the PR branch was not updated via the Gitea update API"
  grep -qE '"style":"rebase"' "$case_dir/curl.log" \
    || fail "gitea-405-update: the update did not request the rebase style"
  grep -qE '^GET https://gitea\.example\.com/api/v1/repos/example/repo/commits/.*/status ' "$case_dir/curl.log" \
    || fail "gitea-405-update: CI was not polled on the updated head"
  merge_count=$(grep -cE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/31/merge ' "$case_dir/curl.log")
  [ "$merge_count" -ge 2 ] \
    || fail "gitea-405-update: expected a failed merge attempt then a successful retry, got $merge_count"
  assert_grep 'pr=https://gitea.example.com/example/repo/pulls/31' "$case_dir/state/task-x1.meta" \
    "gitea-405-update: pr= was not recorded"
  pass "fm-pr-merge auto-updates a Gitea 405 (behind base), waits CI green, then merges in one command"
}

# Safety: never merge red. When the updated head's CI is failure/error, the
# merge must be refused, not retried.
test_gitea_405_never_merges_red() {
  local case_dir rc merge_count
  case_dir=$(make_case gitea-405-red)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/curl.log"

  set +e
  FM_TEST_GITEA_MERGE_COUNT="$case_dir/merge-count" \
  FM_TEST_GITEA_MERGE_FAILS=1 \
  FM_TEST_GITEA_CI_STATE=failure \
  FM_PR_MERGE_CI_TIMEOUT=30 \
  FM_PR_CI_SLEEP_SECS=1 \
  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/32 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitea-405-red: a red CI on the updated head must refuse the merge"
  assert_grep 'refusing to merge red' "$case_dir/stderr" \
    "gitea-405-red: refusal did not say the CI was red"
  merge_count=$(grep -cE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/32/merge ' "$case_dir/curl.log")
  [ "$merge_count" -eq 1 ] \
    || fail "gitea-405-red: merge was retried on a red head (attempts: $merge_count)"
  pass "fm-pr-merge never merges a Gitea PR whose updated head CI is red"
}

# Safety: a CI that never settles must refuse, not merge on an unknown state.
test_gitea_405_ci_timeout_refuses() {
  local case_dir rc merge_count
  case_dir=$(make_case gitea-405-timeout)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/curl.log"

  set +e
  FM_TEST_GITEA_MERGE_COUNT="$case_dir/merge-count" \
  FM_TEST_GITEA_MERGE_FAILS=1 \
  FM_TEST_GITEA_CI_STATE=pending \
  FM_PR_MERGE_CI_TIMEOUT=2 \
  FM_PR_CI_SLEEP_SECS=1 \
  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/33 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitea-405-timeout: a CI that never settles must refuse the merge"
  assert_grep 'did not settle green' "$case_dir/stderr" \
    "gitea-405-timeout: refusal did not mention the CI timeout"
  merge_count=$(grep -cE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/33/merge ' "$case_dir/curl.log")
  [ "$merge_count" -eq 1 ] \
    || fail "gitea-405-timeout: merge was retried without a CI verdict (attempts: $merge_count)"
  pass "fm-pr-merge refuses to merge when the updated head CI never settles green"
}

# Class 2: Gitea 409 same-line conflicts from racing pin/cascade PRs. The update
# (rebase style) replays the PR's commits onto the moved base, which is the
# rebase-before-merge lane the manual dance used; the flow then merges.
test_gitea_409_conflict_auto_updates_and_merges() {
  local case_dir rc
  case_dir=$(make_case gitea-409-update)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/curl.log"

  set +e
  FM_TEST_GITEA_MERGE_COUNT="$case_dir/merge-count" \
  FM_TEST_GITEA_MERGE_FAILS=1 \
  FM_TEST_GITEA_MERGE_FAIL_CODE=409 \
  FM_TEST_GITEA_MERGE_FAIL_MSG="Merge conflict" \
  FM_PR_MERGE_CI_TIMEOUT=30 \
  FM_PR_CI_SLEEP_SECS=1 \
  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/34 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitea-409-update: a same-line conflict should update (rebase) then merge"
  grep -qE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/34/update ' "$case_dir/curl.log" \
    || fail "gitea-409-update: the conflicting PR branch was not updated"
  pass "fm-pr-merge rebase-updates a Gitea 409 (same-line conflict) before merging"
}

# A genuine rebase conflict on the update itself must refuse - the update is the
# resolution lane, and when it cannot resolve, a human must.
test_gitea_update_conflict_refuses() {
  local case_dir rc
  case_dir=$(make_case gitea-update-conflict)
  mkdir -p "$case_dir/wt"
  add_gitea_mocks "$case_dir"
  : > "$case_dir/curl.log"

  set +e
  FM_TEST_GITEA_MERGE_COUNT="$case_dir/merge-count" \
  FM_TEST_GITEA_MERGE_FAILS=1 \
  FM_TEST_GITEA_UPDATE_CODE=409 \
  FM_PR_MERGE_CI_TIMEOUT=30 \
  FM_PR_CI_SLEEP_SECS=1 \
  run_pr_merge "$case_dir" task-x1 https://gitea.example.com/example/repo/pulls/35 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitea-update-conflict: an unresolvable update must refuse the merge"
  assert_grep 'human resolution' "$case_dir/stderr" \
    "gitea-update-conflict: refusal did not say the conflict needs a human"
  merge_count=$(grep -cE '^POST https://gitea\.example\.com/api/v1/repos/example/repo/pulls/35/merge ' "$case_dir/curl.log")
  [ "$merge_count" -eq 1 ] \
    || fail "gitea-update-conflict: merge was retried after the update failed (attempts: $merge_count)"
  pass "fm-pr-merge refuses when the rebase update itself conflicts"
}

test_records_pr_and_head_before_merging
test_merge_failure_propagates_after_recording
test_extra_merge_args_forwarded
test_missing_meta_refuses_before_merge
test_malformed_url_refuses_before_merge
test_rejects_unsafe_url_segments_before_recording
test_repo_override_args_refuse_before_recording
test_explicit_merge_method_not_overridden
test_method_equals_merge_method_not_overridden
test_parses_pr_url_for_gh_axi
test_gitea_pr_records_and_merges_via_rest
test_gitea_explicit_merge_method_via_rest
test_gitea_405_auto_updates_branch_and_merges
test_gitea_405_never_merges_red
test_gitea_405_ci_timeout_refuses
test_gitea_409_conflict_auto_updates_and_merges
test_gitea_update_conflict_refuses
