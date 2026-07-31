#!/usr/bin/env bash
# fm-send recipient assertion.
#
# A text send confirms that the target endpoint accepted and submitted the line.
# It never used to confirm WHO accepted it. A bare shell prompt echoes and
# clears typed text exactly like an agent composer, so a steer aimed at a
# running agent that lands in an exited pane's shell was reported as a confirmed
# delivery to nobody, and a relaunch command aimed at a shell that lands in a
# live agent's composer was reported the same way. These tests pin both
# directions of that mismatch, and pin that weaker classifier verdicts still
# deliver rather than blocking an ordinary steer.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-recipient)

# A fake tmux rich enough to drive fm_backend_tmux_agent_state as well as the
# composer/submit core:
#   list-windows -F '#{window_name}'   -> FM_FAKE_TMUX_WINDOWS (one per line)
#   display-message '#{pane_current_command}' -> FM_FAKE_TMUX_COMMAND
#   display-message '#{cursor_y}'      -> 1 (the empty content row of the box)
#   capture-pane                       -> a bordered box with an empty composer
# Together those make the submit verify `empty` while the recipient classifier
# reads whatever FM_FAKE_TMUX_COMMAND / FM_FAKE_TMUX_WINDOWS describe.
make_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb
  fb=$(fm_fakebin "$dir")
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    target=
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    printf 'send-keys target=%s literal=%s arg=%s\n' "$target" "$literal" "${1:-}" >> "$FM_TMUX_LOG"
    exit 0 ;;
  display-message)
    shift
    fmt=
    while [ $# -gt 0 ]; do
      case "$1" in
        -p) shift ;;
        -t) shift 2 ;;
        *) fmt=$1; shift ;;
      esac
    done
    case "$fmt" in
      *cursor_y*) printf '1\n' ;;
      *pane_current_command*) printf '%s\n' "${FM_FAKE_TMUX_COMMAND:-claude}" ;;
      *) printf '%%1\n' ;;
    esac
    exit 0 ;;
  capture-pane)
    printf '╭────╮\n│    │\n╰────╯\n'
    exit 0 ;;
  list-windows)
    printf '%s\n' "${FM_FAKE_TMUX_WINDOWS:-fm-lane-r1}"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  fm_fake_exit0 "$fb" sleep
  printf '%s\n' "$fb"
}

setup_case() {  # <name> -> echoes "<fakebin> <home> <log> <err>"
  local name=$1 dir home fb
  dir="$TMP_ROOT/$name"; mkdir -p "$dir"
  fb=$(make_stubs "$dir")
  home="$dir/home"; mkdir -p "$home/state"
  fm_write_meta "$home/state/lane-r1.meta" "window=sess:fm-lane-r1" "kind=ship" "harness=claude"
  : > "$dir/tmux.log"
  printf '%s %s %s %s\n' "$fb" "$home" "$dir/tmux.log" "$dir/send.err"
}

run_send() {  # <fakebin> <home> <log> <err> <command-name> <args...>
  local fb=$1 home=$2 log=$3 err=$4 comm=$5
  shift 5
  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" \
    FM_SEND_SETTLE=0 FM_FAKE_TMUX_COMMAND="$comm" FM_FAKE_TMUX_WINDOWS=fm-lane-r1 \
    "$SEND" "$@" >/dev/null 2>"$err"
}

# The core defect: the endpoint exists, its foreground process is a bare shell
# (the agent exited), and the text is a supervision instruction. Typing it at a
# shell prompt submits and clears exactly like a composer, so before the
# recipient assertion this send exited 0 and firstmate believed the hold landed.
test_hold_to_exited_pane_refuses() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case hold-to-shell)"

  run_send "$fb" "$home" "$log" "$err" bash lane-r1 "HOLD the E2E until I confirm"; rc=$?
  expect_code 1 "$rc" "a steer must not report success when the pane hosts a bare shell"
  got=$(cat "$err")
  assert_contains "$got" "recipient mismatch" "the refusal must name the recipient mismatch"
  assert_contains "$got" "--to-shell" "the refusal must name the deliberate shell escape hatch"
  got=$(cat "$log")
  assert_not_contains "$got" "HOLD the E2E" "a refused steer must never be typed at the shell prompt"
  pass "fm-send recipient: a steer to an exited pane's shell refuses instead of confirming delivery"
}

# The other direction: a relaunch command is a SHELL command. Sent to a pane
# whose agent is still live it lands in the agent's input as a message, which is
# how one launch line reached a live crewmate's prompt as text.
test_relaunch_to_live_agent_refuses() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case relaunch-to-agent)"

  # The real relaunch line substitutes the brief; the literal is kept
  # substitution-free here so the fixture cannot depend on shell expansion.
  run_send "$fb" "$home" "$log" "$err" claude lane-r1 --to-shell 'claude --dangerously-skip-permissions <brief>'; rc=$?
  expect_code 1 "$rc" "a shell command must not be typed into a live agent's input"
  got=$(cat "$err")
  assert_contains "$got" "recipient mismatch" "the refusal must name the recipient mismatch"
  assert_contains "$got" "live agent" "the refusal must say the endpoint holds a live agent"
  got=$(cat "$log")
  assert_not_contains "$got" "dangerously-skip-permissions" "a refused relaunch must never be typed into the agent"
  pass "fm-send recipient: a --to-shell relaunch to a live agent refuses instead of landing as text"
}

test_steer_to_live_agent_still_delivers() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case steer-to-agent)"

  run_send "$fb" "$home" "$log" "$err" claude lane-r1 "carry on"; rc=$?
  expect_code 0 "$rc" "the ordinary steer path must be unchanged for a live agent"
  got=$(cat "$log")
  assert_contains "$got" "target=sess:fm-lane-r1 literal=1 arg=carry on" "the steer must still be typed literally"
  assert_contains "$got" "target=sess:fm-lane-r1 literal=0 arg=Enter" "the steer must still be submitted"
  pass "fm-send recipient: an ordinary steer to a live agent is unaffected"
}

test_relaunch_to_exited_pane_delivers() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case relaunch-to-shell)"

  run_send "$fb" "$home" "$log" "$err" bash lane-r1 --to-shell "relaunch-command"; rc=$?
  expect_code 0 "$rc" "a --to-shell relaunch into an exited pane is the intended path"
  got=$(cat "$log")
  assert_contains "$got" "arg=relaunch-command" "the relaunch command must reach the shell"
  pass "fm-send recipient: a --to-shell relaunch into an exited pane delivers"
}

# An unprovable recipient must not block an ordinary steer, but it must not be
# silent either: the caller has to be able to tell a proven recipient from an
# unproven one.
test_ambiguous_recipient_delivers_with_disclosure() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case ambiguous)"

  run_send "$fb" "$home" "$log" "$err" some-unknown-process lane-r1 "carry on"; rc=$?
  expect_code 0 "$rc" "an unprovable recipient must not block an ordinary steer"
  got=$(cat "$err")
  assert_contains "$got" "recipient of this send" "an unproven recipient must be disclosed, not swallowed"
  got=$(cat "$log")
  assert_contains "$got" "arg=carry on" "the steer must still be delivered"
  pass "fm-send recipient: an unprovable recipient delivers with the uncertainty disclosed"
}

test_recipient_flag_rejected_with_key() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case key-flag)"

  run_send "$fb" "$home" "$log" "$err" claude lane-r1 --to-shell --key Escape; rc=$?
  expect_code 1 "$rc" "combining a recipient assertion with --key must be a loud error"
  got=$(cat "$err")
  assert_contains "$got" "does not apply to --key" "the error must explain why the combination is rejected"
  pass "fm-send recipient: a recipient assertion combined with --key is rejected"
}

test_key_path_unguarded() {
  local fb home log err rc got
  read -r fb home log err <<<"$(setup_case key-plain)"

  run_send "$fb" "$home" "$log" "$err" bash lane-r1 --key Escape; rc=$?
  expect_code 0 "$rc" "an interrupt stays valid for either recipient"
  got=$(cat "$log")
  assert_contains "$got" "arg=Escape" "the interrupt must still be sent"
  pass "fm-send recipient: the --key path stays unguarded"
}

test_hold_to_exited_pane_refuses
test_relaunch_to_live_agent_refuses
test_steer_to_live_agent_still_delivers
test_relaunch_to_exited_pane_delivers
test_ambiguous_recipient_delivers_with_disclosure
test_recipient_flag_rejected_with_key
test_key_path_unguarded
