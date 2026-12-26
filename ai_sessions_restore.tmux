#!/usr/bin/env bash
# tmux-ai-sessions-restore — TPM entrypoint.
#
# Hooks into tmux-resurrect's save step so AI coding panes (the CLIs in scripts/tools.tsv)
# come back *resumed* on restore. Layout / panes / cwd remain the job of resurrect+continuum.
#
# Load AFTER tmux-resurrect and BEFORE tmux-continuum (this must set @resurrect-processes
# before continuum's backgrounded auto-restore runs, or restore yields bare shells):
#   set -g @plugin 'tmux-plugins/tmux-resurrect'
#   set -g @plugin '<you>/tmux-ai-sessions-restore'
#   set -g @plugin 'tmux-plugins/tmux-continuum'
#
# On first load this also registers the per-tool capture hooks (each CLI's prompt hook) by
# running scripts/install_hooks.sh once — and again when a newer version adds a CLI. Disable that with:
#   set -g @ai-restore-auto-install 'off'   # then run scripts/install_hooks.sh yourself

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helpers.sh
. "$CURRENT_DIR/scripts/helpers.sh"
SAVE_CMD="bash '$CURRENT_DIR/scripts/rewrite_save.sh'"
FAST_CMD=". '$CURRENT_DIR/scripts/fast_restore.sh'"   # sourced: see the script's header

# wire_hook <option> <command>: make <option> run our <command> exactly once, at this path,
# without clobbering anything else the user put there. (<command>: "<run> '<path>/<script>'")
wire_hook() {
	local existing run script
	run="${2%% *}"; script="${2##*/}"; script="${script%\'}"
	existing="$(tmux show-option -gqv "$1" 2>/dev/null)"
	case "$existing" in
		*"$2"*)
			: # already wired to this exact path
			;;
		*"/$script'"*)
			# Wired to a *different* path — e.g. the plugin moved between ~/.tmux/plugins and
			# ~/.config/tmux/plugins. Point that stale segment here.
			tmux set-option -g "$1" "$(printf '%s' "$existing" | sed -E "s#${run/./\\.} '[^']*/${script/./\\.}'#${2}#g")"
			;;
		'')
			tmux set-option -g "$1" "$2"
			;;
		*)
			tmux set-option -g "$1" "$existing ; $2"
			;;
	esac
}

# unwire_hook <option>: drop our rewriter from <option> (any path), keeping the rest.
unwire_hook() {
	local existing rest seg kept=''
	existing="$(tmux show-option -gqv "$1" 2>/dev/null)"
	case "$existing" in *rewrite_save.sh*) ;; *) return ;; esac
	rest="$existing"
	while [ -n "$rest" ]; do
		seg="${rest%% ; *}"
		if [ "$seg" = "$rest" ]; then rest=''; else rest="${rest#* ; }"; fi
		case "$seg" in *rewrite_save.sh*) ;; *) kept="${kept:+$kept ; }$seg" ;; esac
	done
	if [ -n "$kept" ]; then tmux set-option -g "$1" "$kept"; else tmux set-option -gu "$1"; fi
}

# Rewrite the save file in post-save-layout: resurrect runs it right after writing the file
# and *before* repointing `last` at it, so `last` never names a file we haven't rewritten
# (a post-save-all hook runs after the repoint — kill the server in between and restore
# replays stale commands). Only a resurrect too old to have that hook gets post-save-all.
save_script="$(tmux show-option -gqv '@resurrect-save-script-path' 2>/dev/null)"
if [ -f "$save_script" ] && ! grep -q 'post-save-layout' "$save_script" 2>/dev/null; then
	unwire_hook '@resurrect-hook-post-save-layout'
	wire_hook '@resurrect-hook-post-save-all' "$SAVE_CMD"
else
	unwire_hook '@resurrect-hook-post-save-all'   # migrate installs wired by older versions
	wire_hook '@resurrect-hook-post-save-layout' "$SAVE_CMD"
fi

# Start all AI panes at once on restore (the script itself honours @ai-restore-fast 'off').
wire_hook '@resurrect-hook-pre-restore-all' "$FAST_CMD"

# resurrect only re-runs a pane's saved command if it matches @resurrect-processes, so add
# a relaxed (~) match for each enabled tool's binary — without clobbering the user's list.
# Without this, restore brings back the layout but every AI pane is just a bare shell.
procs="$(tmux show-option -gqv '@resurrect-processes' 2>/dev/null)"
add=''
for tool in $(air_enabled_tools); do
	m="$(air_tool_field "$tool" match)" || continue
	case "$procs$add" in *"~$m"*) : ;; *) add="$add ~$m" ;; esac
done
if [ -n "$add" ]; then
	procs="${procs}${add}"
	tmux set-option -g '@resurrect-processes' "${procs# }"
fi

# Tell the other harnessed-ai plugins we use the shared agent hook (Claude Code, Kiro,
# OpenCode), so uninstalling one of them leaves it in place.
tmux set-option -g @agent-hook-provider-sessions-restore "$CURRENT_DIR/scripts/agent-hook.sh"

# Register the capture hooks once (idempotent). Backgrounded so tmux startup never blocks;
# a stamp file keeps it from re-running (and re-spawning kiro-cli) on every tmux start. The
# stamp records the tool list it ran for, so an update that adds a CLI installs its hook too
# (an older, empty stamp counts as "not this list").
auto_install="$(tmux show-option -gqv '@ai-restore-auto-install' 2>/dev/null)"
stamp="$CURRENT_DIR/.hooks_installed"
# "+agent-hook2": Claude, Kiro and OpenCode on the shared agent hook, at its fixed path;
# changing it makes existing installs re-run once.
all_tools="$(air_tools) +agent-hook2"
if [ "$auto_install" != "off" ] && [ "$(cat "$stamp" 2>/dev/null)" != "$all_tools" ]; then
	tmux run-shell -b "bash '$CURRENT_DIR/scripts/install_hooks.sh' >/dev/null 2>&1 && printf '%s' '$all_tools' > '$stamp'"
fi
