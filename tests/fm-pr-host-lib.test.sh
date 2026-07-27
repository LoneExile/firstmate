#!/usr/bin/env bash
# tests/fm-pr-host-lib.test.sh - the host-agnostic PR library (bin/fm-pr-host-lib.sh)
# that lets firstmate's check/merge/teardown machinery drive a Gitea PR the same
# way it drives a GitHub one.
#
# Matrix:
#   (a) host detection: github.com -> github, any other host -> gitea
#   (b) URL parse accepts GitHub /pull/ and Gitea /pulls/ with correct fields
#   (c) URL parse rejects unsafe segments and malformed URLs for BOTH hosts
#   (d) Gitea state/head/merge resolve via the REST API (mocked curl)
#   (e) GitHub dispatches via gh and never leaks to curl
#   (f) fm_pr_url_from_worktree builds canonical /pulls/ (Gitea) and /pull/ (GitHub)
#       URLs from https and git@ origins, and fails without an origin
#   (g) fm_pr_number_from_branch maps a Gitea branch head to its PR number
#   (h) teardown containment chain (no PR_URL): branch -> number -> url -> state,
#       including the fail-safe when a worktree has no origin (must NOT false-land)
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

LIB="$ROOT/bin/fm-pr-host-lib.sh"
# shellcheck source=bin/fm-pr-host-lib.sh
. "$LIB"

TMP_ROOT=$(fm_test_tmproot fm-pr-host-lib-tests)

# --- fakebin: curl / tea / gh / gh-axi stubs that answer by URL, logging
# invocations. The stubs return exactly the Gitea REST shapes the real lib
# parses with jq (proven against the real lib), so these exercise the actual
# library code paths.
#
# The curl stub emulates the two flags the transport actually depends on:
# `-o <file>` (body to a file) and `-w %{http_code}` (status to stdout), and it
# exits 0 for any answered request - including a 404 - exactly as real curl does
# without -f. A transport failure is a NON-ZERO exit with no status printed,
# which is what the separate "unreachable" stub below simulates.
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
export FM_TEST_CURL_LOG="$TMP_ROOT/curl.log"
export FM_TEST_TEA_LOG="$TMP_ROOT/tea.log"
export FM_TEST_GH_AXI_LOG="$TMP_ROOT/gh-axi.log"
: > "$FM_TEST_CURL_LOG"
: > "$FM_TEST_TEA_LOG"
: > "$FM_TEST_GH_AXI_LOG"

# Shared fixture: the Gitea REST answers both transports must agree on.
# Echoes "<status>\t<body>" for a method+URL pair.
cat > "$FAKEBIN/_gitea_fixture" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "POST "*/pulls/70/merge) printf '200\t' ;;
  "POST "*/pulls/71/merge) printf '200\t' ;;
  "POST "*/pulls/72/merge) printf '405\t{"message":"The head branch is behind the base branch"}' ;;
  "GET "*/pulls/70) printf '200\t{"merged":true,"state":"closed","head":{"sha":"deadbeefcafefeed0000000000000000deadbeef"}}' ;;
  "GET "*/pulls/71) printf '200\t{"merged":false,"state":"open","head":{"sha":"cafe000000000000000000000000000000000cafe"}}' ;;
  "GET "*/pulls/72) printf '200\t{"merged":false,"state":"open","head":{"sha":"beef000000000000000000000000000000000beef"}}' ;;
  "GET "*"/pulls?"*) printf '200\t[{"number":70,"head":{"ref":"feat/merged"}},{"number":71,"head":{"ref":"feat/open"}}]' ;;
  *) printf '404\t{"message":"not found"}' ;;
esac
SH
chmod +x "$FAKEBIN/_gitea_fixture"

cat > "$FAKEBIN/curl" <<'SH'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$FM_TEST_CURL_LOG"
method=GET url= outfile= writefmt=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift 2 ;;
    -o) outfile=$2; shift 2 ;;
    -w) writefmt=$2; shift 2 ;;
    -H|-d) shift 2 ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
answer=$("$(dirname "$0")/_gitea_fixture" "$method" "$url")
code=${answer%%$'\t'*}
body=${answer#*$'\t'}
if [ -n "$outfile" ]; then printf '%s' "$body" > "$outfile"; else printf '%s' "$body"; fi
[ -z "$writefmt" ] || printf '%s' "$code"
exit 0
SH

# `tea api` fidelity, proven against tea 0.14.2: under -i it writes the HTTP
# status line to STDERR and the body to stdout, and it exits 0 even for a 4xx.
# Detecting a real error therefore requires reading that status line, which is
# exactly what the library does.
cat > "$FAKEBIN/tea" <<'SH'
#!/usr/bin/env bash
printf 'tea %s\n' "$*" >> "$FM_TEST_TEA_LOG"
if [ "${1:-}" = logins ] && [ "${2:-}" = list ]; then
  printf '[{"name":"fmtest-login","url":"https://private-git.ocin.cloud","user":"fmtest"}]'
  exit 0
fi
[ "${1:-}" = api ] || exit 1
shift
method=GET url= data=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -i) shift ;;
    --login|-X|-d) [ "$1" != -X ] || method=$2; [ "$1" != -d ] || data=$2; shift 2 ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf 'tea-api %s %s %s\n' "$method" "$url" "$data" >> "$FM_TEST_TEA_LOG"
answer=$("$(dirname "$0")/_gitea_fixture" "$method" "$url")
printf 'HTTP/1.1 %s STATUS\n' "${answer%%$'\t'*}" >&2
printf '%s' "${answer#*$'\t'}"
exit 0
SH
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *headRefOid*) printf 'abc1230000000000000000000000000000000abc\n' ;;
  *) printf 'MERGED\n' ;;
esac
exit 0
SH
cat > "$FAKEBIN/gh-axi" <<'SH'
#!/usr/bin/env bash
printf 'gh-axi %s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
exit 0
SH
chmod +x "$FAKEBIN/curl" "$FAKEBIN/tea" "$FAKEBIN/gh" "$FAKEBIN/gh-axi"
export PATH="$FAKEBIN:$PATH"
export FM_GITEA_TOKEN=testtoken
HEALTHY_PATH=$PATH

# --- transport-condition fixtures (the live 2026-07-26 blocker) --------------
#
# NO_HTTP_PATH: the HTTP client is absent entirely. It holds only the externals
# the Gitea path genuinely needs, so `command -v curl` fails for real rather
# than being shadowed by a stub that still exists on PATH. `bash` and `dirname`
# are here because the stubs themselves are `#!/usr/bin/env bash` scripts, and
# env resolves the interpreter through this same PATH.
NO_HTTP_PATH_DIR="$TMP_ROOT/no-http-bin"
mkdir -p "$NO_HTTP_PATH_DIR"
for _b in bash dirname jq mktemp sed rm cat git; do
  _p=$(command -v "$_b") && ln -sf "$_p" "$NO_HTTP_PATH_DIR/$_b"
done
ln -sf "$FAKEBIN/tea" "$NO_HTTP_PATH_DIR/tea"
ln -sf "$FAKEBIN/_gitea_fixture" "$NO_HTTP_PATH_DIR/_gitea_fixture"
NO_HTTP_PATH="$NO_HTTP_PATH_DIR"

# UNREACHABLE_PATH: the HTTP client exists but cannot reach the host, which is
# how the live failure presented ("(6) Could not resolve host"). Non-zero exit,
# no status printed - the library must read that as "no answer", not as an
# authoritative one.
UNREACHABLE_DIR="$TMP_ROOT/unreachable-bin"
mkdir -p "$UNREACHABLE_DIR"
cat > "$UNREACHABLE_DIR/curl" <<'SH'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$FM_TEST_CURL_LOG"
echo "curl: (6) Could not resolve host: private-git.ocin.cloud" >&2
exit 6
SH
chmod +x "$UNREACHABLE_DIR/curl"
UNREACHABLE_PATH="$UNREACHABLE_DIR:$HEALTHY_PATH"

# DEAD_BOTH_PATH: neither transport can reach the host. `tea` here exits
# non-zero with no status line, the shape tea produces when the request never
# reaches a server.
DEAD_BOTH_DIR="$TMP_ROOT/dead-both-bin"
mkdir -p "$DEAD_BOTH_DIR"
cp "$UNREACHABLE_DIR/curl" "$DEAD_BOTH_DIR/curl"
cat > "$DEAD_BOTH_DIR/tea" <<'SH'
#!/usr/bin/env bash
printf 'tea %s\n' "$*" >> "$FM_TEST_TEA_LOG"
if [ "${1:-}" = logins ] && [ "${2:-}" = list ]; then
  printf '[{"name":"fmtest-login","url":"https://private-git.ocin.cloud","user":"fmtest"}]'
  exit 0
fi
echo "Error: request failed" >&2
exit 1
SH
chmod +x "$DEAD_BOTH_DIR/curl" "$DEAD_BOTH_DIR/tea"
DEAD_BOTH_PATH="$DEAD_BOTH_DIR:$HEALTHY_PATH"

# The library latches "the HTTP client is dead" for the life of the process so a
# run against a dead client pays its timeout once. Every case must start from a
# clean latch, or a case that simulates a dead client would silently route later
# cases through tea and let an "HTTP path unchanged" assertion pass via tea.
reset_transport_state() {
  PATH=$HEALTHY_PATH
  FM_GITEA_HTTP_DEAD=
  FM_GITEA_STATUS=
  FM_GITEA_BODY=
  : > "$FM_TEST_CURL_LOG"
  : > "$FM_TEST_TEA_LOG"
  : > "$FM_TEST_GH_AXI_LOG"
}

run_case() {
  reset_transport_state
  "$1"
}

# Worktree fixtures with distinct origins (real repos so git remote get-url works).
GITEA_WT="$TMP_ROOT/gitea-wt"
git init -q "$GITEA_WT"
git -C "$GITEA_WT" remote add origin "https://apinant:tok@private-git.ocin.cloud/OpenCloud/core.git"
GH_WT="$TMP_ROOT/gh-wt"
git init -q "$GH_WT"
git -C "$GH_WT" remote add origin "https://github.com/o/r.git"
BARE_WT="$TMP_ROOT/no-origin-wt"
git init -q "$BARE_WT"

GITEA_PR="https://private-git.ocin.cloud/OpenCloud/core/pulls"
GH_PR="https://github.com/OpenCloud/console-backend/pull"
# The REST endpoint both transports address, for exact-substring log assertions
# (assert_grep is fixed-string, so patterns here must be literal).
GITEA_API_PULLS="https://private-git.ocin.cloud/api/v1/repos/OpenCloud/core/pulls"

test_host_detection() {
  [ "$(fm_pr_host "$GH_PR/42")" = github ] || fail "host: github.com not detected as github"
  [ "$(fm_pr_host "$GITEA_PR/70")" = gitea ] || fail "host: gitea host not detected as gitea"
  pass "fm_pr_host maps github.com -> github and other hosts -> gitea"
}

test_parse_accepts_both_hosts() {
  fm_pr_parse "$GH_PR/42" || fail "parse: rejected a valid GitHub URL"
  [ "$PR_OWNER/$PR_REPO#$PR_NUMBER" = "OpenCloud/console-backend#42" ] \
    || fail "parse: github fields wrong ($PR_OWNER/$PR_REPO#$PR_NUMBER)"
  fm_pr_parse "$GITEA_PR/70" || fail "parse: rejected a valid Gitea /pulls/ URL"
  [ "$PR_OWNER/$PR_REPO#$PR_NUMBER" = "OpenCloud/core#70" ] \
    || fail "parse: gitea fields wrong ($PR_OWNER/$PR_REPO#$PR_NUMBER)"
  pass "fm_pr_parse accepts GitHub /pull/ and Gitea /pulls/ URLs with correct fields"
}

test_parse_rejects_unsafe_and_malformed() {
  local u
  # shellcheck disable=SC2016  # The literal $(...) is the unsafe input under test; it must NOT expand.
  for u in \
    'https://github.com/ow$(id)ner/repo/pull/1' \
    'https://github.com/owner-/repo/pull/1' \
    'https://github.com/-owner/repo/pull/1' \
    'https://github.com/owner/re po/pull/1' \
    'https://github.com/owner/repo/pull/abc' \
    'https://gitlab.com/example/repo/-/merge_requests/1'; do
    if fm_pr_parse "$u"; then fail "parse: accepted unsafe/malformed URL: $u"; fi
  done
  pass "fm_pr_parse rejects unsafe segments and malformed URLs for both hosts"
}

test_gitea_state_head() {
  [ "$(fm_pr_view_state "$GITEA_PR/70" "$GITEA_WT")" = MERGED ] || fail "gitea: merged PR not reported MERGED"
  [ "$(fm_pr_view_state "$GITEA_PR/71" "$GITEA_WT")" = OPEN ] || fail "gitea: open PR not reported OPEN"
  [ "$(fm_pr_view_head "$GITEA_PR/70" "$GITEA_WT")" = deadbeefcafefeed0000000000000000deadbeef ] \
    || fail "gitea: head sha wrong"
  pass "fm_pr_view_state/head resolve Gitea PR state and head via the REST API"
}

test_gitea_merge_posts_squash() {
  : > "$FM_TEST_CURL_LOG"
  fm_pr_merge "$GITEA_PR/70" squash "$GITEA_WT" || fail "gitea: merge returned non-zero"
  assert_grep '/pulls/70/merge' "$FM_TEST_CURL_LOG" "gitea: merge did not POST to /pulls/<n>/merge"
  assert_grep '"Do":"squash"' "$FM_TEST_CURL_LOG" "gitea: merge did not send Do:squash"
  pass "fm_pr_merge POSTs Do:squash to the Gitea /pulls/<n>/merge endpoint"
}

test_github_uses_gh_not_curl() {
  : > "$FM_TEST_CURL_LOG"
  [ "$(fm_pr_view_state "$GH_PR/5" "$GH_WT")" = MERGED ] || fail "github: view_state did not use gh"
  assert_no_grep 'github.com' "$FM_TEST_CURL_LOG" "github: state lookup leaked to curl"
  pass "fm_pr_view_state dispatches GitHub via gh, never curl"
}

test_url_from_worktree() {
  [ "$(fm_pr_url_from_worktree "$GITEA_WT" 88)" = "https://private-git.ocin.cloud/OpenCloud/core/pulls/88" ] \
    || fail "url_from_worktree: gitea https origin -> wrong URL"
  [ "$(fm_pr_url_from_worktree "$GH_WT" 88)" = "https://github.com/o/r/pull/88" ] \
    || fail "url_from_worktree: github https origin -> wrong URL"
  fm_pr_url_from_worktree "$BARE_WT" 88 >/dev/null 2>&1 \
    && fail "url_from_worktree: no-origin worktree must fail (teardown cannot false-land)"
  pass "fm_pr_url_from_worktree builds /pulls/ for Gitea, /pull/ for GitHub, fails without origin"
}

test_url_from_worktree_ssh() {
  local wt="$TMP_ROOT/ssh-wt"
  git init -q "$wt"
  git -C "$wt" remote add origin "git@private-git.ocin.cloud:OpenCloud/core.git"
  [ "$(fm_pr_url_from_worktree "$wt" 12)" = "https://private-git.ocin.cloud/OpenCloud/core/pulls/12" ] \
    || fail "url_from_worktree: gitea SSH origin -> wrong URL"
  pass "fm_pr_url_from_worktree parses git@host:owner/repo SSH remotes to https /pulls/"
}

test_gitea_number_from_branch() {
  [ "$(fm_pr_number_from_branch "$GITEA_WT" feat/merged)" = 70 ] || fail "number_from_branch: feat/merged -> not 70"
  [ "$(fm_pr_number_from_branch "$GITEA_WT" feat/open)" = 71 ] || fail "number_from_branch: feat/open -> not 71"
  fm_pr_number_from_branch "$GITEA_WT" no-such-branch >/dev/null 2>&1 \
    && fail "number_from_branch: unknown branch must fail"
  pass "fm_pr_number_from_branch maps a Gitea branch head to its PR number"
}

test_teardown_chain_merged() {
  local n url state
  n=$(fm_pr_number_from_branch "$GITEA_WT" feat/merged) || fail "chain(merged): number lookup failed"
  url=$(fm_pr_url_from_worktree "$GITEA_WT" "$n") || fail "chain(merged): url build failed"
  state=$(fm_pr_view_state "$url" "$GITEA_WT") || fail "chain(merged): state lookup failed"
  [ "$state" = MERGED ] || fail "chain(merged): resolved state is $state, not MERGED"
  pass "teardown chain (no PR_URL): merged branch resolves number->url->MERGED (cleanup allowed)"
}

test_teardown_chain_open() {
  local n url state
  n=$(fm_pr_number_from_branch "$GITEA_WT" feat/open) || fail "chain(open): number lookup failed"
  url=$(fm_pr_url_from_worktree "$GITEA_WT" "$n") || fail "chain(open): url build failed"
  state=$(fm_pr_view_state "$url" "$GITEA_WT") || fail "chain(open): state lookup failed"
  [ "$state" = OPEN ] || fail "chain(open): resolved state is $state, not OPEN"
  pass "teardown chain (no PR_URL): open branch resolves number->url->OPEN (cleanup refused)"
}

test_teardown_chain_failsafe_no_origin() {
  fm_pr_url_from_worktree "$BARE_WT" 1 >/dev/null 2>&1 \
    && fail "chain(fail-safe): a worktree with no origin must not resolve a PR URL"
  pass "teardown chain fail-safe: no origin -> no PR URL -> teardown cannot false-land unmerged work"
}

# --- (i) tea CLI fallback when the HTTP client is unusable -------------------

test_http_path_never_invokes_tea() {
  [ "$(fm_pr_view_state "$GITEA_PR/70" "$GITEA_WT")" = MERGED ] || fail "http-only: state lookup failed"
  fm_pr_merge "$GITEA_PR/70" squash "$GITEA_WT" || fail "http-only: merge failed"
  assert_grep '/pulls/70' "$FM_TEST_CURL_LOG" "http-only: the healthy HTTP client was not used"
  [ ! -s "$FM_TEST_TEA_LOG" ] \
    || fail "http-only: a healthy HTTP client must never reach for tea"$'\n'"$(cat "$FM_TEST_TEA_LOG")"
  pass "a healthy HTTP client serves Gitea reads and merges and never invokes tea"
}

test_falls_back_to_tea_when_http_client_absent() {
  local state head
  PATH=$NO_HTTP_PATH
  state=$(fm_pr_view_state "$GITEA_PR/70" "$GITEA_WT")
  head=$(fm_pr_view_head "$GITEA_PR/70" "$GITEA_WT")
  PATH=$HEALTHY_PATH
  [ "$state" = MERGED ] || fail "no-http: state resolved to '$state', not MERGED, with no HTTP client"
  [ "$head" = deadbeefcafefeed0000000000000000deadbeef ] \
    || fail "no-http: head resolved to '$head' with no HTTP client"
  assert_grep "tea-api GET $GITEA_API_PULLS/70" "$FM_TEST_TEA_LOG" "no-http: the lookup did not go through tea"
  pass "with no HTTP client at all, Gitea state and head still resolve through tea"
}

test_falls_back_to_tea_when_host_unreachable() {
  local state
  PATH=$UNREACHABLE_PATH
  state=$(fm_pr_view_state "$GITEA_PR/71" "$GITEA_WT")
  PATH=$HEALTHY_PATH
  [ "$state" = OPEN ] || fail "unreachable: state resolved to '$state', not OPEN"
  assert_grep 'curl' "$FM_TEST_CURL_LOG" "unreachable: the HTTP client was not tried first"
  assert_grep "tea-api GET $GITEA_API_PULLS/71" "$FM_TEST_TEA_LOG" "unreachable: did not fall back to tea"
  pass "an HTTP client that cannot reach the host falls back to tea and still resolves state"
}

test_definitive_http_answer_is_not_second_guessed() {
  # /pulls/999 answers 404: a real server verdict, not a transport failure.
  # Re-asking a second transport could only muddy an authoritative answer.
  fm_pr_view_state "$GITEA_PR/999" "$GITEA_WT" >/dev/null 2>&1 \
    && fail "authoritative: a 404 must not resolve to a state"
  [ ! -s "$FM_TEST_TEA_LOG" ] \
    || fail "authoritative: a definitive HTTP answer must not trigger the tea fallback"$'\n'"$(cat "$FM_TEST_TEA_LOG")"
  pass "a definitive HTTP status is authoritative and never triggers a second-opinion tea call"
}

test_refuses_when_no_transport_can_answer() {
  local state rc
  PATH=$DEAD_BOTH_PATH
  state=$(fm_pr_view_state "$GITEA_PR/70" "$GITEA_WT" 2>/dev/null)
  rc=$?
  PATH=$HEALTHY_PATH
  [ "$rc" -ne 0 ] || fail "no-transport: state lookup must fail when neither transport can answer"
  [ -z "$state" ] || fail "no-transport: must emit no state, got '$state'"
  case "$state" in MERGED) fail "no-transport: reported MERGED with no reachable server" ;; esac
  pass "with neither transport able to answer, state refuses rather than guessing a merge state"
}

test_merge_via_tea_sends_squash() {
  local rc
  PATH=$NO_HTTP_PATH
  fm_pr_merge "$GITEA_PR/71" squash "$GITEA_WT"
  rc=$?
  PATH=$HEALTHY_PATH
  [ "$rc" -eq 0 ] || fail "tea-merge: merge returned $rc with no HTTP client"
  assert_grep "tea-api POST $GITEA_API_PULLS/71/merge" "$FM_TEST_TEA_LOG" "tea-merge: merge did not POST through tea"
  assert_grep '"Do":"squash"' "$FM_TEST_TEA_LOG" "tea-merge: Do:squash was not sent through tea"
  pass "with no HTTP client, fm_pr_merge still POSTs Do:squash through tea"
}

test_merge_refuses_when_no_transport_can_answer() {
  local rc err
  err="$TMP_ROOT/merge-no-transport.err"
  PATH=$DEAD_BOTH_PATH
  fm_pr_merge "$GITEA_PR/71" squash "$GITEA_WT" 2> "$err"
  rc=$?
  PATH=$HEALTHY_PATH
  [ "$rc" -ne 0 ] || fail "merge-no-transport: a merge that never reached the server must not report success"
  assert_grep 'NOT merged' "$err" "merge-no-transport: did not say the merge did not happen"
  assert_grep 'merge state is unknown' "$err" "merge-no-transport: did not report the state as unknown"
  pass "a merge that reaches no server refuses loudly instead of implying it merged"
}

test_outdated_branch_reports_accurate_diagnostic() {
  # Gitea answers a branch the repo blocks as out of date with 405; `tea pr
  # merge` renders that as "failed to merge PR, is it still open?", which sends
  # an operator hunting a closed PR instead of updating the branch.
  local rc err
  err="$TMP_ROOT/outdated.err"
  PATH=$NO_HTTP_PATH
  fm_pr_merge "$GITEA_PR/72" squash "$GITEA_WT" 2> "$err"
  rc=$?
  PATH=$HEALTHY_PATH
  [ "$rc" -ne 0 ] || fail "outdated: a refused merge must not report success"
  assert_grep 'not mergeable' "$err" "outdated: diagnostic did not say the PR is not mergeable"
  assert_grep 'behind the base branch' "$err" "outdated: Gitea's own reason was not surfaced"
  assert_grep 'update the PR branch' "$err" "outdated: diagnostic gave no actionable next step"
  assert_no_grep 'is it still open' "$err" "outdated: the misleading tea wording leaked through"
  pass "an out-of-date branch reports Gitea's real reason and the update-then-merge fix, not 'is it still open?'"
}

run_case test_host_detection
run_case test_parse_accepts_both_hosts
run_case test_parse_rejects_unsafe_and_malformed
run_case test_gitea_state_head
run_case test_gitea_merge_posts_squash
run_case test_github_uses_gh_not_curl
run_case test_url_from_worktree
run_case test_url_from_worktree_ssh
run_case test_gitea_number_from_branch
run_case test_teardown_chain_merged
run_case test_teardown_chain_open
run_case test_teardown_chain_failsafe_no_origin
run_case test_http_path_never_invokes_tea
run_case test_falls_back_to_tea_when_http_client_absent
run_case test_falls_back_to_tea_when_host_unreachable
run_case test_definitive_http_answer_is_not_second_guessed
run_case test_refuses_when_no_transport_can_answer
run_case test_merge_via_tea_sends_squash
run_case test_merge_refuses_when_no_transport_can_answer
run_case test_outdated_branch_reports_accurate_diagnostic
