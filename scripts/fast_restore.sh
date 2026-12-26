# shellcheck shell=bash
# fast_restore.sh — start every AI pane at once on restore, instead of one after the other.
#
# Wired into tmux-resurrect as @resurrect-hook-pre-restore-all. resurrect evals its hooks in
# the shell that runs restore.sh, so this file is *sourced* there and swaps a few of its
# functions for that one restore; resurrect's own files are never touched.
#
# Why: for each pane, resurrect starts ~30 processes (tmux, sed, cut, grep) before it types
# the pane's command, and later greps the save file line by line. Where starting a process is
# slow, that adds up to seconds per pane. Here the save file is read once and all the resume
# commands go out in one tmux call (per 30 panes); each command is typed exactly as resurrect
# would type it. Anything that isn't an AI pane is left to resurrect.
#
# If resurrect doesn't have the functions we expect, or @ai-restore-fast is off, nothing is
# changed and the normal restore runs. Must work in bash 3.2 (macOS).

air_fast_install() {
	local f def
	for f in is_line_type remove_first_char pane_exists window_exists restore_all_pane_processes \
		restore_pane_process restore_pane_processes_enabled is_pane_registered_as_existing \
		_restore_list _restore_all_processes _strategy_exists last_resurrect_file; do
		declare -F "$f" >/dev/null || return 0
	done
	[ "$(tmux show-option -gqv '@ai-restore-fast' 2>/dev/null)" != "off" ] || return 0
	declare -F air_orig_restore_pane_process >/dev/null && return 0

	for f in restore_all_pane_processes restore_pane_process; do
		def="$(declare -f "$f")"
		eval "air_orig_$def"
	done

	# --- the same results as resurrect's versions, without starting grep / cut
	is_line_type() { case "$2" in "$1"*) return 0 ;; esac; return 1; }
	remove_first_char() { printf '%s\n' "${1#?}"; }
	pane_exists() {
		local all; all="$(tmux list-panes -t "$1:$2" -F '#{pane_index}' 2>/dev/null)"
		case $'\n'"$all"$'\n' in *$'\n'"$3"$'\n'*) return 0 ;; esac; return 1
	}
	window_exists() {
		local all; all="$(tmux list-windows -t "$1" -F '#{window_index}' 2>/dev/null)"
		case $'\n'"$all"$'\n' in *$'\n'"$2"$'\n'*) return 0 ;; esac; return 1
	}

	restore_all_pane_processes() {
		if restore_pane_processes_enabled; then air_launch_all; fi
		air_orig_restore_all_pane_processes
	}
	restore_pane_process() { # <command> <session> <window> <pane> <dir>
		case "$AIR_LAUNCHED" in *$'\n'"$2:$3.$4"$'\n'*) return 0 ;; esac
		air_orig_restore_pane_process "$@"
	}
}

AIR_LAUNCHED=$'\n'   # "session:window.pane" of every pane we started, one per line

# air_on_restore_list <command> -> 0 if resurrect would type <command> as it is: it matches
# @resurrect-processes, and no inline strategy ("claude->something else") rewrites it.
air_on_restore_list() {
	local proc match ok=1
	[ "$AIR_RESTORE_ALL" = 1 ] && ok=0
	for proc in ${AIR_PROCS[@]+"${AIR_PROCS[@]}"}; do
		match="${proc%%->*}"
		case "$match" in
			'~'*) match="${match#?}"; [[ "$1" =~ ($match) ]] || continue ;;
			*)    [[ "$1" =~ (^${match} ) ]] || [[ "$1" =~ (^${match}$) ]] || continue ;;
		esac
		case "$proc" in *'->'*) return 1 ;; esac
		ok=0
	done
	return $ok
}

# air_launch_all: type the saved command into every restored AI pane.
air_launch_all() {
	local here enabled words re panes session window pane cmd key id rest prog
	local plain=' ' n=0 bytes=0 args sent=''
	here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
	enabled="$(tmux show-option -gqv '@ai-restore-enabled-tools' 2>/dev/null)"
	words="$(awk -F'\t' -v on=" $enabled " '!/^[ \t]*(#|$)/ && NF >= 9 && (on ~ /^ *$/ || index(on, " " $1 " ")) {
		printf "%s%s", (n++ ? "|" : ""), $8 }' "$here/tools.tsv")"
	[ -n "$words" ] || return 0
	re="(^|[ /])($words)( |\$)"

	AIR_RESTORE_ALL=0; _restore_all_processes && AIR_RESTORE_ALL=1
	eval "AIR_PROCS=( $(_restore_list) )"
	panes=$'\n'"$(tmux list-panes -a -F $'#{session_name}:#{window_index}.#{pane_index}\t#{pane_id}')"$'\n'

	args=()
	while IFS=$'\t' read -r session window pane cmd; do
		cmd="${cmd#?}"
		[[ "$cmd" =~ $re ]] || continue
		is_pane_registered_as_existing "$session" "$window" "$pane" && continue
		key="$session:$window.$pane"
		case "$panes" in *$'\n'"$key"$'\t'*) ;; *) continue ;; esac
		air_on_restore_list "$cmd" || continue
		# a restore strategy set for this program (@resurrect-strategy-<program>): resurrect's job
		prog="${cmd%% *}"
		case "$plain" in *" $prog "*) ;; *) _strategy_exists "$cmd" && continue; plain="$plain$prog " ;; esac

		rest="${panes#*$'\n'"$key"$'\t'}"; id="${rest%%$'\n'*}"
		case "$cmd" in *';') cmd="${cmd%;}\\;" ;; esac   # a trailing ; would end the tmux command
		# tmux drops the rest of a call when one command fails (a pane that just died), so each
		# pane reports back; whatever wasn't reached is left to resurrect
		args+=(send-keys -t "$id" "$cmd" C-m ';' display-message -p -t "$id" '#{session_name}:#{window_index}.#{pane_index}' ';')
		n=$((n + 1)); bytes=$((bytes + ${#cmd} + 100))
		if [ $n -ge 30 ] || [ $bytes -gt 6000 ]; then   # tmux refuses calls over 16 KB
			sent="$(tmux "${args[@]}" 2>/dev/null)"; AIR_LAUNCHED="$AIR_LAUNCHED$sent"$'\n'
			args=(); n=0; bytes=0
		fi
	done < <(awk -F'\t' -v OFS='\t' '/^pane/ && $11 !~ /^:$/ { print $2, $3, $6, $11 }' "$(last_resurrect_file)")
	if [ $n -gt 0 ]; then
		sent="$(tmux "${args[@]}" 2>/dev/null)"; AIR_LAUNCHED="$AIR_LAUNCHED$sent"$'\n'
	fi
}

air_fast_install
