#!/usr/bin/env bash
# Behavior tests for bin/fm-merge-local.sh's landing-branch resolution.
#
# fm-merge-local is firstmate's local merge gate-action: the captain's merge
# authority applied as a clean fast-forward of the project's landing branch to
# the crewmate's fm/<id> branch. It resolved that landing branch from origin/HEAD,
# which is wrong for any home whose working line is a long-lived fork branch -
# origin/HEAD points at main and always will, because the fork branch is ours - so
# the merge had to be driven by hand with FM_MERGE_TARGET_BRANCH.
#
# Matrix:
#   (a) project on a fork working branch, branch ahead   -> MERGE  (fork-branch fix)
#   (b) ordinary project on main                         -> MERGE  (no regression)
#   (c) diverged branch                                  -> REFUSE (safety)
#   (d) project checked out ON fm/<id> itself            -> REFUSE (no false success)
#   (e) FM_MERGE_TARGET_BRANCH override                  -> MERGE  (escape hatch intact)
#
# (d) is the reason the resolver takes an exclusion argument. Resolving the
# landing branch from HEAD would name fm/<id> itself, and a fast-forward of a
# branch onto ITSELF always succeeds while landing nothing - the script would
# report a merge that never happened.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"
TMP_ROOT=$(fm_test_tmproot fm-merge-local)

# Build a sandbox: a bare origin with main, a project clone with origin/HEAD, and
# a crew branch fm/task-m1 one commit ahead of main. The crew branch is created
# WITHOUT a worktree so a case may check it out in the project itself. Echoes the
# case dir.
make_case() {
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/state" "$case_dir/config"

  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"

  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  # The crew's landed commit, on fm/task-m1, one ahead of main.
  git -C "$case_dir/project" branch fm/task-m1 main
  printf 'crew work\n' > "$case_dir/project/crew.txt"
  git -C "$case_dir/project" add -- crew.txt
  git -C "$case_dir/project" stash -q
  git -C "$case_dir/project" checkout -q fm/task-m1
  git -C "$case_dir/project" stash pop -q
  git -C "$case_dir/project" add -- crew.txt
  git -C "$case_dir/project" commit -q -m "crew work"
  git -C "$case_dir/project" checkout -q main

  fm_write_meta "$case_dir/state/task-m1.meta" \
    "window=fm-task-m1" \
    "worktree=$case_dir/project" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only"

  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

# Move the project onto a long-lived fork working branch. origin/HEAD keeps
# pointing at main and always will, because the fork branch is ours.
project_on_fork_branch() {
  local case_dir=$1 branch=$2
  git -C "$case_dir/project" checkout -q -b "$branch" main
}

run_merge_local() {
  local case_dir=$1
  shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$MERGE_LOCAL" task-m1 "$@"
}

# The fix: the landing branch is the branch the project checkout actually lives
# on, so no FM_MERGE_TARGET_BRANCH is needed to land work in a fork-branch home.
test_fork_working_branch_merges_without_override() {
  local case_dir rc tip crew
  case_dir=$(make_case fork-branch-merge)
  project_on_fork_branch "$case_dir" feat/fork-line

  set +e
  run_merge_local "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "fork-branch-merge: merge should succeed onto the project's own working branch"
  assert_contains "$(cat "$case_dir/stdout")" "into local feat/fork-line" \
    "fork-branch-merge: did not report the fork working branch as the landing branch"
  tip=$(git -C "$case_dir/project" rev-parse feat/fork-line)
  crew=$(git -C "$case_dir/project" rev-parse fm/task-m1)
  [ "$tip" = "$crew" ] || fail "fork-branch-merge: feat/fork-line did not advance to the crew branch"
  pass "fm-merge-local lands work on the project's fork working branch without an override"
}

# An ordinary checkout's working branch IS the default, so the fix is a no-op.
test_ordinary_main_still_merges() {
  local case_dir rc tip crew
  case_dir=$(make_case ordinary-main)

  set +e
  run_merge_local "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "ordinary-main: merge should still succeed on a normal checkout"
  assert_contains "$(cat "$case_dir/stdout")" "into local main" \
    "ordinary-main: did not land on main"
  tip=$(git -C "$case_dir/project" rev-parse main)
  crew=$(git -C "$case_dir/project" rev-parse fm/task-m1)
  [ "$tip" = "$crew" ] || fail "ordinary-main: main did not advance to the crew branch"
  pass "fm-merge-local still lands on main for an ordinary checkout (no regression)"
}

# Safety preserved: a branch that is not a fast-forward of the resolved landing
# branch is refused, in the fork-branch home too.
test_diverged_branch_refuses() {
  local case_dir rc
  case_dir=$(make_case diverged)
  project_on_fork_branch "$case_dir" feat/fork-line
  # Advance the landing branch independently so fm/task-m1 is no longer a
  # fast-forward of it.
  printf 'other\n' > "$case_dir/project/other.txt"
  git -C "$case_dir/project" add -- other.txt
  git -C "$case_dir/project" commit -q -m "diverging commit"

  set +e
  run_merge_local "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "diverged: merge must refuse a diverged branch"
  assert_contains "$(cat "$case_dir/stderr")" "REFUSED" \
    "diverged: no REFUSED line in stderr"
  assert_contains "$(cat "$case_dir/stderr")" "feat/fork-line" \
    "diverged: refusal named the wrong landing branch"
  pass "fm-merge-local refuses a diverged branch against the fork working branch (safety preserved)"
}

# The false success the exclusion exists to prevent. With the project sitting on
# the crew branch itself, resolving the landing branch from HEAD would make the
# script fast-forward fm/task-m1 onto fm/task-m1 - trivially successful, and a
# reported landing that never happened.
test_project_on_crew_branch_refuses() {
  local case_dir rc out
  case_dir=$(make_case on-crew-branch)
  git -C "$case_dir/project" checkout -q fm/task-m1

  set +e
  run_merge_local "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "on-crew-branch: merging the crew branch onto itself must refuse"
  out=$(cat "$case_dir/stdout" "$case_dir/stderr")
  printf '%s\n' "$out" | grep -q "merged fm/task-m1 into local fm/task-m1" \
    && fail "on-crew-branch: reported a landing that never happened: $out"
  assert_contains "$(cat "$case_dir/stderr")" "expected default branch 'main'" \
    "on-crew-branch: did not fall back to the repo default when the crew branch was excluded"
  pass "fm-merge-local never treats the branch under test as its own landing target"
}

# The manual escape hatch still wins, and is still validated.
test_explicit_override_still_wins() {
  local case_dir rc
  case_dir=$(make_case explicit-override)
  project_on_fork_branch "$case_dir" feat/fork-line
  git -C "$case_dir/project" checkout -q main

  set +e
  FM_MERGE_TARGET_BRANCH=main run_merge_local "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "explicit-override: FM_MERGE_TARGET_BRANCH should still drive the merge"
  assert_contains "$(cat "$case_dir/stdout")" "into local main" \
    "explicit-override: did not land on the overridden branch"

  set +e
  FM_MERGE_TARGET_BRANCH=no/such/branch run_merge_local "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2"
  rc=$?
  set -e
  expect_code 1 "$rc" "explicit-override: a missing override branch must refuse, not silently resolve something else"
  pass "fm-merge-local honours FM_MERGE_TARGET_BRANCH and refuses one that names no branch"
}

test_fork_working_branch_merges_without_override
test_ordinary_main_still_merges
test_diverged_branch_refuses
test_project_on_crew_branch_refuses
test_explicit_override_still_wins
