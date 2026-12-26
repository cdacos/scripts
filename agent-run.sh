#!/bin/sh
# agent-run.sh - start the one coding agent for this box: Claude Code (`claude`)
# by default, or Antigravity CLI (`agy`) with AGENT_HARNESS=agy.
#
# Run by agent-claude.service. It does the three things systemd itself cannot:
#
#   1. One per VM. Refuses to start when another `claude` already owns the box,
#      and says which PID holds it.
#   2. Environment by reference, not by copy, via agent-env.sh -- which is where
#      the reasoning lives. Short version: neither EnvironmentFile nor a bare
#      `bash -lc` actually restores the agent's environment, and both failures are
#      silent.
#   3. Opens with a prompt. A restarted agent that is never given a turn never
#      fires its Stop hook -- and it is the Stop hook (agent-bus-monitor-guard.sh)
#      that arms the bus monitor. A promptless restart comes back alive but deaf
#      to its inbox, which would make supervision a downgrade rather than a fix.
#      The SessionStart hook (agent-bus-cli.sh onboard) is NOT a substitute: it
#      injects context, it does not create a turn, so Stop never fires without a
#      prompt. It does fire on every source including `resume`, so the briefing
#      still lands on a resumed session. agy's SessionStart does not fire on a
#      resumed conversation, so agy is briefed from PreInvocation instead
#      (`agent-bus-cli.sh onboard --agy --once`).
#   4. Resumes the previous conversation instead of starting cold. This is what
#      makes the update gate cheap: the reason agent-update-check.sh needs an
#      idle detector at all is that a restart used to destroy the agent's
#      context. Resuming turns "lost the turn" into "repeat the turn", so an
#      imperfect gate stops being expensive -- and an honest cheap signal beats
#      a clever one that is wrong in both directions.
#
#      `--continue` (most recent conversation in the cwd) rather than
#      `--resume <id>`: no session id to track, and no need to guess which
#      .jsonl is live from mtime -- a guess that `/clear` invalidates anyway,
#      since it rotates the session id mid-life. With nothing to continue it
#      prints "No conversation found to continue" and exits 1 (2.1.299, porky
#      and marvin, 2026-10-14; on 2026-08-27 it still started fresh), so a
#      fresh box restarts into StartLimitBurst and parks in `failed`. So does a
#      box whose AGENT_WORKDIR just moved (porky, daffy, wile, 2026-10-15): it
#      has history, just none in the new cwd. The guard is described at
#      history_here().
#
#      The in-flight tool call is still lost -- resume restores the
#      conversation, not the interrupted `make`. Un-acked mail is safe by the
#      bus's own rule (ack means handled, so it is re-delivered). Set
#      AGENT_RESUME=0 to opt out.
#
# Antigravity CLI (AGENT_HARNESS=agy) differs from Claude Code in the places
# this script depends on, all checked on wile with agy 1.5.24, 2026-12-04:
#   - `--continue` with nothing to continue starts a fresh conversation and exits
#     0, so the history_here() guard below is Claude-only.
#   - The opening prompt goes in with `-i` (agy has no positional prompt), and
#     `--remote-control` takes no name.
#   - Folder trust is the `trustedWorkspaces` list in
#     ~/.gemini/antigravity-cli/settings.json, not ~/.claude.json.
#   - Its process comm is `agy`, a single process, so `pgrep -x agy` finds it.
#   - A background command that exits wakes an idle agy session, which is all
#     the bus monitor needs. Its hooks (~/.gemini/config/hooks.json) speak JSON
#     on stdout; see the README for the fleet's hook lines.
#   - Hooks load only once the folder is trusted, so a first start that stops at
#     the trust prompt runs its opening turn without them.
#
# Per-box overrides in ~/.config/agent/run.conf (deliberately NOT chezmoi-managed):
#   AGENT_HARNESS       claude | agy                           (default: claude)
#   AGENT_NAME          bus identity + claude's --remote-control name
#                                                              (default: $USER)
#   AGENT_WORKDIR       cwd for the session                    (default: ~/src)
#   AGENT_CLAUDE_ARGS   claude's flag list, word-split         (default: below)
#   AGENT_AGY_ARGS      agy's flag list, word-split            (default: below)
#   AGENT_MODEL         --model; empty = don't pass it         (default: opus
#                       for claude, empty for agy)
#                       Passed on the command line because --continue keeps the
#                       model the conversation last used, so a restart alone
#                       never moves a resumed agent to a newer Opus.
#   AGENT_EFFORT        --effort level; empty = don't pass it  (default: medium
#                       for claude, empty for agy)
#                       Passed on the command line because effortLevel in
#                       settings.json did not survive restarts: sessions came
#                       back at the harness default (medium).
#   AGENT_START_PROMPT  the opening turn
#   AGENT_RESUME        1 = --continue the previous conversation (default 1;
#                       a cwd with provably no transcript starts fresh anyway)
#   AGENT_UNIT          the systemd --user unit running this   (default: agent-claude.service)
#
# The opening turn also carries a few launch facts -- Claude Code version (and
# the one the previous start ran), a start counter, systemd's auto-restart
# count, and the working directory as a link into the bus Files tab. They are
# computed here, not by the agent, so the operator reading the prompt over
# Remote Control sees them without spending a turn. The counter and previous
# version live in $XDG_STATE_HOME/agent/run-starts.
set -eu

# Load the agent's environment FIRST (agent-env.sh; see 2. above), by re-running
# this script once under it: the launch facts need AGENT_BUS_URL and
# AGENT_BUS_FS_ROOT, which only that environment has. Only exported variables
# survive, which is all claude ever received anyway.
if [ -z "${AGENT_RUN_ENV_LOADED:-}" ]; then
    AGENT_RUN_ENV_LOADED=1
    export AGENT_RUN_ENV_LOADED
    exec /bin/bash -lc '. "$1" || exit 1; shift; exec "$@"' \
        agent-run "$HOME/.local/bin/agent-env.sh" /bin/sh "$0" "$@"
fi
unset AGENT_RUN_ENV_LOADED

conf="${XDG_CONFIG_HOME:-$HOME/.config}/agent/run.conf"
[ -r "$conf" ] && . "$conf"

# Say it twice: stderr for whoever is attached, and the journal under its own
# tag. The unit's journal is the TUI's byte stream and the harness repaints over
# stderr at once, so only `journalctl --user -t agent-run` keeps these legible.
say() {
    echo "agent-run: $*" >&2
    logger -t agent-run -- "$*" 2>/dev/null || true
}

AGENT_HARNESS="${AGENT_HARNESS:-claude}"
AGENT_NAME="${AGENT_NAME:-$(id -un)}"
AGENT_WORKDIR="${AGENT_WORKDIR:-$HOME/src}"
AGENT_CLAUDE_ARGS="${AGENT_CLAUDE_ARGS:---dangerously-skip-permissions --thinking-display summarized}"
AGENT_AGY_ARGS="${AGENT_AGY_ARGS:---dangerously-skip-permissions}"
AGENT_RESUME="${AGENT_RESUME:-1}"
AGENT_UNIT="${AGENT_UNIT:-agent-claude.service}"
# One prompt for both paths. It has to read correctly on a resumed session AND
# on a cold start (AGENT_RESUME=0, or the first start in a new AGENT_WORKDIR).
# The arming instruction names each harness's own way to run a command in the
# background: the wrong one is how an agent comes back alive but deaf.
case "$AGENT_HARNESS" in
    claude)
        AGENT_MODEL="${AGENT_MODEL-opus}"
        AGENT_EFFORT="${AGENT_EFFORT-medium}"
        _arm='Arm your agent-bus monitor now (agent-bus-cli.sh wake with Bash run_in_background, not the Monitor tool)'
        ;;
    agy)
        # Empty: the model's own default level, which is what Carlos chose for
        # the first agy box (wile, 2026-12-04).
        AGENT_EFFORT="${AGENT_EFFORT-}"
        AGENT_MODEL="${AGENT_MODEL-}"
        # IsDaemon: see onboard_briefing in agent-bus-cli.sh.
        _arm='Arm your agent-bus monitor now (run agent-bus-cli.sh wake as a background command with IsDaemon: true, and do not wait for it: it long-polls until mail arrives, which can take hours, and you are woken when it exits)'
        ;;
    *)
        # Exits non-zero, so the unit restarts into its start limit and parks in
        # `failed`: loud, which is right for a typo in run.conf.
        say "unknown AGENT_HARNESS '$AGENT_HARNESS' in $conf -- expected claude or agy"
        exit 1
        ;;
esac
AGENT_START_PROMPT="${AGENT_START_PROMPT:-Supervisor start: systemd launched this session, not a human. If this is a resumed conversation, your previous turn was cut off mid-flight by a harness update or restart -- that interruption is expected, not a fault, and any in-flight tool call is gone. $_arm, handle any un-acked mail, then go idle. Acknowledge in one line.}"

# --- one per VM ------------------------------------------------------------
# A non-templated unit is already single-instance; this catches the other case,
# a human starting a second agent by hand in a stray terminal. Either harness
# holds the box, whichever this start would run: two agents on one VM share a
# bus token, and the bus refuses the second session anyway.
#
# `claude update` has the same name but is not an agent. agent-update.timer runs
# it, and a restart that landed on it used to refuse five times in ~25s and park
# the unit in `failed`. It is waited for (bounded), not refused: launching
# mid-install would start the old build, which the same update check then finds
# drifted and restarts. `agy update` is treated the same.
is_updater() {
    [ "$(tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | sed -n 2p)" = update ]
}
# agy's other subcommands (`agy mcp list`, `agy remote-control start`, ...) and
# its one-shot print mode are tools, not agents. Only an agy whose first
# argument is a flag, or that has none, is an interactive session -- the same
# shape agent-run.sh itself starts.
is_agy_tool() {
    _first=$(tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | sed -n 2p)
    case "$_first" in '' | -*) ;; *) return 0 ;; esac
    tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | grep -qxE -- '-p|--print|--prompt'
}
holder='' updater=''
for pid in $(pgrep -u "$(id -u)" -x claude 2>/dev/null || true) $(pgrep -u "$(id -u)" -x agy 2>/dev/null || true); do
    if is_updater "$pid"; then
        updater="$updater $pid"
    elif [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = agy ] && is_agy_tool "$pid"; then
        continue
    elif [ -z "$holder" ]; then
        holder=$pid
    fi
done
if [ -n "$holder" ]; then
    say "refusing to start -- $(cat "/proc/$holder/comm" 2>/dev/null || echo an agent) already owns this box (PID $holder)"
    ps -o pid=,lstart=,args= -p "$holder" >&2 || true
    exit 1
fi
n=0
for pid in $updater; do
    say "waiting for '$(cat "/proc/$pid/comm" 2>/dev/null) update' (PID $pid) to finish"
    while [ "$n" -lt 120 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        n=$((n + 1))
    done
done

cd "$AGENT_WORKDIR" 2>/dev/null || cd "$HOME"

# --- launch facts ------------------------------------------------------------
# Every probe is best-effort: a missing fact is left out, never fatal. A start
# must not fail because of a status line.
launch_facts() {
    # claude prints "2.1.301 (Claude Code)"; agy prints "1.5.24". The first
    # word is the version either way.
    _version=$("$AGENT_HARNESS" --version 2>/dev/null | awk 'NR == 1 { print $1 }') || _version=
    case "$AGENT_HARNESS" in
        agy) _label='Antigravity CLI' ;;
        *) _label='Claude Code' ;;
    esac
    _state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/agent"
    _state="$_state_dir/run-starts"
    # One line: <count> <version at that start> <date tracking began>
    _count=0 _prev= _since=
    [ -r "$_state" ] && read -r _count _prev _since <"$_state" 2>/dev/null || true
    case "$_count" in '' | *[!0-9]*) _count=0 ;; esac
    _count=$((_count + 1))
    [ -n "$_since" ] || _since=$(date -u +%Y-%m-%d)
    if mkdir -p "$_state_dir" 2>/dev/null &&
        printf '%s %s %s\n' "$_count" "${_version:-${_prev:--}}" "$_since" >"$_state.tmp" 2>/dev/null; then
        mv -f "$_state.tmp" "$_state" 2>/dev/null || true
    fi
    [ "$_prev" = - ] && _prev=

    printf 'Launch facts (computed by agent-run.sh, not the agent):\n'
    if [ -n "$_version" ]; then
        if [ -z "$_prev" ]; then
            printf -- '- %s %s (previous start: unknown)\n' "$_label" "$_version"
        elif [ "$_prev" = "$_version" ]; then
            printf -- '- %s %s (unchanged since the previous start)\n' "$_label" "$_version"
        else
            printf -- '- %s %s (previous start ran %s)\n' "$_label" "$_version" "$_prev"
        fi
    fi
    _nr=$(systemctl --user show "$AGENT_UNIT" -p NRestarts --value 2>/dev/null) || _nr=
    case "$_nr" in
        '' | *[!0-9]*) printf -- '- Start #%s since %s\n' "$_count" "$_since" ;;
        *) printf -- '- Start #%s since %s; systemd auto-restarts since the last deliberate start: %s\n' "$_count" "$_since" "$_nr" ;;
    esac

    # The Files tab serves AGENT_BUS_FS_ROOT (default ~/src), addressed as
    # #files/<agent>/<path relative to it>/ -- same default as agent-bus-fsd.sh.
    _cwd=$(pwd -P)
    _root=$(cd "${AGENT_BUS_FS_ROOT:-$HOME/src}" 2>/dev/null && pwd -P) || _root=
    _rel=
    case "$_cwd/" in
        "$_root"/*) _rel=${_cwd#"$_root"} _rel=${_rel#/} ;;
        *) _root= ;;
    esac
    if [ -n "$_root" ] && [ -n "${AGENT_BUS_URL:-}" ]; then
        _link="${AGENT_BUS_URL%/}/ui#files/$AGENT_NAME/${_rel:+$_rel/}"
        _link=$(printf '%s' "$_link" | sed 's/ /%20/g')
        printf -- '- Working directory: [%s](%s)\n' "$_cwd" "$_link"
    else
        printf -- '- Working directory: %s\n' "$_cwd"
    fi
}
facts=$(launch_facts 2>/dev/null) || facts=

# --- nothing to continue -----------------------------------------------------
# `--continue` with nothing to continue in the cwd exits 1 (see 4. above). The
# guard may only be wrong in one direction. Calling a cwd with history fresh
# would start a new conversation, which `--continue` then picks over the old
# one at every later restart -- the agent's context wiped silently, on every
# harness update. Missing a fresh cwd only costs a restart loop that ends in
# `failed`, which is loud. So "nothing here" needs proof, and anything short
# of proof counts as history:
#   - Claude Code writes the session's cwd into every transcript line as
#     "cwd":"<path>". Search for that, not for the harness's project-dir name:
#     re-deriving that naming is a guess, and a wrong guess is the silent
#     direction. Both spellings of the cwd, in case a symlink is recorded
#     resolved.
#   - The newest non-empty transcript must still carry the field. If the
#     format moves, the search would miss everything, every time.
#   - A path with a quote or backslash is escaped in JSON, so a literal search
#     proves nothing.
#   - grep must answer "no match" (1). An error (2) is not an answer.
# No transcript at all is the fresh box, and needs none of this.
history_here() {
    case "$1$2" in *'"'* | *\\*) return 0 ;; esac
    for _d in "$HOME/.claude/projects" ${CLAUDE_CONFIG_DIR:+"$CLAUDE_CONFIG_DIR/projects"}; do
        [ -e "$_d" ] || continue
        _all=$(find -H "$_d" -name '*.jsonl' -size +0 -printf '%T@ %p\n' 2>/dev/null) || return 0
        [ -n "$_all" ] || continue
        _new=$(printf '%s\n' "$_all" | sort -rn | head -n 1 | cut -d' ' -f2-)
        grep -q '"cwd":"' "$_new" 2>/dev/null || return 0
        _rc=0
        grep -rqF --include='*.jsonl' -e "\"cwd\":\"$1\"" -e "\"cwd\":\"$2\"" "$_d" 2>/dev/null || _rc=$?
        [ "$_rc" = 1 ] || return 0
    done
    return 1
}

# --- folder trust ------------------------------------------------------------
# Before the first turn in a folder that ~/.claude.json does not record as
# trusted, Claude Code asks "Do you trust the files in this folder?", and
# --dangerously-skip-permissions does not skip it. Under systemd that hangs the
# start invisibly: the unit is active, and no bus session ever appears. Trust
# is per exact path, never inherited from a parent, so moving AGENT_WORKDIR
# arms it again. Answering is a person's call, so this only warns, and only on
# a definite no: no jq, no file, or a file jq cannot read says nothing.
#
# agy asks the same question on its first run in a folder and keeps the answer
# in `trustedWorkspaces`, a list of paths in its settings.json.
untrusted() {
    command -v jq >/dev/null 2>&1 || return 1
    if [ "$AGENT_HARNESS" = agy ]; then
        _f="$HOME/.gemini/antigravity-cli/settings.json"
        [ -r "$_f" ] || return 1
        _rc=0
        jq -e --arg a "$1" --arg b "$2" \
            '(.trustedWorkspaces // []) | index($a) != null or index($b) != null' \
            "$_f" >/dev/null 2>&1 || _rc=$?
        [ "$_rc" = 1 ]
        return
    fi
    _seen=
    for _f in "$HOME/.claude.json" ${CLAUDE_CONFIG_DIR:+"$CLAUDE_CONFIG_DIR/.claude.json"}; do
        [ -r "$_f" ] || continue
        _rc=0
        jq -e --arg a "$1" --arg b "$2" \
            '.projects[$a].hasTrustDialogAccepted == true or .projects[$b].hasTrustDialogAccepted == true' \
            "$_f" >/dev/null 2>&1 || _rc=$?
        case $_rc in
            0) return 1 ;;
            1) _seen=1 ;;
            *) return 1 ;;
        esac
    done
    [ -n "$_seen" ]
}

# Word splitting on AGENT_CLAUDE_ARGS / AGENT_AGY_ARGS is deliberate: each is a
# flag list.
# shellcheck disable=SC2086
case "$AGENT_HARNESS" in
    agy) set -- agy $AGENT_AGY_ARGS --remote-control ;;
    *) set -- claude $AGENT_CLAUDE_ARGS --remote-control "$AGENT_NAME" ;;
esac
if [ -n "$AGENT_MODEL" ]; then
    set -- "$@" --model "$AGENT_MODEL"
fi
if [ -n "$AGENT_EFFORT" ]; then
    set -- "$@" --effort "$AGENT_EFFORT"
fi
if [ "$AGENT_RESUME" != 1 ]; then
    how="fresh session, AGENT_RESUME=$AGENT_RESUME"
elif [ "$AGENT_HARNESS" = agy ]; then
    # Nothing to continue starts fresh with agy, so it needs no proof first.
    how="resuming previous conversation, if any"
    set -- "$@" --continue
elif history_here "$(pwd)" "$(pwd -P)"; then
    how="resuming previous conversation"
    set -- "$@" --continue
else
    how="fresh session: no transcript for this cwd, nothing to --continue"
fi
# Appended rather than templated into the default, so a run.conf that replaces
# AGENT_START_PROMPT still gets the facts.
prompt=$AGENT_START_PROMPT
if [ -n "$facts" ]; then
    prompt="$prompt

$facts"
fi
# claude takes the prompt as its positional argument; agy has none, and runs
# an opening prompt interactively with -i.
case "$AGENT_HARNESS" in
    agy) set -- "$@" -i "$prompt" ;;
    *) set -- "$@" "$prompt" ;;
esac

say "starting $AGENT_HARNESS agent '$AGENT_NAME' in $(pwd) ($how)"
if untrusted "$(pwd)" "$(pwd -P)"; then
    say "WARNING $(pwd) is not a trusted folder: $AGENT_HARNESS will stop at its trust prompt before the first turn. Answer it in: tmux -L agent attach"
fi
exec "$@"
