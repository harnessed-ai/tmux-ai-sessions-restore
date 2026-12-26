# tmux-ai-sessions-restore

Resume your **AI coding conversations** after a reboot — not just your tmux layout.

[tmux-resurrect](https://github.com/tmux-plugins/tmux-resurrect) +
[tmux-continuum](https://github.com/tmux-plugins/tmux-continuum) bring back your sessions,
windows, panes and working directories. But an AI CLI running in a pane comes back
**cold** — a brand-new, empty conversation. This plugin is the missing layer: it makes your
AI CLIs relaunch **resumed**, in the same pane, where you left off.

| CLI | Restored as | Capture hook (registered for you) | Notes |
| --- | --- | --- | --- |
| **Claude Code** | `claude --resume <id>` | the shared agent hook in `~/.claude/settings.json` | [shared](#claude-code-kiro-and-opencode-the-shared-agent-hook) |
| **Kiro CLI** | `kiro-cli chat --resume-id <id>` | the shared agent hook in your default `~/.kiro/agents/*.json` | [shared](#claude-code-kiro-and-opencode-the-shared-agent-hook) |
| **OpenCode** | `opencode --session <id>` | the shared agent hook's plugin in `~/.config/opencode/plugins/` | [shared](#claude-code-kiro-and-opencode-the-shared-agent-hook); OpenCode has no shell hooks |
| **OpenAI Codex CLI** | `codex resume <id>` | `UserPromptSubmit` in `~/.codex/hooks.json` | **trust it once in `/hooks`** |
| **Gemini CLI** | `gemini --resume <id>` | `BeforeAgent` in `~/.gemini/settings.json` | |

Adding another CLI is one row in [`scripts/tools.tsv`](scripts/tools.tsv) plus its hook
installer — see [Adding another CLI](#adding-another-cli).

![tmux-ai-sessions-restore demo](./demo.gif)

```
reboot ─▶ resurrect/continuum restore panes + cwd ─▶ this plugin relaunches each
          AI pane as `--resume <id>` ─▶ you're back in the same conversation
```

### Start restored sessions with your own flags

By default a restored pane runs plain `claude --resume <id>`. Claude Code brings back the
permission mode the session was in, **except bypass**, which comes back in your default mode.
To have every restored Claude session skip permission prompts, add this to your `tmux.conf`:

```tmux
set -g @ai-restore-claude-command 'claude --dangerously-skip-permissions'
```

Reload tmux, then save once (`prefix + Ctrl-s`): the command is written when tmux saves, so
older saves still have the old one.

- It applies to **every** restored Claude pane, whatever mode it was in before.
- Claude then runs commands without asking. Your organisation can block this mode.
- Any other flags work too, and each CLI has [its own option](#configuration).

## How it works

```mermaid
flowchart TD
    subgraph cap["1 · Capture — live session"]
        direction TB
        a1["You send a prompt<br/>in claude / kiro-cli"] --> a2["the tool's hook fires:<br/>agent-hook.sh (Claude, Kiro) or capture_session.sh"]
        a2 --> a3["stamp pane-options onto the pane:<br/>@agent_session_id · @agent_tool · @agent_pid (shared hook)<br/>or @ai_session_id · @ai_tool · @ai_pid<br/><i>ephemeral — tmux server memory</i>"]
    end
    subgraph sav["2 · Save — continuum, or prefix + Ctrl-s"]
        direction TB
        b1["rewrite_save.sh snapshots panes + processes,<br/>checks each marker's CLI is still running"] --> b2["rewrites field 11 of resurrect's save file<br/>to: claude --resume {id}<br/><i>durable — the only thing we persist</i>"]
    end
    subgraph res["3 · Restore — reboot then continuum, or prefix + Ctrl-r"]
        direction TB
        c1["resurrect replays the saved command<br/>in the pane's cwd"] --> c2["you're back in the same conversation"]
    end
    cap --> sav --> res
```

1. **Capture** — each tool's own prompt hook (Codex `UserPromptSubmit`, Gemini
   `BeforeAgent`, an OpenCode plugin; for Claude Code and Kiro, the
   [shared agent hook](#claude-code-kiro-and-opencode-the-shared-agent-hook)) runs *inside the pane*, so
   it knows `$TMUX_PANE`. On every prompt it
   stamps the live session id onto that pane as tmux pane-options (`@ai_session_id`,
   `@ai_tool`; `@agent_session_id`, `@agent_tool` from the shared hook), plus the pid of the
   CLI process that fired the hook (`@ai_pid` / `@agent_pid`). Capturing on
   a prompt (not session start) means a pane is only marked once its session actually has a
   transcript to resume, and after `/clear` or `/resume` the next prompt re-marks the pane
   with the new conversation. One-shot runs inside the pane (`claude -p`, `--bg`,
   `codex exec`, `opencode run`, `gemini -p`) are ignored. No change to how you launch the tools; nothing is written to disk by us.
2. **Save** — a `@resurrect-hook-post-save-layout` hook takes one snapshot of the panes and
   the process table and, for every pane with an AI CLI anywhere in its process subtree
   (so it sees through shell-integration wrappers like kiro-cli's `kiro-cli-term` or Amazon
   Q's figterm), rewrites that pane's command in resurrect's own save file to a resume
   command (`claude --resume <id>`, `kiro-cli chat --resume-id <id>`, …, per the table above):
   - The id is the pane's marker **if the CLI that stamped it is still running there**. A
     marker left by a CLI that has since exited is ignored.
   - Otherwise it is the id on the running CLI's own command line — a restored pane you
     haven't typed in since still carries `--resume <id>`, so it survives further reboots.
   - A node CLI (Gemini, or Codex's npm shim) is recognised by its script name, so
     `node …/bin/gemini` counts as `gemini`.
   - The command is always the bare launch command plus the id —
     `claude --resume <id>` — never the running CLI's own arguments. Flags like
     `--dangerously-skip-permissions` or `--model …` are *not* carried over (switch mode or
     model inside the session, or put flags you always want in `@ai-restore-claude-command`):
     replaying scraped arguments is what can make a resume fail outright — e.g.
     `--model opus[1m]` unquoted is a zsh glob that aborts the whole line. A first prompt
     given as an argument is never sent again either. With no id, the pane cold-launches.
   - The pane is restored in the CLI's own working directory, which is where its
     conversation belongs (tmux reports a wrapper's directory instead).

   post-save-layout runs *before* resurrect points `last` at the new file, so killing the
   server mid-save can never leave `last` on a file that hasn't been rewritten.
3. **Restore** — that command is typed unchanged into the restored pane, in that directory.
   resurrect would do this one pane at a time, starting about 30 processes per pane first, so
   the plugin types all the AI commands at once (`scripts/fast_restore.sh`, loaded through
   `@resurrect-hook-pre-restore-all`). resurrect still restores everything else, its files are
   not modified, and `@resurrect-processes` still decides what may run. In our benchmark
   (28 AI panes, `bash tests/bench_restore.sh`) the last session started after 1.0s instead of
   3.4s, and after 16s instead of 83s with a 60 ms delay added to each process start.

resurrect only re-runs a pane's saved command if it matches `@resurrect-processes`, so the
plugin also appends a relaxed match (`~claude`, `~kiro-cli`, `~opencode`, `~codex`,
`~gemini`) to that option on load.
Without it, restore brings back your layout but every AI pane is just a bare shell.

Because the id is stamped per-pane, this is correct even with **many AI panes in the same
directory** — where "resume the latest conversation" would collapse them all onto one.

### How the save step decides (per pane)

The save hook walks every live pane and picks one of these outcomes. The argv branch is what
keeps an already-resumed pane resumable across *further* reboots with zero interaction; the
liveness check is what keeps a pane from coming back as an *older* conversation:

```mermaid
flowchart TD
    start["For each live pane<br/>(one tmux + ps snapshot)"] --> q0{"an AI CLI running<br/>in the pane's subtree?"}
    q0 -->|"no (shell, editor, …)"| skip["leave the pane alone"]
    q0 -->|yes| q1{"marker whose pid<br/>is that running CLI?"}
    q1 -->|yes| build["resume that id"]
    q1 -->|"no (none yet, or left by<br/>a CLI that has exited)"| q3{"--resume &lt;id&gt; on the<br/>CLI's command line?"}
    q3 -->|"yes (restored, not re-prompted)"| build
    q3 -->|no| cold["cold launch<br/>(no id)"]
    build --> write["rewrite the pane's line in resurrect's save file:<br/>bare launch command (+ id), CLI's own cwd"]
    cold --> write
```

The same pass also undoes two tmux-resurrect save bugs that otherwise start the wrong thing
on restore: a pane with an empty title (Claude clears it on exit) gets its fields shifted by
one — restoring it in the wrong directory with some unrelated process's command — and
resurrect's ppid lookup can attach other panes' commands (including `claude --resume …`) to a
pane. Shifted lines are repaired, stray lines dropped, and an AI command recorded for a pane
that runs no AI CLI is cleared.

## Requirements

This is an **add-on layer — it does nothing on its own.** It rewrites entries in
tmux-resurrect's save file, so you need:

- [tmux-resurrect](https://github.com/tmux-plugins/tmux-resurrect) — **required** (owns the
  save file this plugin rewrites, and replays the resume command on restore)
- [tmux-continuum](https://github.com/tmux-plugins/tmux-continuum) — **required for the
  automatic reboot→restore experience**; without it you save/restore by hand with
  `prefix + Ctrl-s` / `prefix + Ctrl-r`
- tmux ≥ 3.0 (pane-level user options)
- `jq`
- at least one supported CLI on your `PATH` (`claude`, `kiro-cli`, `opencode`, `codex`, `gemini`)

## Install (TPM)

```sh
curl -fsSL https://raw.githubusercontent.com/harnessed-ai/tmux-ai-sessions-restore/main/install.sh | bash
```

Or if you already have the repo cloned locally:

```sh
bash ~/path/to/tmux-ai-sessions-restore/install.sh
```

**TPM users** — inside tmux press **`prefix + I`** and you're done. TPM installs the plugin and registers the capture hooks for every supported CLI you have installed. (Codex: then trust the hook once in `codex` → `/hooks`.)

**To update,** press `prefix + U` in tmux and enter `tmux-ai-sessions-restore`.

**Non-TPM / run-shell users** — source your config, then register the hooks manually:

```sh
tmux source ~/.config/tmux/tmux.conf   # or ~/.tmux.conf
# resolve wherever the plugin landed, then register the hooks:
DIR="$HOME/.tmux/plugins/tmux-ai-sessions-restore"
[ -d "$DIR" ] || DIR="$HOME/.config/tmux/plugins/tmux-ai-sessions-restore"
bash "$DIR/scripts/install_hooks.sh"
```

> **Where the plugin lives:** TPM installs into `~/.tmux/plugins/` when your config is
> `~/.tmux.conf`, but into `~/.config/tmux/plugins/` when your config is
> `~/.config/tmux/tmux.conf` (XDG). The snippet above resolves either. TPM users don't
> normally need this — the plugin registers the hooks itself on first load.

<details>
<summary>Manual install</summary>

Add to `~/.tmux.conf`. **Order matters: load this after resurrect but _before_ continuum** —
it must set `@resurrect-processes` before continuum starts its (backgrounded) auto-restore,
otherwise restore brings back your layout with bare shells.

```tmux
set -g @continuum-restore 'on'
set -g @plugin 'tmux-plugins/tmux-resurrect'
set -g @plugin 'harnessed-ai/tmux-ai-sessions-restore'
set -g @plugin 'tmux-plugins/tmux-continuum'

run '~/.tmux/plugins/tpm/tpm'
```

Then `prefix + I` to install.

</details>

### What this writes outside tmux (and how to opt out)

Unlike resurrect (which is pure tmux), this plugin needs a hook **inside each AI tool** to
learn a pane's session id. On first load it registers them for you (idempotent):

- `~/.claude/settings.json` — the shared agent hook, one entry per lifecycle event (see below)
- your default Kiro agent `~/.kiro/agents/kiro_default.json` — the shared agent hook
  (the agent is materialised from the built-in default if you don't already have one on disk)
- `~/.config/opencode/plugins/harnessed-ai-agent-hook.js` — OpenCode has no shell hooks, so
  the shared agent hook's small plugin translates its events (your prompt, permission
  prompts, turn end…); subagent sessions are skipped
- `~/.codex/hooks.json` (or `$CODEX_HOME/hooks.json`) — a `UserPromptSubmit` hook. **Codex
  skips a new hook until you trust it:** start `codex`, open `/hooks` and approve it once
  (again if the plugin later moves to another path). Until then Codex panes come back cold.
  This plugin keeps its own Codex hook even when a sibling plugin has also registered the
  shared agent hook for Codex, so resuming never depends on an approval you haven't given.
  **Codex's shared background server:** Codex (0.169+) normally runs sessions inside one
  shared server that also runs the hooks, so a hook can't tell which pane it belongs to.
  This plugin's own Codex hook then records nothing (rather than marking the wrong pane);
  the shared agent hook, if installed, finds the pane by the session's folder, and a
  Codex pane you haven't prompted since a restore still resumes from its command line.
  For exact capture, run Codex in the pane itself: `alias codex='codex --no-daemon'`.
- `~/.gemini/settings.json` (home is `$GEMINI_CLI_HOME` when set) — a `BeforeAgent` hook
  (it prints `{}`, since Gemini reads a hook's stdout as JSON)

A CLI that isn't installed is skipped; when a later version of the plugin adds a CLI, its
hook is registered on the next tmux start.

#### Claude Code, Kiro and OpenCode: the shared agent hook

Claude Code, Kiro and OpenCode report through `agent-hook.sh`, a hook shared by the
harnessed-ai tmux plugins: each one that uses it ships an identical copy. It writes
`@agent_*` pane options (state, name, session id, pid…), and this plugin reads
`@agent_session_id`, which is recorded on your first prompt (or at once for a resumed
session), so a pane is still only marked once there is a conversation to resume. With
several such plugins installed, each agent event runs **one** hook instead of one per
plugin:

- it is installed at one fixed path (`${XDG_DATA_HOME:-~/.local/share}/harnessed-ai/agent-hook.sh`)
  that every CLI's config points at, and only ever replaced by a newer version;
- each loaded plugin advertises itself in `@agent-hook-provider-<plugin>`, so
  uninstalling one leaves the hook in place while another still uses it; the last one
  out removes it;
- an up-to-date config is left untouched, so reloading tmux doesn't rewrite it.

Upgrading from an older version: the first tmux start after the update re-runs the
installer once, replacing the old `capture_session.sh` entries for Claude and Kiro and
the old OpenCode capture plugin.
Panes captured before the switch keep working: when a pane has no shared session id,
its older `@ai_*` marker is used. `bash scripts/install_hooks.sh --check` (also
part of `scripts/diagnose.sh`) shows what is registered where.

Each hook only stamps a tmux pane-option and does nothing else. To manage it yourself
instead of letting the plugin do it:

```sh
set -g @ai-restore-auto-install 'off'   # in tmux.conf: disable auto-install on load
# DIR resolves to wherever the plugin was installed (see note above):
DIR="$HOME/.tmux/plugins/tmux-ai-sessions-restore"
[ -d "$DIR" ] || DIR="$HOME/.config/tmux/plugins/tmux-ai-sessions-restore"
bash "$DIR/scripts/install_hooks.sh"     # register the hooks manually
bash "$DIR/scripts/uninstall_hooks.sh"   # remove them anytime
```

> Already-running AI sessions are picked up the **next time you send a prompt** in them;
> sessions that were never captured fall back to a normal cold launch.

## Configuration

| Option | Default | Description |
| --- | --- | --- |
| `@ai-restore-enabled-tools` | every tool in `scripts/tools.tsv` | Which tools to restore (space-separated tool names). |
| `@ai-restore-claude-command` | `claude` | Launch command every restored Claude pane starts with (`<command> --resume <id>`). The running CLI's own flags are not carried over, so put any you always want here, e.g. `claude --dangerously-skip-permissions`. |
| `@ai-restore-kiro-command` | `kiro-cli chat` | Launch command for Kiro, likewise (`<command> --resume-id <id>`). |
| `@ai-restore-opencode-command` | `opencode` | Launch command for OpenCode (`<command> --session <id>`). |
| `@ai-restore-codex-command` | `codex` | Launch command for Codex (`<command> resume <id>`). |
| `@ai-restore-gemini-command` | `gemini` | Launch command for Gemini (`<command> --resume <id>`). |
| `@ai-restore-cold-fallback` | `off` | `on` appends `\|\| <cold launch>`, so an expired/invalid id starts a new, empty session instead of erroring. Off by default: a failed resume leaves Claude's error at a shell prompt rather than an empty session you might mistake for the real one. |
| `@ai-restore-fast` | `on` | Start all AI panes at once on restore. `off` leaves them to resurrect, one after the other: slower, but with less load at once. |
| `@ai-restore-auto-install` | `on` | Auto-register capture hooks on plugin load. |

Example:

```tmux
set -g @ai-restore-enabled-tools 'claude'
set -g @ai-restore-cold-fallback 'on'   # opt in to the cold-launch fallback
```

## Verify it works

```sh
# 1. start an AI CLI in a pane and chat a little
claude            # or: kiro-cli chat / opencode / codex / gemini

# 2. in another pane, confirm the live session was captured onto the pane
tmux show -p -t <that-pane> -v @agent_session_id   # Claude / Kiro: prints the session id
tmux show -p -t <that-pane> -v @ai_session_id      # OpenCode / Codex / Gemini

# 3. save, then check resurrect baked in a resume command
tmux run-shell ~/.tmux/plugins/tmux-resurrect/scripts/save.sh
grep -E -- '--resume|--session| resume ' ~/.local/share/tmux/resurrect/last    # older resurrect: ~/.tmux/resurrect/last

# 4. kill the server and restore
tmux kill-server
tmux                     # continuum auto-restores, or: prefix + Ctrl-r
```

The AI pane should reopen already in your prior conversation.

To check a long-running workspace without touching anything, run the read-only diagnostic
from inside tmux. It reports the hook wiring, whether continuum is really auto-saving in this
server, how old the save a restore would use is, and pane by pane what that save would bring
back versus what a save now would write:

```sh
bash ~/.config/tmux/plugins/tmux-ai-sessions-restore/scripts/diagnose.sh   # or ~/.tmux/plugins/…
```

## Why this rides resurrect's storage

```mermaid
flowchart TB
    subgraph cfg["Config · disk · written once at install"]
        c1["~/.claude/settings.json<br/>shared agent hook"]
        c2["~/.kiro/agents/&lt;default&gt;.json<br/>shared agent hook"]
        c3["~/.codex/hooks.json · ~/.gemini/settings.json<br/>~/.config/opencode/plugins/…js"]
    end
    subgraph eph["Ephemeral · tmux server memory · gone when the pane closes"]
        e1["pane-options:<br/>@agent_session_id / @ai_session_id<br/>@agent_tool / @ai_tool<br/>@agent_pid / @ai_pid"]
    end
    subgraph dur["Durable · disk · the ONLY thing we persist"]
        d1["resurrect save file 'last'<br/>field 11 = restore command<br/>claude --resume &lt;id&gt;"]
    end
    subgraph ext["The AI tool's own storage · not ours"]
        x1["conversation transcript,<br/>keyed by session id"]
    end
    cfg -->|"hook fires on each prompt,<br/>stamps the pane"| eph
    eph -->|"save step reads markers,<br/>rewrites the command"| dur
    dur -->|"restore replays the command;<br/>the CLI loads the transcript"| ext
```

The plugin adds **no storage of its own**. During a session the mapping lives only as
ephemeral tmux pane-options (in the server's memory, gone when the pane closes). The only
durable artifact is the resume command written into **resurrect's existing save file**
(field 11, the per-pane "restored command"). resurrect replays it on restore *if* the
command matches `@resurrect-processes` — which is why the plugin adds `~claude`, `~kiro-cli`, …
to that option. After a restore the next prompt re-stamps the pane, so the mapping
regenerates every cycle and never needs to survive a reboot itself.

## Limitations

- A **brand-new** session is captured once you've **sent at least one prompt** in it after
  the hooks were installed; before that it has no transcript to resume and cold-starts.
- Switching conversations inside a running CLI (`/clear`, `/resume`) is picked up on the
  **next prompt** there; a save taken before that still names the previous conversation.
- Arguments are recovered from `ps`, which loses quoting: an option value containing spaces
  (`--append-system-prompt "be terse"`) is not restored intact (resurrect has the same limit).
- Kiro's `--no-interactive` mode does not fire the prompt hook; interactive `kiro-cli chat`
  (the normal usage) does.
- After a restore, a resumed pane's marker is empty until its next prompt — but the save
  step **recovers the session id from the resumed CLI's own `--resume <id>` arguments**, so
  an already-resumed pane stays resumable across further reboots *even with zero interaction
  since restore*. (Only a genuinely cold-started or never-used session lacks an id to
  recover.) So continuum recording "current reality" no longer downgrades untouched panes.
- A pane whose only AI process is a one-shot or server run (`claude -p …`, `opencode run …`,
  `opencode serve`) restores as a plain shell: there is no interactive session to resume.
- `opencode attach <url>` panes aren't resumed: the session lives in the server they attach to.
- Not handled: remote/SSH tmux, nested tmux.

## Troubleshooting

**Restore brings back your layout but every pane is a bare shell, and nothing seems
loaded.** Your terminal probably starts tmux with a minimal `PATH` that doesn't include
your tmux/CLI install dir (common with **Ghostty/iTerm launched via launchd + Homebrew**,
where `PATH` is just `/usr/bin:/bin:…`). tmux's `run-shell` plugin loaders then can't find
the `tmux` binary and fail silently, so resurrect/continuum/this plugin never load. Fix it
by giving the tmux server a real `PATH` *before* the plugin `run-shell` lines:

```tmux
set-environment -g PATH "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin"
```

(or launch tmux through a login shell, e.g. Ghostty `command = /bin/zsh -lc "exec tmux new-session -A -s main"`).
Verify with: `tmux run-shell 'command -v tmux'` — it must print a path, not nothing.

**Assistant runs behind a shell-integration wrapper** (e.g. kiro-cli / Amazon Q's
`*-term` pty). The plugin detects the assistant via the pane's process *subtree*, so this
works — but if you see panes that should be assistants restore cold, confirm the assistant
is a descendant of the tmux pane's process (`#{pane_pid}`), not a detached terminal.

**Restored sessions stop at "Trust this folder?".** That is Claude Code's own question, and
`--dangerously-skip-permissions` doesn't skip it. It normally asks once per folder or git repo
and remembers your answer. The exception is your home folder: there it asks on every launch and
no setting changes that, so start those sessions in a project folder instead. This plugin never
answers it for you.

**A restore brings back an old layout / old conversations everywhere.** Check that
continuum is actually saving: `scripts/diagnose.sh` warns if it isn't. continuum only turns
auto-save on when it sees no *other* tmux server while this one starts — several terminal
windows or tabs each launching tmux at login can trip that check — and then it stays off
for the whole life of that server, so `last` keeps pointing at whatever an earlier server
saved. Restart tmux from a single terminal, or save by hand (`prefix + Ctrl-s`) before
killing the server.

## Adding another CLI

Everything the save/restore path knows about a CLI is one row of
[`scripts/tools.tsv`](scripts/tools.tsv): the process-name pattern, the launch command, the
resume syntax (`--resume {id}`), where a session id appears on a running CLI's command line,
the id format, the word `@resurrect-processes` matches, and which flags mark a one-shot run.
`plan.awk`, `rewrite.awk`, the TPM entrypoint and `capture_session.sh` all read it; nothing else
names a tool. Capture is the one inherently per-tool part: add an `install_<tool>` /
`check_<tool>` pair to `scripts/install_hooks.sh` and an `uninstall_<tool>` to
`scripts/uninstall_hooks.sh` that register a prompt hook running
`capture_session.sh <tool>` with `{"session_id": …, "cwd": …}` on stdin. The tool picks up
`@ai-restore-<tool>-command` automatically, and existing installs register its hook on the
next tmux start.

## Tests

```sh
bash tests/plan_test.sh        # per-pane decisions (stubbed ps / tmux input)
bash tests/rewrite_test.sh     # save-file rewrite + resurrect bug repairs
bash tests/entrypoint_test.sh  # hook wiring and migration (private tmux server)
bash tests/roundtrip_test.sh   # rewrite_save.sh on real panes (private tmux server)
bash tests/agent_hook_test.sh  # Claude/Kiro on the shared hook: install, resume, uninstall
bash tests/fast_restore_test.sh  # starting all AI panes at once, and what must stay resurrect's
bash tests/bench_restore.sh    # how long a restore takes (AIR_BENCH_FAST=off to compare)
bash tests/adversarial_restore_test.sh   # full save → kill-server → restore, twice
```

The adversarial test drives 40 panes through the real tmux-resurrect save/restore with fake
`claude` / `kiro-cli` / `opencode` / `codex` / `gemini` binaries (Gemini through a fake `node`,
relaunching itself like the real one; it needs a C compiler and tmux-resurrect). Every test uses
its own `tmux -L` server and scratch directories — but don't restart your real tmux server
while one runs, or continuum will see the test server and leave auto-save off.

## Uninstall

```sh
# resolve wherever the plugin landed, then remove the capture hooks (all CLIs, or name some):
DIR="$HOME/.tmux/plugins/tmux-ai-sessions-restore"
[ -d "$DIR" ] || DIR="$HOME/.config/tmux/plugins/tmux-ai-sessions-restore"
bash "$DIR/scripts/uninstall_hooks.sh"
```

Then remove the `@plugin` line and restart tmux to drop the resurrect save and restore hooks.
