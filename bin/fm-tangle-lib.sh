# shellcheck shell=bash
# Shared worktree-tangle guard for the firstmate-on-itself case.
# Usage: . bin/fm-tangle-lib.sh
#
# Firstmate is a treehouse-pooled git repo of itself: crewmate worktrees and
# secondmate homes are all linked `git worktree`s of the same repo, while the
# PRIMARY checkout (the repo root firstmate operates from) is a normal checkout
# on a real branch - normally the default branch, main. The "worktree tangle"
# failure mode is a crewmate spawned to work on firstmate ITSELF branching and
# committing in the primary checkout instead of its own disposable worktree,
# stranding the primary on a feature branch (e.g. fm/readme-restructure-d3).
#
# fm_primary_tangle_branch detects exactly that and nothing else: a NAMED,
# non-default branch checked out in the given root. It is deliberately silent for
# every legitimate state - the primary on its default branch, and detached HEAD,
# which is how every linked worktree and secondmate home legitimately sits on the
# default branch. Detached HEAD on the default is fine; a feature branch in a
# primary checkout is the alarm.

# Resolve the default branch name of the git repo at <dir>: prefer origin/HEAD,
# then fall back to a local main/master. Echoes the name, or returns 1.
fm_default_branch() {
  local dir=$1 ref branch
  ref=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    printf '%s\n' "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$dir" show-ref --verify --quiet "refs/heads/$branch"; then
      printf '%s\n' "$branch"
      return 0
    fi
  done
  return 1
}

# The branch the primary checkout at <dir> is EXPECTED to sit on. A fork whose
# permanent working line is not the repo default (e.g. an omp-only fork that
# lives on feat/omp-only) declares it via the FM_PRIMARY_BRANCH env or a
# `config/primary-branch` file under <dir>; otherwise it is the repo default
# branch. Echoes the name, or returns 1 when even the default can't be resolved.
fm_expected_primary_branch() {
  local dir=$1
  local configured="" cfg="${FM_CONFIG_OVERRIDE:-$dir/config}"
  if [ -n "${FM_PRIMARY_BRANCH:-}" ]; then
    printf '%s\n' "$FM_PRIMARY_BRANCH"
    return 0
  fi
  if [ -f "$cfg/primary-branch" ]; then
    IFS= read -r configured < "$cfg/primary-branch" || true
    configured=$(printf '%s' "$configured" | tr -d ' \t\r')
  fi
  if [ -n "$configured" ]; then
    printf '%s\n' "$configured"
    return 0
  fi
  fm_default_branch "$dir"
}

# If the git checkout at <root> is tangled - on a NAMED branch that is not its
# expected primary branch (see fm_expected_primary_branch) - echo the offending
# branch name and return 0. For every healthy state (not a git work tree,
# detached HEAD, or already on the expected primary branch) echo nothing and
# return 1. Detached HEAD is how linked worktrees and secondmate homes
# legitimately sit, so they never trip this; only a feature branch checked out
# in a primary checkout does.
fm_primary_tangle_branch() {
  local root=$1 cur expected
  git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  cur=$(git -C "$root" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  [ -n "$cur" ] || return 1
  expected=$(fm_expected_primary_branch "$root") || return 1
  [ "$cur" = "$expected" ] && return 1
  printf '%s\n' "$cur"
  return 0
}

# The branch a task's work must LAND on (or be compared against) for the
# checkout at <dir>. Echoes the name, or returns 1 when nothing resolves.
# Usage: fm_landing_branch <dir> [not-branch]
#
# Resolving this from origin/HEAD alone is wrong for any checkout whose working
# line is a long-lived fork branch: origin/HEAD points at main and always will,
# because the fork branch is ours. Work genuinely landed on the fork branch then
# reads as unlanded, so bin/fm-teardown.sh refuses it as the ORDINARY case. That
# costs more than the worktree slot it wastes: a guard that is wrong by default
# teaches an operator that its refusals are spurious, and trains the reflex to
# reach for --force the next time it refuses for a real reason.
#
# Order:
#   1. FM_MERGE_TARGET_BRANCH - the explicit manual override, still validated as
#      an existing local branch so a typo refuses instead of resolving to nothing.
#   2. The checkout's OWN current branch. This is the whole fix, and it is a
#      strict no-op for an ordinary checkout, whose working branch IS the repo
#      default. It deliberately reads HEAD rather than a declared primary branch
#      (fm_expected_primary_branch): a declaration exists only where someone
#      wrote config/primary-branch, so relying on it would fix the one home that
#      has one and leave every other fork-branch checkout still false-refusing.
#   3. The repo default (origin/HEAD, then a local main/master) - the unchanged
#      pre-existing behaviour.
#
# <not-branch> is the task branch under test, which may never be chosen. Reading
# HEAD is only unsafe in exactly one shape: the primary checkout sitting ON that
# branch, which is the worktree tangle - a crewmate that committed in the primary
# instead of its own worktree. Comparing a branch against ITSELF always says
# "identical", so teardown would call unlanded work landed, merge-local would
# fast-forward a branch onto itself and report a landing that never happened, and
# review-diff would render an empty diff. Excluding it falls through to step 3,
# which is stricter. Every other HEAD is safe to trust: work that is not in it
# still reads as unlanded. This resolver may only ever correct a FALSE REFUSAL;
# it must never manufacture a false approval.
fm_landing_branch() {
  local dir=$1 not_branch=${2:-} branch
  if [ -n "${FM_MERGE_TARGET_BRANCH:-}" ]; then
    git -C "$dir" show-ref --verify --quiet "refs/heads/$FM_MERGE_TARGET_BRANCH" || return 1
    printf '%s\n' "$FM_MERGE_TARGET_BRANCH"
    return 0
  fi
  branch=$(git -C "$dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  if [ -n "$branch" ] && [ "$branch" != "$not_branch" ]; then
    printf '%s\n' "$branch"
    return 0
  fi
  fm_default_branch "$dir"
}
