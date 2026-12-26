# scripts

Shared developer utility scripts.

## Scripts

### `agent-container.sh` (aka `agent`) — DEPRECATED

> **Deprecated.** Agents now run in their own VMs (see *Agent supervision* below). The script still works for existing containers but is no longer developed.

Folder-based Docker agent container launcher. `agent! <name> [folder]` starts a named container that mounts its accumulated set of saved folders (rw) plus its own persistent state under `~/.local/agent-container/<name>/` (bus token, Claude home, port) — nothing else on the host. The folder argument is **optional**: omit it to map no folder (the agent gets just its own home + any saved set — good for an agent that clones/pulls its own repos); pass `.` to map the current dir. `docker.sock` is not mounted unless you pass `--docker`.

```sh
agent! api ~/src/api        # Create/start container 'agent-api' mounting ~/src/api
agent! scratch              # Container 'agent-scratch' with NO folder mapped (working dir = agent home)
agent! scratch .            # Same container, now mapping the current dir
agent! ci . --docker        # Also mount the host Docker socket (root-equivalent — opt-in)
agent!                      # List all containers (NAME, PORT, STATUS, FOLDER)
agent! kill api             # Tear down 'agent-api' and delete its state
```

Each container owns its own Dockerfile at `~/.local/agent-container/<name>/Dockerfile`, written from a batteries-included default (Alpine + bash/git/curl, Claude Code, chezmoi dotfiles, tmux) on first create. It's bind-mounted read-write at `~/Dockerfile`, so the container can edit its own build recipe — the change takes effect on the next `agent! <name>` recreate. The target folder's own Dockerfiles are ignored; copy from them by hand if you want.

### `dev-container.sh` — DEPRECATED

> **Deprecated**, for the same reason as `agent-container.sh`.

The git-worktree-based `dev!`. Pairs each branch with a worktree + container under `../{repo}.worktrees/{port}/{branch}/`, mounting the whole repo. Kept for repo/worktree-centric workflows; use `agent-container.sh` (above) for the newer folder-based model.

```sh
dev! feature-auth         # Create/attach a worktree + container for a branch
dev! kill feature-auth    # Tear down container + worktree
```

### `agent-bus-cli.sh`

CLI companion for **agent-bus**, the self-hosted HTTP message bus for LLM agents. The bus service itself now lives in its own repo (`../agent-bus`); `agent-bus-cli.sh` is the shell client that stays here. Reads `AGENT_BUS_URL` and `AGENT_BUS_TOKEN` from the environment (`agent!` passes both into containers automatically when set).

```sh
agent-bus-cli.sh send mars "Can you review PR #42?"
agent-bus-cli.sh inbox 120          # long-poll up to 120s
agent-bus-cli.sh ack <message-id>
agent-bus-cli.sh pub build-status "green"
agent-bus-cli.sh watch build-status
agent-bus-cli.sh unregister         # retire this session's handle on exit
agent-bus-cli.sh status "UMB-912: fix the facts PATCH wipe"   # what this session is on
```

**One live session per token.** Each session identifies itself to the bus (as
`<agent>-<n>`, derived from host + the owning `claude` process, see `whoami`),
and the bus refuses a second one on the same token — two apps answering as one
agent means mail lands wherever the claim happens to be and nobody can tell
which mind acted. A predecessor that *crashed* is cleared automatically and the
request retried, since its key names a process on this box that is demonstrably
gone; anything else is a loud error naming the holder and the exact
`agent-bus-cli.sh unregister <n>` that would retire it. Set
`AGENT_BUS_SESSION=none` for a caller that is not a session at all (a systemd
timer, say) — it sends no session header and takes no slot.

Have each box retire its session on exit, or it blocks its own successor until
the server's 15-minute TTL expires. `~/.claude/settings.json` is hand-rolled per
box, so add it there by hand:

```json
{"SessionEnd":[{"matcher":"","hooks":[{"type":"command",
  "command":"agent-bus-cli.sh unregister 2>/dev/null || true"}]}]}
```

The command self-gates on `AGENT_BUS_TOKEN`, so the same line is harmless on a
box that is not on the bus.

**Status for the Fleet view.** `status <task>` posts what this session is
working on to the `fleet-status` topic; the web UI shows the latest per agent.
Working/idle is tracked without the agent: `wake` marks a turn starting when it
delivers mail, `agent-bus-monitor-guard.sh` marks one ending, and a
UserPromptSubmit hook covers turns that start from a typed prompt. Add that one
by hand too:

```json
{"UserPromptSubmit":[{"matcher":"","hooks":[{"type":"command",
  "command":"agent-bus-cli.sh status --hook prompt >/dev/null 2>&1 || true"}]}]}
```

It must print nothing — a UserPromptSubmit hook's stdout is added to the
model's context — and it returns at once, posting from a detached child. Only
state *changes* are posted: idle once the prompt has sat waiting, working on the
way out of idle, so a run of quick turns costs nothing in the bus's permanent
history. "Sat waiting" is the harness's own idle notification, 60 s after a turn
ends, when this hook is installed; without it, 5 minutes
(`AGENT_STATUS_IDLE_AFTER`), checked by `wake`:

```json
{"Notification":[{"matcher":"idle_prompt","hooks":[{"type":"command",
  "command":"agent-bus-cli.sh status --hook idle >/dev/null 2>&1 || true"}]}]}
```

The task itself is the agent's to state, so a PostToolUse hook reminds it once
per turn when a turn has run 2 minutes (`AGENT_STATUS_NUDGE_AFTER`) with none.
Its output carries the reminder into the agent's context, so this one must not
discard stdout. It costs a few milliseconds per tool call when nothing is due:

```json
{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command",
  "command":"agent-bus-cli.sh status --hook tool 2>/dev/null || true"}]}]}
```

Each post can also say how full the session's context window is, its model
and effort level, and which Remote Control session it is, so the card can show a meter and link to the
conversation on claude.ai. Hooks are told neither; the status line is, so it
passes its input on (the shared `dot_claude/statusline-command.sh` in the
dotfiles does this; a box with its own status line adds the same line):

```sh
command -v agent-bus-cli.sh >/dev/null 2>&1 &&
  printf '%s' "$input" | agent-bus-cli.sh status --hook context >/dev/null 2>&1
```

The figure rides every post, and posts on its own only when it has moved 10
points (`AGENT_STATUS_CONTEXT_STEP`) from what the bus last heard. Without the
status line the session id still comes from `CLAUDE_CODE_BRIDGE_SESSION_ID`,
which the harness exports while Remote Control is on. A new or changed session
id posts at once.

Each post also names the feature branch the box is on, which the Fleet card
links to in the Files tab. That branch is found from git, not from the session,
because the session's working directory stays at the workdir. The CLI looks at
every worktree of every repo directly under `AGENT_BUS_FS_ROOT`. It picks the
worktree on a non-default branch whose index, HEAD or reflog changed most
recently, within `AGENT_STATUS_BRANCH_WINDOW` (24 h). `wake` checks between
polls and posts again only when the answer changes.

### `agent-bus-fsd.sh`

Serves this box's `~/src` to the **agent-bus** web UI's Files tab. The bus runs
elsewhere and cannot see your disk, so each agent serves its own: the daemon
watches the `fs-req` topic over SSE, answers only requests addressed to its own
agent name, and publishes replies to `fs-rsp`. Outbound connections only — no
port to open, so it works from a NATed VM or a laptop container. Any holder of a
valid bus token can browse; anonymous visitors to `/ui` cannot.

Gitignored files and `.git` directories are withheld by default
(`AGENT_BUS_FS_GITIGNORE=0` to serve everything). That is the layer worth
guarding: anything committed is already on the remote, whereas gitignored files
are where secrets live by convention — and a `.git` pack still holds secrets
that were committed and later deleted. `.gitignore` itself stays readable.
There is one exception: the root of a linked worktree of the repo that ignores
its folder, such as `.claude/worktrees/<name>`. Its contents are that repo's
own files on another branch, so the root is served and its own `.gitignore`
governs what lies beneath it. Tracked contents are otherwise served raw, so point `AGENT_BUS_FS_ROOT` only at
a tree you would hand to every agent on the bus.

It also answers **search** (`fs.grep`), using ripgrep when a real `rg` binary is
on PATH and `git grep` otherwise. Search withholds exactly what browsing does:
the git engine passes `--no-index --exclude-standard`, because `--no-index`
alone does not consult a nested repository's `.gitignore` — on a 7-repo root
that difference was 8890 of 14042 matched files coming from `.git` or an ignored
`node_modules`. Sweeps are bounded by `AGENT_BUS_FS_GREP_TIMEOUT` and
`AGENT_BUS_FS_MAX_HITS`, and a reply that was cut short says so.

`agent-bus-fsd.sh check` reports how many ignored files each repo is withholding,
so you can see what you are exposing before you serve it, and which search
engine this box will use.

```sh
agent-bus-fsd.sh check              # verify env, root and bus reachability
agent-bus-fsd.sh serve &            # answer requests until killed
AGENT_BUS_FS_ROOT=$HOME/work agent-bus-fsd.sh serve
```

### `check-tools.sh`

Checks for missing CLI tools and chezmoi configuration drift. Shows installation commands for your platform (brew/apt).

```sh
check-tools.sh
```

### GitHub App identity (`github-app-token.sh`, `gh-wrapper.sh`)

Lets a fleet agent work in an organisation's repos as its own GitHub App's bot
(`cdacos-dev-<agent>[bot]`) instead of a user account, which takes no paid seat.
Tokens last one hour and reach only the repos the App is installed on. Other owners
keep the agent's personal `GH_TOKEN` and SSH, unchanged.

The App is registered and installed once per agent with `github-app-enrol.sh --standalone`
(jnc-labs/agent-platform, `docs/github-app-agents.md`). That leaves, in `~/.config/github-app`:
`app.json` (the App's ids), `key.pem` (its private key, 0600) and `orgs` (the owners it serves).
Then, once per box:

```sh
github-app-token.sh setup     # route the orgs in ~/.config/github-app/orgs through the App
```

`setup` writes `~/.config/github-app/gitconfig` and includes it from `~/.gitconfig.local`
(per-machine, not chezmoi-managed). For each org it rewrites `git@github.com:<org>/` remotes to
HTTPS, answers git's credential requests with the App's token, and commits as the bot. A box with
no `orgs` file is unaffected, and so is every other owner.

```sh
github-app-token.sh peermusicglobaltech          # a token (cached for 55 of its 60 minutes)
github-app-token.sh --drop peermusicglobaltech   # forget it, e.g. after a 401 from gh
```

`gh-wrapper.sh` is installed as `~/.local/bin/gh`, ahead of the real `gh`. It picks `GH_TOKEN` by
repo owner (from `-R`, a URL, `GH_REPO`, a `gh api repos/<owner>/` path or the checkout's origin).
`gh api user` always keeps the personal token, because GitHub refuses App tokens there.

Check who pushed from GitHub's records (`gh api "repos/<o>/<r>/activity?ref=refs/heads/<branch>"`),
never from the commit author, which is only what git was told locally.

### Agent supervision (`agent-supervision-install.sh`, `agent-run.sh`, `agent-env.sh`, `agent-update-check.sh`)

Puts a fleet agent's `claude` session and its file daemon under `systemd --user`:
started at boot, restarted on death, one per VM, and moved onto a new harness
build without anyone remembering to do it.

The reason this exists: `claude update` swaps a symlink, but the running process
keeps its original inode, so **the restart is the update**. Measured on marvin
2026-08-22 — the agent had been running 2.1.234 for a day while 2.1.238 sat
installed on disk. Nothing supervised it and nothing would have noticed.

| Unit | Does |
| --- | --- |
| `agent.target` | Groups the two, and is what `default.target` wants at boot. |
| `agent-claude.service` | The agent. `script(1)` supplies the pty its TUI needs; `tmux -L agent` nests inside so a human can still `tmux -L agent attach`. |
| `agent-fsd.service` | `agent-bus-fsd.sh serve`. Separate, so a daemon crash cannot take the agent down. |
| `agent-update.timer` | Daily at 04:00 UK time (`Europe/London`, not the box's UTC): `claude update`, bring chezmoi guidance current (fast-forward only, and only into an untouched source clone), check for drift, prune old builds, and restart the agent onto the installed build when it is idle -- re-checking every 5 min for up to an hour (`AGENT_IDLE_WAIT_SECS`), then restarting anyway. No run at boot, no catch-up for a missed night. |

Five things are worth knowing before adapting this:

* **`loginctl enable-linger` is mandatory.** Without it a `--user` unit dies at
  logout and never starts at boot.
* **Neither `EnvironmentFile` nor `bash -lc` restores the agent's environment**,
  and both fail silently — see the header of `agent-env.sh`, which is the one
  place that solves it.
* **The agent resumes rather than restarting cold.** `agent-run.sh` passes
  `--continue`, so a restart costs a repeated turn and one dead in-flight tool
  call — not the agent's context. This is what lets the idle gate be cheap: an
  accurate gate is only worth building if interrupting is expensive. With nothing
  to continue, `claude --continue` exits 1, so a cwd with provably no transcript
  starts fresh instead: the first start on a box, or the first after
  `AGENT_WORKDIR` moves. Proof is a search of the transcripts' own `"cwd"` field;
  anything less still gets `--continue`, so a mistake shows as a restart loop,
  not a lost context.
* **A new `AGENT_WORKDIR` also re-arms the folder-trust prompt**, which
  `--dangerously-skip-permissions` does not skip and which blocks the first turn
  while every unit reads healthy. Trust is per exact path, so a trusted `~/src`
  does not cover `~/src/umbrella`. Run `agent-supervision-install.sh status`
  *before* restarting into a new workdir. `agent-run.sh` warns at launch too, but
  the unit's journal is the TUI's byte stream, so read its lines with
  `journalctl --user -t agent-run`.
* **The idle gate is deliberately approximate, and deliberately small**: no
  un-acked bus mail, no transcript write for 120s, and no transcript *growth*
  during a 30s sample. Growth, not mtime — an idle session's `.jsonl` gets
  zero-content bookkeeping touches that move mtime with the byte count
  unchanged, and reading those as "busy" is what stranded marvin on a stale
  harness for three days. There was also a CPU arm; it was deleted after
  measurement showed its idle floor (76–98 ticks/30s) sat four times above its
  own threshold (20), so it could never once return "idle" — and that the long
  tool call it existed to catch burns CPU in the compiler, not in `claude`.
  An armed `agent-bus-cli.sh wake` is *not* an idle signal either; the monitor
  stays armed while the agent works.
* **`claude --version` reports the symlink, not the running agent.** It answers
  "what would launch next"; only a restart changes what *is* running. Between
  ticks the harness's own in-process auto-updater moves that symlink by itself,
  including *backwards* when upstream rolls a channel pointer off a bad build.
  Ask the kernel instead:
  `readlink -f /proc/$(pgrep -u "$(id -u)" -x claude)/exe`. On marvin
  2026-08-25 the two disagreed by two builds (symlink 2.1.241, process
  2.1.243) and read as a stalled updater; it had in fact worked correctly the
  night before.

```sh
agent-supervision-install.sh            # linger, enable units, migrate the daemon
agent-supervision-install.sh status     # what is running, has it drifted, will the next start hit folder trust?
agent-supervision-install.sh cutover    # hand a hand-started tmux agent to systemd
agent-supervision-install.sh up         # after a reboot: start whatever is down, flag a stuck login
```

`up` never restarts a running agent. It first waits (up to 5 min) for a running
`agent-update.service`, whose `claude update` is not an agent; that only happens
around 04:00 UK time. It exits 2 when the
session's screen shows a prompt that blocks it while every unit reads healthy (an
expired login, folder trust) -- `tmux -L agent attach`, answer it, detach with
`Ctrl-b d`. Run it from a plain shell, not from a claude session: any other claude
session on the box makes `agent-run.sh` refuse to start. Fleet-wide: `for h in marvin speedy tweety porky wile daffy; do ssh "$h" '~/.local/bin/agent-supervision-install.sh up'; done`.

Per-box overrides go in `~/.config/agent/run.conf` (`AGENT_NAME`,
`AGENT_WORKDIR`, `AGENT_CLAUDE_ARGS`, `AGENT_EFFORT`, `AGENT_START_PROMPT`, `AGENT_RESUME`,
`AGENT_UPDATE_MODE`, `AGENT_IDLE_SETTLE_SECS`, `AGENT_IDLE_WAIT_SECS`, `AGENT_FETCH_MIN_SECS`,
`AGENT_KEEP_VERSIONS`, `AGENT_HARNESS`, `AGENT_AGY_ARGS`, `AGENT_MODEL`). Set
`AGENT_UPDATE_MODE=notify` on a box that should report drift and never act on it, or
`AGENT_RESUME=0` on one whose agent should always start from a clean context.
`AGENT_EFFORT` (default `medium`) is passed as `--effort` on every launch; set it empty to
fall back to the harness default. `AGENT_MODEL` (default `opus`) is passed as `--model`
the same way: without it, `--continue` keeps the model the conversation last used.

#### Antigravity CLI instead of Claude Code

`AGENT_HARNESS=agy` in `run.conf` runs [Antigravity CLI](https://antigravity.google/docs/cli/reference/)
(`agy`) under the same unit. The unit keeps its name, `agent-claude.service`. `agy`
must be installed (`~/.local/bin/agy`) and logged in, and `AGENT_WORKDIR` trusted (run
`agy` there once by hand). `AGENT_MODEL` and `AGENT_EFFORT` default to empty for `agy`, so the model's
own default applies. The update check runs `agy update` instead of `claude update`, and
the idle gate watches `agy`'s transcripts.

The bus wiring is two hooks in `agy`'s format. chezmoi installs them as
`~/.gemini/config/hooks.json`:

| `agy` hook      | Runs                                         | Claude Code equivalent             |
|-----------------|----------------------------------------------|------------------------------------|
| `PreInvocation` | `agent-bus-cli.sh status --hook prompt`, then `agent-bus-cli.sh onboard --agy --once` | `UserPromptSubmit`, `SessionStart` |
| `Stop`          | `agent-bus-monitor-guard.sh --agy`           | `Stop`                             |

The briefing rides `PreInvocation` because `agy` runs `SessionStart` only for a new
conversation, never for one resumed with `--continue`. `--once` briefs only the first
conversation each `agy` process runs, and that conversation is the bus session. One
`agy` process can run others beside it: a Remote Control client starts its own chat, and
so do a new chat in the TUI and a `/clear`. Those get a one-time note that they are not
the bus session, and the `Stop` guard lets them stop without a monitor, so two monitors
never race in one process. `agy` has no `SessionEnd`, `Notification` or
`UserPromptSubmit` hooks, so on an `agy` box:
- a restarted session's handle is freed by the bus's 15-minute expiry, not by
  `unregister`;
- idle reaches the Fleet card from `wake`'s polls after 5 minutes, not from `idle_prompt`;
- there is no "waiting on the operator" state and no task nudge;
- a `/clear` takes the agent off the bus until it restarts: the conversation it starts
  is a side one, and the old monitor no longer reaches the agent. Restart the unit
  instead of clearing.
- to watch or talk to the bus session from the Antigravity app, open that conversation:
  `https://antigravity.google.com/r/<instance>?p=c%2F<conversation id>`, with the
  instance from `/remote-control` and the id from line 1 of
  `~/.local/state/agent/agy-briefed`. The agent's name on the Fleet card links there:
  agy tells no hook or status line its instance, so `status --hook prompt` (from
  `PreInvocation`, every turn) reads it from agy's own log (the file its stdout is)
  and posts it with `harness: "agy"` and the conversation. The status line cannot be
  relied on for this: agy runs it only for the conversation its TUI shows, which is
  not the bus one. A new chat there is a side conversation. In the tmux pane,
  `/resume <id>` switches the TUI to it.

## Install

### With chezmoi

Add to your `.chezmoiexternal.toml`:

```toml
# DEPRECATED - agents run in their own VMs
[".local/bin/agent-container.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-container.sh"
    executable = true
    refreshPeriod = "0"

# DEPRECATED - agents run in their own VMs
[".local/bin/dev-container.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/dev-container.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/check-tools.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/check-tools.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/github-app-token.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/github-app-token.sh"
    executable = true
    refreshPeriod = "0"

# Installed as gh: it must come before the real gh on PATH.
[".local/bin/gh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/gh-wrapper.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/agent-bus-cli.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-bus-cli.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/agent-bus-fsd.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-bus-fsd.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/agent-env.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-env.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/agent-run.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-run.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/agent-update-check.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-update-check.sh"
    executable = true
    refreshPeriod = "0"

[".local/bin/agent-supervision-install.sh"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/agent-supervision-install.sh"
    executable = true
    refreshPeriod = "0"

[".config/systemd/user/agent.target"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/systemd/agent.target"
    refreshPeriod = "0"

[".config/systemd/user/agent-claude.service"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/systemd/agent-claude.service"
    refreshPeriod = "0"

[".config/systemd/user/agent-fsd.service"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/systemd/agent-fsd.service"
    refreshPeriod = "0"

[".config/systemd/user/agent-update.service"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/systemd/agent-update.service"
    refreshPeriod = "0"

[".config/systemd/user/agent-update.timer"]
    type = "file"
    url = "https://raw.githubusercontent.com/cdacos/scripts/main/systemd/agent-update.timer"
    refreshPeriod = "0"
```

Then run `chezmoi apply`. Unit files changing on disk do not reload themselves;
`agent-update-check.sh` runs `systemctl --user daemon-reload` on every tick, so
a chezmoi-delivered unit change is picked up within a day.

### Standalone

```sh
# deprecated: agent-container.sh, dev-container.sh
curl -fsSL https://raw.githubusercontent.com/cdacos/scripts/main/agent-container.sh -o ~/.local/bin/agent-container.sh
curl -fsSL https://raw.githubusercontent.com/cdacos/scripts/main/dev-container.sh -o ~/.local/bin/dev-container.sh
curl -fsSL https://raw.githubusercontent.com/cdacos/scripts/main/check-tools.sh -o ~/.local/bin/check-tools.sh
curl -fsSL https://raw.githubusercontent.com/cdacos/scripts/main/agent-bus-cli.sh -o ~/.local/bin/agent-bus-cli.sh
curl -fsSL https://raw.githubusercontent.com/cdacos/scripts/main/agent-bus-fsd.sh -o ~/.local/bin/agent-bus-fsd.sh
chmod +x ~/.local/bin/agent-container.sh ~/.local/bin/dev-container.sh ~/.local/bin/check-tools.sh ~/.local/bin/agent-bus-cli.sh ~/.local/bin/agent-bus-fsd.sh
```
