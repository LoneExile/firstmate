#!/usr/bin/env bash
# fm-pr-host-lib.sh - host-agnostic PR operations for firstmate.
#
# firstmate's PR lifecycle (fm-pr-check.sh, fm-pr-merge.sh, fm-teardown.sh's
# landed-check) historically assumed GitHub via gh / gh-axi. This library adds
# Gitea support (e.g. a self-hosted Gitea such as private-git.ocin.cloud) so a
# project whose canonical remote is a Gitea server can be checked, merged, and
# torn down through the same firstmate machinery.
#
# Host is detected from the PR URL:
#   https://github.com/<o>/<r>/pull/<n>    -> github  (gh / gh-axi path, unchanged)
#   https://<gitea-host>/<o>/<r>/pulls/<n> -> gitea   (Gitea REST API path)
#   (Gitea web PR URLs use /pulls/ (plural); GitHub uses /pull/.)
#
# Gitea auth token resolution (first hit wins):
#   1. $FM_GITEA_TOKEN
#   2. $FM_HOME/config/gitea-token or $FM_ROOT/config/gitea-token (local, gitignored)
#   3. a userinfo token embedded in a matching-host https remote of the given worktree
#      (e.g. an https://<user>:<token>@<host>/... remote the crewmate already pushes to)
#
# Gitea calls need `curl` and `jq`. If either is missing, or no token resolves,
# the gitea path returns non-zero so callers fall back exactly as they do on a
# gh lookup error (fail-safe: never claim work is landed on an inconclusive read).
#
# Source this file; call the fm_pr_* functions. This library sets the shell
# variables PR_HOST / PR_BASE / PR_OWNER / PR_REPO / PR_NUMBER as a side effect
# of fm_pr_parse; callers that only use the fm_pr_* accessors need not read them.

# Detect the PR host from a PR URL. Echoes github|gitea|unknown.
fm_pr_host() {  # <pr-url>
  local url=${1:-} host
  host=${url#https://}
  host=${host%%/*}
  case "$host" in
    "") echo unknown ;;
    github.com) echo github ;;
    *)
      case "$url" in
        *"/pull/"*|*"/pulls/"*) echo gitea ;;
        *) echo unknown ;;
      esac
      ;;
  esac
}

# Parse a PR URL into PR_HOST/PR_BASE/PR_OWNER/PR_REPO/PR_NUMBER. Returns non-zero
# on a URL that is not a recognizable github/gitea PR URL.
fm_pr_parse() {  # <pr-url>
  local url=${1:-} rest host
  PR_HOST=$(fm_pr_host "$url")
  [ "$PR_HOST" = unknown ] && return 1
  rest=${url#https://}
  host=${rest%%/*}
  rest=${rest#*/}
  PR_BASE="https://$host"
  PR_OWNER=${rest%%/*}
  rest=${rest#*/}
  PR_REPO=${rest%%/*}
  rest=${rest#*/}
  rest=${rest#pulls/}
  rest=${rest#pull/}
  PR_NUMBER=${rest%%/*}
  case "$PR_NUMBER" in ''|*[!0-9]*) return 1 ;; esac
  # Strict owner/repo validation (preserves the old GitHub-only parse's safety;
  # rejects unsafe segments like command-substitution or path traversal for both hosts).
  case "$PR_OWNER" in ''|-*|*-) return 1 ;; *[!A-Za-z0-9-]*) return 1 ;; esac
  case "$PR_REPO" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

# Resolve a Gitea API token. Echoes the token or returns non-zero.
fm_gitea_token() {  # [worktree]
  local wt=${1:-} f u userinfo
  if [ -n "${FM_GITEA_TOKEN:-}" ]; then
    printf '%s' "$FM_GITEA_TOKEN"
    return 0
  fi
  for f in "${FM_HOME:-}/config/gitea-token" "${FM_ROOT:-}/config/gitea-token"; do
    case "$f" in /config/gitea-token) continue ;; esac
    if [ -f "$f" ]; then
      tr -d ' \t\r\n' < "$f"
      return 0
    fi
  done
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    u=$(cd "$wt" && git remote -v 2>/dev/null | awk '$3=="(fetch)"{print $2}' | grep -m1 '^https://[^/]*@' || true)
    if [ -n "$u" ]; then
      userinfo=${u#https://}
      userinfo=${userinfo%%@*}
      case "$userinfo" in
        *:*) printf '%s' "${userinfo#*:}"; return 0 ;;
      esac
    fi
  fi
  return 1
}

# --- Gitea transport -------------------------------------------------------
#
# Every Gitea REST call in this library goes through _fm_gitea_curl, so the
# "HTTP client unusable" fallback lives in exactly one place and every caller
# (fm-pr-check.sh's head lookup, fm-pr-merge.sh's merge, fm-teardown.sh's
# landed-check) inherits it without a second per-caller code path.
#
# Transport order, per call:
#   1. curl, when it is installed and can reach the host
#   2. `tea api`, the Gitea CLI's authenticated REST passthrough, which speaks
#      the same endpoints and returns the same JSON
#
# The fallback trigger is deliberately narrow: an unusable HTTP client. Token
# resolution is unchanged and still gates every accessor before this layer, so a
# missing or wrong firstmate token keeps failing exactly as it does today rather
# than silently re-authorizing the call under tea's separately configured login.
#
# A transport that obtains an HTTP status has an authoritative answer from the
# server: that answer is used as-is and the fallback is NOT consulted, so a
# definitive 404/405 can never be masked by a second opinion. The fallback runs
# only when a transport produced no HTTP status at all (client absent, DNS
# failure, refused connection). When no transport can produce a status the call
# fails, because an inconclusive read must never be reported as a merge state.

# HTTP status and response body of the most recent _fm_gitea_curl call.
# FM_GITEA_STATUS is empty when no server answered at all.
FM_GITEA_STATUS=
FM_GITEA_BODY=
# Latched once per process when curl is proven unable to produce a status, so a
# run against a dead client pays its connect timeout once rather than per call.
FM_GITEA_HTTP_DEAD=

# Echo the tea login name configured for <base-url>'s host, or non-zero when tea
# is unavailable or holds no login for that host.
_fm_gitea_tea_login() {  # <base-url>
  local base=$1 host name
  command -v tea >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1
  host=${base#http://}
  host=${host#https://}
  host=${host%%/*}
  [ -n "$host" ] || return 1
  name=$(tea logins list --output json 2>/dev/null \
    | jq -r --arg h "$host" \
        '[ .[] | select(((.url // "") | sub("^https?://"; "") | sub("/.*$"; "")) == $h) ]
         | .[0].name // empty' 2>/dev/null) || return 1
  [ -n "$name" ] || return 1
  printf '%s' "$name"
}

# curl transport. Sets FM_GITEA_STATUS/FM_GITEA_BODY and returns 0 only when the
# server answered with an HTTP status; returns non-zero for "no status at all".
_fm_gitea_transport_http() {  # <token> <method> <url> [json-body]
  local tok=$1 method=$2 url=$3 body=${4:-} tmp code rc
  command -v curl >/dev/null 2>&1 || return 1
  tmp=$(mktemp) || return 1
  if [ -n "$body" ]; then
    code=$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" \
      -H "Authorization: token $tok" \
      -H "Content-Type: application/json" \
      -d "$body" "$url" 2>/dev/null)
  else
    code=$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" \
      -H "Authorization: token $tok" "$url" 2>/dev/null)
  fi
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = 000 ]; then
    rm -f -- "$tmp"
    return 1
  fi
  FM_GITEA_STATUS=$code
  FM_GITEA_BODY=$(cat "$tmp")
  rm -f -- "$tmp"
  return 0
}

# tea CLI transport. `tea api` exits 0 even for a 4xx, so the HTTP status is
# read from the status line it writes to stderr under -i; no status line means
# the request never reached the server.
_fm_gitea_transport_tea() {  # <method> <url> [json-body]
  local method=$1 url=$2 body=${3:-} base login errf out code
  base=${url#http://}
  base=${base#https://}
  base="https://${base%%/*}"
  login=$(_fm_gitea_tea_login "$base") || return 1
  errf=$(mktemp) || return 1
  local args=(api -i --login "$login" -X "$method")
  [ -z "$body" ] || args+=(-d "$body")
  args+=("$url")
  out=$(tea "${args[@]}" 2>"$errf")
  code=$(sed -n '1s|^HTTP/[0-9.]* *\([0-9][0-9][0-9]\).*|\1|p' "$errf")
  rm -f -- "$errf"
  [ -n "$code" ] || return 1
  FM_GITEA_STATUS=$code
  FM_GITEA_BODY=$out
  return 0
}

# Low-level Gitea REST call. Echoes the response body; non-zero on HTTP error.
_fm_gitea_curl() {  # <token> <method> <url> [json-body]
  local tok=$1 method=$2 url=$3 body=${4:-}
  FM_GITEA_STATUS=
  FM_GITEA_BODY=
  if [ -z "$FM_GITEA_HTTP_DEAD" ] \
    && _fm_gitea_transport_http "$tok" "$method" "$url" "$body"; then
    :
  else
    FM_GITEA_HTTP_DEAD=1
    _fm_gitea_transport_tea "$method" "$url" "$body" || return 1
  fi
  case "$FM_GITEA_STATUS" in
    2??) printf '%s' "$FM_GITEA_BODY"; return 0 ;;
  esac
  return 1
}

# Explain a failed Gitea merge from the recorded status/body. Gitea answers a
# non-mergeable PR - including a branch the repository blocks as out of date -
# with 405; `tea pr merge` renders that as the misleading "failed to merge PR,
# is it still open?", so the status and Gitea's own message are reported instead.
_fm_gitea_merge_explain() {  # <pr-number>
  local n=$1 msg=
  if [ -n "$FM_GITEA_BODY" ] && command -v jq >/dev/null 2>&1; then
    msg=$(printf '%s' "$FM_GITEA_BODY" | jq -r '.message // empty' 2>/dev/null)
  fi
  case "$FM_GITEA_STATUS" in
    "")
      echo "error: PR #$n was NOT merged: no transport could reach the Gitea host (curl and the tea CLI both failed), so its merge state is unknown" >&2
      ;;
    405)
      echo "error: PR #$n is not mergeable (Gitea 405${msg:+: $msg}) - the head branch is behind or otherwise blocked by its base; the update+CI+merge flow will retry it on an updated branch" >&2
      ;;
    409)
      echo "error: PR #$n has merge conflicts (Gitea 409${msg:+: $msg})" >&2
      ;;
    401|403)
      echo "error: PR #$n merge was refused by Gitea ($FM_GITEA_STATUS${msg:+: $msg}); the credential may lack merge scope" >&2
      ;;
    *)
      echo "error: PR #$n merge failed (Gitea $FM_GITEA_STATUS${msg:+: $msg})" >&2
      ;;
  esac
}

# Host of a PR ref: for a URL, the URL's host; for a bare number, the worktree
# origin's host (github.com -> github; an https/ssh non-github remote -> gitea;
# anything else, incl. file:// test remotes, defaults to github, exactly as the
# legacy gh-only path did). Non-zero only if a bare number has no worktree.
_fm_pr_ref_host() {  # <ref> [worktree]
  local ref=$1 wt=${2:-} origin
  case "$ref" in http://*|https://*) fm_pr_host "$ref"; return 0 ;; esac
  [ -n "$wt" ] || return 1
  origin=$(cd "$wt" 2>/dev/null && git remote get-url origin 2>/dev/null)
  case "$origin" in
    *github.com*) printf github ;;
    https://*|git@*) printf gitea ;;
    *) printf github ;;
  esac
}

# Resolve a PR ref to a URL: a URL passes through; a bare number is expanded
# against the worktree origin (Gitea accessors need owner/repo from the URL).
_fm_pr_pr_url() {  # <ref> [worktree]
  local ref=$1 wt=${2:-}
  case "$ref" in
    http://*|https://*) printf '%s' "$ref" ;;
    *) [ -n "$wt" ] || return 1; fm_pr_url_from_worktree "$wt" "$ref" ;;
  esac
}

# Echo the normalized PR state: MERGED|OPEN|CLOSED (matching gh's vocabulary).
# Returns non-zero on any lookup failure.
fm_pr_view_state() {  # <pr-url-or-number> [worktree]
  local ref=${1:?} wt=${2:-} url tok json
  case "$(_fm_pr_ref_host "$ref" "$wt")" in
    github)
      ( [ -z "$wt" ] || cd "$wt" || exit 1; gh pr view "$ref" --json state -q .state 2>/dev/null )
      ;;
    gitea)
      command -v jq >/dev/null 2>&1 || return 1
      url=$(_fm_pr_pr_url "$ref" "$wt") || return 1
      fm_pr_parse "$url" || return 1
      tok=$(fm_gitea_token "$wt") || return 1
      json=$(_fm_gitea_curl "$tok" GET "$PR_BASE/api/v1/repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER") || return 1
      printf '%s' "$json" | jq -r 'if .merged then "MERGED" elif .state=="open" then "OPEN" else "CLOSED" end' 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

# Echo the PR head commit SHA. Returns non-zero on any lookup failure.
fm_pr_view_head() {  # <pr-url-or-number> [worktree]
  local ref=${1:?} wt=${2:-} url tok json
  case "$(_fm_pr_ref_host "$ref" "$wt")" in
    github)
      ( [ -z "$wt" ] || cd "$wt" || exit 1; gh pr view "$ref" --json headRefOid -q .headRefOid 2>/dev/null )
      ;;
    gitea)
      command -v jq >/dev/null 2>&1 || return 1
      url=$(_fm_pr_pr_url "$ref" "$wt") || return 1
      fm_pr_parse "$url" || return 1
      tok=$(fm_gitea_token "$wt") || return 1
      json=$(_fm_gitea_curl "$tok" GET "$PR_BASE/api/v1/repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER") || return 1
      printf '%s' "$json" | jq -r '.head.sha // empty' 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

# Echo the open/all PR number for a branch head in a worktree, or non-zero if none.
fm_pr_number_from_branch() {  # <worktree> <branch> [pr-url-for-host-hint]
  local wt=${1:?} branch=${2:?} hint=${3:-} host tok base owner repo json
  [ -n "$branch" ] && [ "$branch" != HEAD ] || return 1
  host=github
  [ -n "$hint" ] && host=$(fm_pr_host "$hint")
  # Without a hint, infer host from the worktree's origin remote URL.
  if [ -z "$hint" ]; then
    case "$(cd "$wt" && git remote get-url origin 2>/dev/null)" in
      *github.com*) host=github ;;
      https://*|git@*) host=gitea ;;
    esac
  fi
  case "$host" in
    gitea)
      command -v jq >/dev/null 2>&1 || return 1
      local url; url=$(cd "$wt" && git remote get-url origin 2>/dev/null) || return 1
      # https://[user[:tok]@]host/owner/repo(.git)  ->  base/owner/repo
      local hp=${url#https://}; hp=${hp#*@}
      base="https://${hp%%/*}"
      local path=${hp#*/}
      owner=${path%%/*}
      repo=${path#*/}; repo=${repo%%/*}; repo=${repo%.git}
      [ -n "$owner" ] && [ -n "$repo" ] || return 1
      tok=$(fm_gitea_token "$wt") || return 1
      json=$(_fm_gitea_curl "$tok" GET "$base/api/v1/repos/$owner/$repo/pulls?state=all&limit=50") || return 1
      local n
      n=$(printf '%s' "$json" | jq -r --arg b "$branch" 'map(select(.head.ref==$b)) | .[0].number // empty' 2>/dev/null)
      [ -n "$n" ] || return 1
      printf '%s' "$n"
      ;;
    *)
      local out n
      out=$(cd "$wt" && gh-axi pr list --state all --head "$branch" --limit 1 2>/dev/null) || return 1
      n=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\),.*/\1/p' | head -1)
      [ -n "$n" ] || return 1
      printf '%s' "$n"
      ;;
  esac
}

# Merge a PR. method is squash|merge|rebase (default squash). For github, extra
# args pass through to gh-axi; for gitea they are ignored except the method.
# Returns the exit status of the underlying merge call.
fm_pr_merge() {  # <pr-url> <method> [worktree] [-- <extra gh-axi args>]
  local url=${1:?} method=${2:-squash} wt=${3:-}
  shift 3 2>/dev/null || shift $#
  [ "${1:-}" = "--" ] && shift
  case "$(fm_pr_host "$url")" in
    github)
      fm_pr_parse "$url" || return 1
      gh-axi pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" "--$method" "$@"
      ;;
    gitea)
      fm_pr_parse "$url" || return 1
      local tok; tok=$(fm_gitea_token "$wt") || return 1
      local do_val
      case "$method" in
        squash) do_val=squash ;;
        merge) do_val=merge ;;
        rebase) do_val=rebase ;;
        *) do_val=squash ;;
      esac
      if ! _fm_gitea_curl "$tok" POST \
        "$PR_BASE/api/v1/repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER/merge" \
        "{\"Do\":\"$do_val\",\"delete_branch_after_merge\":true}" >/dev/null; then
        _fm_gitea_merge_explain "$PR_NUMBER"
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
}

# Update a Gitea PR's branch so it is not behind its base, then echo the new
# head SHA. style is merge (base into head) or rebase (head onto base, which
# resolves same-line conflicts the merge style cannot); default rebase. Returns
# non-zero when the update cannot be performed (Gitea 409/422 on a real
# conflict, 404 on a missing PR, or no transport).
fm_pr_update_branch() {  # <pr-url> [worktree] [style]
  local url=${1:?} wt=${2:-} style=${3:-rebase} tok
  fm_pr_parse "$url" || return 1
  tok=$(fm_gitea_token "$wt") || return 1
  local style_val
  case "$style" in
    merge|rebase) style_val=$style ;;
    *) style_val=rebase ;;
  esac
  if ! _fm_gitea_curl "$tok" POST \
    "$PR_BASE/api/v1/repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER/update" \
    "{\"style\":\"$style_val\"}" >/dev/null; then
    case "$FM_GITEA_STATUS" in
      "")
        echo "error: could not update PR #$PR_NUMBER: no transport could reach the Gitea host" >&2
        ;;
      404)
        echo "error: could not update PR #$PR_NUMBER: Gitea 404 (PR or repo not found)" >&2
        ;;
      409|422)
        echo "error: could not update PR #$PR_NUMBER: the rebase/merge onto its base conflicts (Gitea $FM_GITEA_STATUS); a human must resolve it" >&2
        ;;
      *)
        echo "error: could not update PR #$PR_NUMBER (Gitea $FM_GITEA_STATUS)" >&2
        ;;
    esac
    return 1
  fi
  # The update rewrote the head; re-read the PR so the caller waits on the NEW head.
  fm_pr_view_head "$url" "$wt"
}

# Wait for a Gitea PR's head commit status to settle. Echoes the resolved state
# (success|failure|error) and returns 0 only for success; returns 1 for a
# failure/error (the caller must never merge red) and 2 on timeout. The combined
# commit status is the same signal Gitea Actions writes, so a repo whose CI is
# Gitea Actions is covered without a second API. FM_PR_CI_SLEEP_SECS tunes the
# poll interval (default 10s) so tests can run the loop fast.
fm_pr_wait_ci_green() {  # <pr-url> [worktree] [timeout-secs]
  local url=${1:?} wt=${2:-} timeout=${3:-900} tok head json state
  local waited=0 interval=${FM_PR_CI_SLEEP_SECS:-10}
  case "$timeout" in ''|*[!0-9]*) timeout=900 ;; esac
  case "$interval" in ''|*[!0-9]*) interval=10 ;; esac
  fm_pr_parse "$url" || return 2
  tok=$(fm_gitea_token "$wt") || return 2
  head=$(fm_pr_view_head "$url" "$wt") || return 2
  while [ "$waited" -lt "$timeout" ]; do
    if ! json=$(_fm_gitea_curl "$tok" GET \
      "$PR_BASE/api/v1/repos/$PR_OWNER/$PR_REPO/commits/$head/status" 2>/dev/null); then
      state=
    else
      state=$(printf '%s' "$json" | jq -r '.state // empty' 2>/dev/null)
    fi
    case "$state" in
      success)
        printf '%s\n' "$state"
        return 0
        ;;
      failure|error)
        printf '%s\n' "$state"
        return 1
        ;;
    esac
    sleep "$interval"
    waited=$((waited + interval))
  done
  echo "timeout"
  return 2
}

# Build a canonical PR URL from a worktree's origin remote + PR number, so the
# fm_pr_* accessors (which take a URL) can be used when only a number is known
# (e.g. teardown's branch-derived PR lookup). GitHub uses /pull/, Gitea /pulls/.
fm_pr_url_from_worktree() {  # <worktree> <number>
  local wt=${1:?} n=${2:?} url host path owner repo
  url=$(cd "$wt" && git remote get-url origin 2>/dev/null) || return 1
  case "$url" in
    git@*) host=${url#git@}; host=${host%%:*}; path=${url#*:} ;;
    https://*) path=${url#https://}; path=${path#*@}; host=${path%%/*}; path=${path#*/} ;;
    *) return 1 ;;
  esac
  owner=${path%%/*}
  repo=${path#*/}; repo=${repo%%/*}; repo=${repo%.git}
  [ -n "$host" ] && [ -n "$owner" ] && [ -n "$repo" ] || return 1
  case "$host" in
    github.com) printf 'https://%s/%s/%s/pull/%s' "$host" "$owner" "$repo" "$n" ;;
    *) printf 'https://%s/%s/%s/pulls/%s' "$host" "$owner" "$repo" "$n" ;;
  esac
}
