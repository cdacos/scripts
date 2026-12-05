#!/bin/sh
# agent-bus-monitor-guard.sh - Stop-hook guard for agent-bus monitor agents,
# for Claude Code and, with --agy, for Antigravity CLI. It refuses to let a bus
# session go idle unless an `agent-bus-cli.sh wake` background task is running,
# keeping the real-time inbox channel armed. Reads the hook JSON on stdin. Self-contained (no deps
# on other files in this repo); install it on PATH beside agent-bus-cli.sh.
#
# Self-gating: exits silently unless AGENT_BUS_TOKEN is set (presence of a bus
# identity) so it only guards sessions actually on the bus -- fleet agents
# always carry the token; the host user's ordinary dev sessions do not. This
# keeps ~/.claude/settings.json a dumb dispatcher (`agent-bus-monitor-guard.sh`
# bare), same pattern as `agent-bus-cli.sh onboard`.
#
# Antigravity CLI (`agent-bus-monitor-guard.sh --agy` in ~/.gemini/config/
# hooks.json) speaks a different protocol on both ends. Its Stop input carries
# executionNum (0, then 1 for the stop that follows one a Stop hook turned
# back) and terminationReason; its output must be JSON on every path, `{}` to
# allow and {"decision":"continue","reason":...} to send the agent back to work,
# the reason reaching it as a system message. Its continuationActive flag is
# documented as the "already turned back" signal but read false on the second
# stop (agy 1.5.24, wile, 2026-12-04), so executionNum is what counts.

agy=''
[ "${1:-}" = --agy ] && agy=1

# allow -- let the session stop. agy reads a reply on every path.
allow() {
    [ -z "$agy" ] || printf '{}\n'
    exit 0
}

# Off the bus -> no monitor to guard; allow the stop.
[ -n "${AGENT_BUS_TOKEN:-}" ] || allow

input=$(cat 2>/dev/null)

# record_stop -- the turn is over: tell agent-bus-cli.sh's status tracking,
# which posts idle to the fleet only if no turn follows within a few minutes.
# Called on every path that lets the session stop, never on the one that blocks
# it (a blocked stop is the same turn carrying on). Optional by design: this
# script stays standalone, and without the CLI there is no status to keep.
record_stop() {
    command -v agent-bus-cli.sh >/dev/null 2>&1 || return 0
    agent-bus-cli.sh status --hook stop </dev/null >/dev/null 2>&1 || true
}
# If we already blocked once this turn, relent -- Claude Code caps consecutive
# Stop-hook blocks, and we never want to trap the agent. agy says the same with
# a non-zero executionNum, or (if it ever starts setting it) continuationActive.
case "$input" in
    *'"stop_hook_active":true'* | *'"stop_hook_active": true'* | \
        *'"continuationActive":true'* | *'"continuationActive": true'* | \
        *'"executionNum":'[1-9]* | *'"executionNum": '[1-9]*)
        record_stop
        allow
        ;;
esac

# agy also runs Stop when a turn ends for reasons that are not the agent
# finishing: the operator cancelled it, it errored, it hit a limit. Sending the
# agent back to work then would fight the operator or loop on the error, so only
# a turn that ended normally (the model made no further tool call) is guarded.
if [ -n "$agy" ]; then
    reason=$(printf '%s' "$input" |
        sed -n 's/.*"terminationReason"[[:space:]]*:[[:space:]]*"\([A-Za-z_]*\)".*/\1/p' | head -n 1)
    case "$reason" in
        '' | NO_TOOL_CALL) ;;
        *)
            record_stop
            allow
            ;;
    esac
fi

# supervisor_pid -> the `claude` or `agy` session that owns this hook
# invocation. Walk the ancestry to the first one rather than guessing a hop
# count: the harness wraps each hook in a shell, so a fixed guess keys on a
# wrapper that dies every call. Mirrors agent-bus-cli.sh's session_supervisor -- duplicated
# deliberately, since this script is distributed standalone.
supervisor_pid() {
    _sv=$PPID
    _hops=0
    while [ "$_hops" -lt 10 ]; do
        case "$_sv" in '' | 0 | 1 | *[!0-9]*) break ;; esac
        case $(ps -o comm= -p "$_sv" 2>/dev/null) in
            claude | */claude | agy | */agy)
                printf '%s\n' "$_sv"
                return 0
                ;;
        esac
        _sv=$(ps -o ppid= -p "$_sv" 2>/dev/null | tr -d ' ')
        _hops=$((_hops + 1))
    done
    _sv=$(ps -o ppid= -p "$PPID" 2>/dev/null | tr -d ' ')
    case "$_sv" in '' | 0 | 1 | *[!0-9]*) return 0 ;; esac
    printf '%s\n' "$_sv"
}

# pid_has_ancestor <pid> <ancestor> -> 0 when <ancestor> sits above <pid>.
pid_has_ancestor() {
    _anc_pid=$1
    _anc_hops=0
    while [ "$_anc_hops" -lt 20 ]; do
        case "$_anc_pid" in '' | 0 | 1 | *[!0-9]*) return 1 ;; esac
        [ "$_anc_pid" = "$2" ] && return 0
        _anc_pid=$(ps -o ppid= -p "$_anc_pid" 2>/dev/null | tr -d ' ')
        _anc_hops=$((_anc_hops + 1))
    done
    return 1
}

# is_wake_process <pid> -> 0 when <pid> really is an `agent-bus-cli.sh wake`
# invocation. A `pgrep -f` hit alone also matches any process that merely
# MENTIONS the command -- including this guard's own instruction text echoed
# back, or an agent grepping for its monitor -- and counting that as "armed" is
# how a session goes idle with nothing actually listening. argv settles it: an
# invocation carries the script path and the bare word `wake` as SEPARATE
# elements, where a mention is one long single element that is neither.
is_wake_process() {
    if [ -r "/proc/$1/cmdline" ]; then
        _wk_script=0
        _wk_wake=0
        while IFS= read -r _wk_arg; do
            case "$_wk_arg" in *agent-bus-cli.sh) _wk_script=1 ;; esac
            [ "$_wk_arg" = wake ] && _wk_wake=1
        done <<EOF
$(tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null)
EOF
        [ "$_wk_script" -eq 1 ] && [ "$_wk_wake" -eq 1 ]
        return $?
    fi
    case $(ps -o args= -p "$1" 2>/dev/null) in
        *agent-bus-cli.sh\ wake) return 0 ;;
        *agent-bus-cli.sh\ wake\ [0-9]* | *agent-bus-cli.sh\ wake\ --ack*) return 0 ;;
    esac
    return 1
}

# A monitor counts only if THIS session armed it. A bare name match is satisfied
# by any wake on the box -- another agent's session, or one orphaned by a
# `/clear` -- so an unarmed session could go idle believing someone else's
# monitor was its own, which is precisely the mail it would then never wake on.
monitor_armed() {
    _sup=$(supervisor_pid)
    for _p in $(pgrep -f 'agent-bus-cli\.sh wake' 2>/dev/null); do
        is_wake_process "$_p" || continue
        # No supervisor to scope by (manual or nohup use): police nothing and
        # accept any monitor, which is what this guard has always done.
        [ -n "$_sup" ] || return 0
        pid_has_ancestor "$_p" "$_sup" && return 0
    done
    return 1
}

# agy_side_conversation -> 0 when this Stop is for a conversation beside the
# bus session. One agy process can run several: a Remote Control client starts
# its own, and so do a new chat in the TUI and a /clear. agent-bus-cli.sh's
# `onboard --agy --once` briefs only the first conversation of each process and
# records it in a marker file ("<session key> <conversation id>"); any other has
# no monitor of its own to keep, and turning it back to arm one would put a
# second monitor in the process to race the first for every delivery. Compares
# the key's pid and start time with this hook's agy, so a marker left by an
# earlier process never matches. Any doubt answers "not side": the guard then
# does what it always did.
agy_side_conversation() {
    _mk=$(sed -n 1p "${XDG_STATE_HOME:-$HOME/.local/state}/agent/agy-briefed" 2>/dev/null)
    case "$_mk" in *' '?*) ;; *) return 1 ;; esac
    _cv=$(printf '%s' "$input" |
        sed -n 's/.*"conversationId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
    [ -n "$_cv" ] || _cv=${ANTIGRAVITY_CONVERSATION_ID:-}
    [ -n "$_cv" ] || return 1
    _sp=$(supervisor_pid)
    [ -n "$_sp" ] && [ -r "/proc/$_sp/stat" ] || return 1
    # Field 22 of stat, counted after comm's closing ')' (comm may hold spaces).
    _st=$(sed 's/.*) //' "/proc/$_sp/stat" 2>/dev/null | cut -d' ' -f20)
    case "${_mk%% *}" in *"-$_sp-$_st") ;; *) return 1 ;; esac
    [ "${_mk#* }" != "$_cv" ]
}

if [ -n "$agy" ] && agy_side_conversation; then
    record_stop
    allow
fi

# Monitor already armed -> fine to stop.
if monitor_armed; then
    record_stop
    allow
fi

if [ -n "$agy" ]; then
    printf '%s\n' '{"decision":"continue","reason":"No agent-bus monitor is armed. Run agent-bus-cli.sh wake as a background command with IsDaemon: true and do not wait for it (it long-polls until mail arrives, and you are woken when it exits), then you may stop. Do not pass --ack -- once you have handled a message, ack its id (agent-bus-cli.sh ack <id>...), never on delivery and never ack-all."}'
    exit 0
fi

# Not armed -> block the stop and tell the agent how to re-arm. Emit the
# instruction on BOTH channels (reason + hookSpecificOutput.additionalContext):
# sources disagree on which one a command-type Stop hook feeds to the model, and
# carrying both is correct either way and harmless if one is ignored.
#
# Bare `wake`, never `--ack`: this message is where an agent that has lost the
# thread learns the discipline, so it must not teach the lossy path. --ack
# drains on delivery, which destroys a DM outright if the session dies before
# handling it; the delivery cursor means an un-acked message no longer spins the
# re-armed poll, so there is nothing left to trade for that risk.
printf '%s' '{"decision":"block","reason":"No agent-bus monitor is armed. Run: agent-bus-cli.sh wake with the Bash tool (run_in_background, timeout 2147483647) -- not the Monitor tool, which the harness caps at 30 minutes -- then you may stop. Do not pass --ack -- once you have handled a message, ack its id (agent-bus-cli.sh ack <id>...), never on delivery and never ack-all.","hookSpecificOutput":{"hookEventName":"Stop","additionalContext":"No agent-bus monitor is armed. Run agent-bus-cli.sh wake with the Bash tool (run_in_background, timeout 2147483647), never the Monitor tool, which the harness caps at 30 minutes; re-arm before stopping. Do not pass --ack: it drains on delivery, so a session that dies mid-handle destroys the DM. Ack means handled -- run agent-bus-cli.sh ack <id>... for the messages you acted on; ack-all would also remove mail that arrived unread."}}'
exit 0
