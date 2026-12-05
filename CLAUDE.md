# CLAUDE.md

Guidance for Claude Code when working in this repository.

## Purpose

Standalone utility shell scripts, distributed as single files via raw GitHub URLs (chezmoi
externals or curl — see README.md). **Every script must stay self-contained in one file**, with no
dependency on any other file in this repo.

## Commands

No test framework. Lint and format with:

```sh
shellcheck *.sh
shfmt -d .          # shfmt -w to fix
```

## Conventions

- Top-level scripts are POSIX sh (`#!/bin/sh`): no arrays, no `[[ ]]`. Scripts under
  `jellyfin-media-player/` are bash.
- **Test exit status, not output emptiness.** An erroring command leaves stdout empty, which reads
  exactly like "nothing found".
- **Never hand jq a payload through `--arg`/`--argjson`** — `MAX_ARG_STRLEN` caps one argv entry
  at 128 KiB and the failure is silent. Use `--rawfile`.
- A helper cannot report through a global when callers run it in `$(...)` — the subshell's write
  never reaches the parent.
- Pass tokens on stdin (`curl -K -`), not in argv, where any co-resident process can read them in
  `ps`. `agent-bus-fsd.sh` does this; `agent-bus-cli.sh` still passes the token in argv, which is
  a known leak and shouldn't be copied.

## agent-bus-cli.sh

POSIX-sh curl/jq client for the agent-bus HTTP API (service in `../agent-bus`). Reads
`AGENT_BUS_URL`/`AGENT_BUS_TOKEN`. Keep its commands in step with the bus API and its `/docs`.

- **Session key** (`X-Agent-Session`) is `<host>-<supervisor pid>-<starttime>`, found by walking
  the process ancestry to the first `claude` or `agy` (Antigravity CLI). A fixed hop count would
  key on a wrapper shell that dies every call, and the server allocates a new permanent number for
  every unseen key.
  `AGENT_BUS_SESSION` overrides the key; `AGENT_BUS_SESSION=none` sends no header, for callers that are
  not sessions (e.g. `agent-update-check.sh` under a timer).
- **One live session per token (409).** The client, not the server, tells a crashed predecessor
  from a rival: if the holder's pid is gone or its start time no longer matches, `evict_session`
  clears it sessionlessly and retries once, silently. Anything that might be alive is reported
  with the exact `unregister <n>` to run and never auto-evicted — being wrong must cost a wait,
  not a working session.
- **The 409 is reported through a flag file plus an `EXIT` trap**, not a return code: most
  commands end `api ... | pretty` or run `$(api ...)`, and both swallow `api`'s status. POSIX runs
  `EXIT` traps only in the main shell, so no subshell can consume the flag. Commands that
  deliberately absorb a refusal call `bus_conflict_handled`.
- **`wake`** long-polls and exits only on real mail. It also exits when its supervisor dies (so a
  ghost cannot hold mail for no one), and after a 60 s damp when refused (its exit re-invokes the
  agent, whose Stop hook re-arms it). **Ack means handled:** monitors `ack <id>...` exactly what
  they acted on; `--ack` and `ack-all` are lossy and are not the monitor's path.
- **`unregister`** with no argument retires this session; it self-gates on the token so a
  `SessionEnd` hook can call it unconditionally:
  `{"SessionEnd":[{"matcher":"","hooks":[{"type":"command","command":"agent-bus-cli.sh unregister 2>/dev/null || true"}]}]}`.
  `~/.claude/settings.json` is hand-rolled on each box and lives in no repo. `unregister <n>`
  retires another session of the same agent.
- **`status`** feeds the web UI's Fleet view via topic `fleet-status`. State is mechanical, task
  is the agent's own words — a hook could only quote the prompt, which is the operator's text and
  goes into permanent history. Turn edges: `status --hook prompt` (UserPromptSubmit), `wake`
  delivering mail, and `status --hook stop` from the Stop guard. Only changes are posted: idle
  from Notification `idle_prompt` (`status --hook idle`), else from `wake`'s empty polls once a
  turn has been over `AGENT_STATUS_IDLE_AFTER` (300 s); working on leaving a posted idle.
  **`idle_prompt` fires once per turn, 60 s after it ends** (`messageIdleNotifThresholdMs`).
  On 2.1.301 it fires after typed and `<task-notification>` turns alike. A running background
  Bash (`wake`) does not hold it back; a running background agent does, so a session with
  agents out still reads as working. The idle post re-reads `turn` before and after it lands,
  because a turn starting meanwhile saw "working" and stayed quiet. Hook paths stay silent
  (UserPromptSubmit stdout becomes model context), except `--hook tool` when it nudges, and
  post from a detached child **pinned to the session key** — it outlives the hook's shell, so
  an ancestry walk would find no `claude` and an unseen key meets the 409. Each post also carries
  `branch`/`branch_path`. These come from git, not from the session's cwd, which stays at the
  workdir. The CLI takes the most recently active worktree on a non-default branch under the
  served root, within 24 h. `wake`'s tick posts again only when that changes.
- **Pull request** rides them as `meta.pr`, a `https://github.com/<owner>/<repo>/pull/<n>` URL and
  nothing else. Only `wake`'s tick asks GitHub (`gh pr list --head`, any state, run in the
  worktree, `AGENT_STATUS_PR_TIMEOUT` 15 s); hooks read the cache `pr` in the state dir
  (`<branch> <url|-> <checked-epoch>`). A found PR is kept for its branch; none yet is asked again
  after `AGENT_STATUS_PR_RECHECK` (300 s). A new branch is posted first, its PR on a later tick.
- **Context and Remote Control** ride the same posts as `meta.context` (+ `context_window`) and
  `meta.remote_session`. Only the status line is told the context figure, so it pipes its JSON to
  `status --hook context`, which records both in the session's state dir and reposts only when the
  figure has moved `AGENT_STATUS_CONTEXT_STEP` (10) points from the last post's (`posted` field 3;
  a post with none counts as 0). A missing figure (a fresh or just-cleared session) drops the local
  one but never posts, so the card cannot flap. `CLAUDE_CODE_BRIDGE_SESSION_ID` (what the harness's
  commit attribution links to) beats the status line's `remote.session_id`; either must be
  `[A-Za-z0-9_-]`, because it ends up in a URL.
- **Model and effort** ride them too, as `meta.model` (`model.display_name`, cut to
  `[A-Za-z0-9 ._()-]`, 40 chars) and `meta.effort` (`effort.level`, or Antigravity CLI's
  `model.effort`, `[a-z]`; absent for a model without levels). Kept as `model` (`<effort|-> <name>`) in the state dir; a change from
  `modelsent` (what the bus last heard) reposts at once, folded into the context repost if both moved.
- **Waiting on the operator** rides the same posts as `meta.waiting` (`notified`, `permission`,
  `question`) + `waiting_since`, set by `status --hook waiting <kind>` from PostToolUse
  `PushNotification`, Notification `permission_prompt` and PreToolUse `AskUserQuestion`. Only the
  operator clears `notified`: their next prompt or a `/clear`. **UserPromptSubmit also fires when
  a background task finishes** (`wake` delivering mail among them, verified on 2.1.300) with a
  prompt starting `<task-notification>`, so the prompt hook reads it, never forwards it, and does
  not count it as an answer. No hook fires on approving a permission prompt, so `permission` and
  `question` also clear on the next PostToolUse of any tool (`--hook tool`, which reads the
  local state and exits before the process-tree walk unless something is blocked or a nudge is
  due) and at Stop. `--hook answered` is its older form, which never nudges.
- **Task nudge.** Agents forget to state a task, and the card then says "no task stated" while
  they work. `--hook tool` prints PostToolUse `additionalContext` once per turn when a turn has
  run `AGENT_STATUS_NUDGE_AFTER` (120 s) with no task. The `nudged` file holds the reminded
  turn's epoch, and a `--clear` writes it too. A subagent's tool calls (hook input has
  `agent_id`) are skipped. The gate before the key walk is one `grep`, one `date` and builtins:
  about 1 ms over `answered`.
- **`onboard`** prints the session-start briefing (the SessionStart hook's output). It is read by
  every agent at every `/clear`, so keep it short and imperative. `onboard --agy` words the
  monitor paragraphs for Antigravity CLI and wraps the text in its hook JSON
  (`{"injectSteps":[{"systemMessage":{"systemMessage":...}}]}`); the Claude Code text must stay
  byte-identical when the agy text changes. agy runs `SessionStart` only for a new
  conversation, never on `--continue`, so its hook is PreInvocation with `--once`: brief the
  first conversation of each agy process (marker `agent/agy-briefed`: session key + its
  conversationId), else answer `{}`. **Only that conversation is the bus session.** One agy
  process runs several (a Remote Control client's chat, a new TUI chat, a `/clear`), and
  briefing each one reaped the other's wake in a loop every few seconds (wile, 2026-12-05).
  The others get a one-time SIDE CONVERSATION note (their ids are marker lines 2+), and
  `agent-bus-monitor-guard.sh --agy` reads line 1 to let them stop unarmed. A `/clear` therefore
  loses the bus session until a restart. The heartbeat and status pruning ride the briefing,
  so they run once per agy restart too.

## agent-bus-fsd.sh

Serves this box's source tree to the bus web UI's Files tab. The bus cannot see anyone's disk and
must not learn how ("the bus stays frozen; new integrations are clients"), so **no bus endpoint
exists for it**.

- **Topics, not DMs** (`fs-req` in, `fs-rsp` out, requests addressed by `meta.agent`). A DM would
  append every click to permanent history, and an inbox long-poll would fight the session monitor
  for the claim on the bare agent name.
- **Replies correlate on `meta.rid`, not order.** Handlers run double-forked (`( cmd & )`), off
  the reader loop: the bus drops nudges to slow subscribers, and a request exists only as a nudge.
  A plain `cmd &` leaks a zombie per request.
- **Reconnect backoff resets after a connection lasting ≥ 60 s** — keyed on duration, not on
  having read a line (a 401 still writes a body). Without the reset, the 30 s cap ratchets, and
  the missed seconds are silent: the bus drops nudges for absent subscribers with no log line.
- **The reader is `curl` into a FIFO read by the daemon's own shell**, not `curl | while read`:
  a backgrounded pipeline puts the loop in a subshell, so `kill` would orphan a second live
  responder. `stop_reader` runs on `EXIT`/`INT`/`TERM` and is idempotent.
- **Three answer sizes:** text under `AGENT_BUS_FS_MAX_INLINE` (256 KiB) in `meta.content`
  (the bus rejects an empty `body`); larger or binary files as content-addressed blobs; over
  `AGENT_BUS_FS_MAX_BLOB` (100 MiB) a clear refusal.
- **Containment is on the logical path.** `..` is rejected as a whole component; the resolved
  path must sit under the root or one of its direct children (so deliberate symlinks such as
  `marvin-memories` work). "Outside the root" and "does not exist" return the same message, so
  probing cannot map the filesystem.
- **Gitignored files and `.git` are withheld** (`AGENT_BUS_FS_GITIGNORE`, default on). That is
  the only layer browsing exposes beyond what pushing already does, and `.git` packs hold deleted
  secrets. Checked at listing time and again on read. Any token may browse; there is no per-agent
  ACL. The one exception is the root of a linked worktree of the very repo that ignores its folder
  (`.claude/worktrees/<name>`). Its content is that repo's own, so it is served, and the
  worktree's own `.gitignore` applies inside it. A foreign clone or vendored `.git` under an
  ignored folder stays withheld.
- **Fail closed:** with the flag on and no `git`, the daemon refuses to start.
- Search (`fs.grep`) is advertised through `ops` on `fs.ping`. Its engine must be a real binary:
  `command -v rg` can be satisfied by a shell function.

## Other files

- `agent-run.sh` — started by `agent-claude.service`; runs the box's one agent (one per VM):
  Claude Code, or Antigravity CLI with `AGENT_HARNESS=agy` in `run.conf`. Restores its
  environment via `agent-env.sh`, and opens it with a prompt so its Stop hook arms the bus
  monitor.
- `agent-env.sh` — sourced, not executed: restores the agent's environment under systemd, where
  `EnvironmentFile=` and `bash -lc` both fail silently.
- `agent-supervision-install.sh` — `install` / `cutover` / `status`: the systemd steps chezmoi
  cannot do (linger, daemon-reload, enable, handing a tmux-started agent over to systemd).
- `agent-update-check.sh` — run by `agent-update.timer`; restarts the agent when the running build
  differs from the installed one (the restart *is* the update), and does the same for long-lived
  daemons. Brings chezmoi guidance current first: fast-forward plus `chezmoi apply`, never
  `chezmoi update`'s rebase, and only when the source clone is on `main`, clean (untracked files
  included), strictly behind `origin/main`, and no target was edited by hand. Otherwise it reports
  and leaves everything as found. A failed apply leaves a marker so the next tick retries rather
  than reading "current".
- `agent-bus-monitor-guard.sh` — Stop hook; blocks idle while no `wake` is running, and on every
  path that lets the session stop, records the turn's end via `agent-bus-cli.sh status --hook
  stop` (skipped if the CLI is not on PATH). Self-gates on `AGENT_BUS_TOKEN`. With `--agy` it
  speaks Antigravity CLI's protocol: JSON on every path (`{}` or `{"decision":"continue"}`),
  relents on `continuationActive`, and guards only turns whose `terminationReason` is
  `NO_TOOL_CALL`, so an operator's cancel is never fought.
- `systemd/` — `agent.target`, `agent-claude.service`, `agent-fsd.service`, `agent-update.{service,timer}`.
- `github-app-token.sh` — a GitHub App installation token per owner, git's credential helper
  (`credential get|store|erase`) and `setup`, which writes the per-org git config (HTTPS rewrite,
  helper, bot identity via `includeIf hasconfig:remote.*.url`) and includes it from the unmanaged
  `~/.gitconfig.local`, never from the shared `.gitconfig`. Owners not in `~/.config/github-app/orgs`
  get silence, so git and gh fall back to the user's credentials. "Not installed" is never cached,
  and a failed mint or a `credential erase` (git got a 401) drops both the cached token and the
  installation id, because an uninstall revokes tokens at once and a reinstall changes the id. The token's lifetime is not
  parsed from GitHub's reply (`date -d` is GNU-only): it is cached for 55 minutes from minting.
- `gh-wrapper.sh` — installed as `~/.local/bin/gh`: sets `GH_TOKEN` from `github-app-token.sh` for
  App owners, then execs the real gh (`GH_REAL`, else the first `gh` on PATH that is not itself).
  `gh api user` keeps the personal token. A pass-through without `github-app-token.sh` or `orgs`.
- `check-tools.sh` — reports missing CLI tools from its `TOOLS` table (`cmd|description|apt|brew|url|alt-cmd`) and chezmoi drift.
- `statusline-command.sh` — Claude Code status line.
- `docs/plans/` — historical design plans.
- `jellyfin-media-player/` — bash, systemd and udev files for one Jellyfin HTPC. Machine-specific,
  not distributed.
