#!/usr/bin/env bash
# fast_restore.sh against the real tmux-resurrect, on private tmux servers with a fake
# `claude` that logs how it was started: every AI pane gets its command exactly once and
# exactly as saved, everything else is still resurrect's job, and the user's settings
# (@resurrect-processes, strategies, @ai-restore-fast) keep deciding what runs.
set -u
unset TMUX TMUX_PANE
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMUX_BIN="$(command -v tmux)" || { echo "SKIP: needs tmux"; exit 0; }
RESURRECT=""
for d in "${AIR_RESURRECT_DIR:-}" "$HOME/.config/tmux/plugins/tmux-resurrect" "$HOME/.tmux/plugins/tmux-resurrect"; do
	if [ -n "$d" ] && [ -f "$d/scripts/restore.sh" ]; then RESURRECT="$d"; break; fi
done
[ -n "$RESURRECT" ] || { echo "SKIP: tmux-resurrect not found (set AIR_RESURRECT_DIR)"; exit 0; }

SOCK="air_fast_$$"
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/air_fast.XXXXXX")" && pwd -P)"
BIN="$WORK/bin"; RDIR="$WORK/resurrect"; HOME_T="$WORK/home"; LOG="$WORK/log"
mkdir -p "$BIN" "$RDIR" "$HOME_T"
T() { "$TMUX_BIN" -L "$SOCK" "$@"; }
cleanup() { T kill-server 2>/dev/null; rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SOCK"; rm -rf "$WORK"; }
trap cleanup EXIT

for c in claude codex; do
	printf '#!/bin/sh\necho "$(tmux display -p -t $TMUX_PANE "#S:#I.#P") %s $*" >> "%s"\nexec sleep 1000\n' "$c" "$LOG" > "$BIN/$c"
	chmod +x "$BIN/$c"
done

# Login shells run /etc/profile (macOS path_helper), which puts system dirs first again; a real
# CLI must never run here, so put the fakes back in front and check that it worked.
printf 'export PATH="%s:$PATH"\n' "$BIN" > "$HOME_T/.profile"
got="$(env -i HOME="$HOME_T" PATH=/usr/bin:/bin /bin/sh -lc 'command -v claude; command -v codex')"
[ "$got" = "$(printf '%s\n%s' "$BIN/claude" "$BIN/codex")" ] ||
	{ echo "ABORT: a pane's shell would run a real CLI: $got"; exit 1; }

fail=0
assert() {
	if [ "$2" -eq 0 ]; then printf '  ok   %s\n' "$1"; return; fi
	fail=1; printf '  FAIL %s\n' "$1"; sed 's/^/         started: /' "$LOG"
	[ ! -s "$WORK/typed" ] || sed 's/^/         typed by resurrect: /' "$WORK/typed"
}

pane() { printf 'pane\t%s\t%s\t1\t:*\t%s\tt\t:%s\t1\tzsh\t:%s\n' "$1" "$2" "$3" "$HOME_T" "$4"; }
restore() { # <resurrect dir> [tmux option lines on stdin]  — save file: $RDIR/last
	T kill-server 2>/dev/null; : > "$LOG"
	{
		echo "set -g base-index 1"; echo "set -g pane-base-index 1"; echo "set -g default-shell /bin/sh"
		echo "set -g @resurrect-dir '$RDIR'"; echo "set -g @ai-restore-auto-install off"
		cat
		echo "run-shell '$1/resurrect.tmux'"; echo "run-shell '$ROOT/ai_sessions_restore.tmux'"
	} > "$WORK/conf"
	env -i HOME="$HOME_T" SHELL=/bin/sh TERM=xterm-256color LANG=en_US.UTF-8 \
		PATH="$BIN:$(dirname "$TMUX_BIN"):/usr/bin:/bin:/usr/sbin:/sbin" \
		"$TMUX_BIN" -L "$SOCK" -f "$WORK/conf" new-session -d -s boot -x 250 -y 200
	[ -z "${BEFORE:-}" ] || eval "$BEFORE"
	T run-shell "${SH:-bash} '$1/scripts/restore.sh'" > "$WORK/out" 2>&1
	sleep "${SETTLE:-1.5}"
}
started() { sort "$LOG"; }

mixed() {
	pane a 1 1 "claude --resume id-1"
	pane a 1 2 "less /etc/hosts"
	pane a 2 1 "codex resume id-2"
	pane "b c" 1 1 "claude --resume id-3 || claude"
	pane "b c" 1 2 ""
	pane "b c" 1 3 "make claude-docs"   # resurrect's loose ~claude match types this too
	printf 'state\ta\t\n'
}
WANT="$(printf 'a:1.1 claude --resume id-1\na:2.1 codex resume id-2\nb c:1.1 claude --resume id-3')"
less_runs() { [ "$(T display -p -t a:1.2 '#{pane_current_command}')" = less ]; }

echo "1. mixed panes, on this bash and macOS's /bin/bash"
mixed > "$RDIR/last"
for SH in bash /bin/bash; do
	restore "$RESURRECT" < /dev/null
	[ "$(started)" = "$WANT" ]; assert "$SH: every AI pane started once, as saved" $?
	less_runs; assert "$SH: less still restored by resurrect" $?
	grep -v '^$' "$WORK/out" | grep -qiE 'fast_restore|unbound|syntax|not found'; [ $? -ne 0 ]; assert "$SH: no script errors" $?
done
SH=bash

echo "2. the fast path is really the one that ran"
spy="$WORK/spy"; cp -R "$RESURRECT" "$spy"
# resurrect's per-pane typing leaves a trace; everything else is untouched
perl -pi -e 's/^(\t\ttmux send-keys -t .*)$/$1\n\t\techo "\$command" >> "\$SPY"/' "$spy/scripts/process_restore_helpers.sh"
grep -q SPY "$spy/scripts/process_restore_helpers.sh"; assert "spy installed" $?
echo "set-environment -g SPY '$WORK/typed'" > "$WORK/spyconf"
: > "$WORK/typed"; restore "$spy" < "$WORK/spyconf"
[ "$(cat "$WORK/typed")" = "$(printf 'less /etc/hosts\nmake claude-docs')" ]; assert "resurrect typed only the non-AI commands" $?
: > "$WORK/typed"; { cat "$WORK/spyconf"; echo "set -g @ai-restore-fast off"; } | restore "$spy"
[ "$(started)" = "$WANT" ] && [ "$(wc -l < "$WORK/typed" | tr -d ' ')" = 5 ]
assert "@ai-restore-fast off: resurrect types all of them, same result" $?

echo "3. a resurrect that lacks a function we rely on: normal restore"
perl -pi -e 's/\bis_line_type\b/line_is_type/g' "$spy/scripts/restore.sh"
: > "$WORK/typed"; restore "$spy" < "$WORK/spyconf"
[ "$(started)" = "$WANT" ] && [ "$(wc -l < "$WORK/typed" | tr -d ' ')" = 5 ]; assert "fell back" $?

rm -f "$WORK/typed"
echo "4. panes that existed before the restore are left alone"
BEFORE='T new-session -d -s a -x 250 -y 200' restore "$RESURRECT" < /dev/null
[ "$(started)" = "$(printf '%s' "$WANT" | grep -v '^a:1\.1')" ]; assert "nothing typed into the existing pane" $?

echo "5. the user's resurrect settings still decide"
# the plugin itself appends its matches to the option, so set it back after loading
BEFORE="T set -g @resurrect-processes false" restore "$RESURRECT" < /dev/null
[ -z "$(started)" ]; assert "@resurrect-processes false: nothing started" $?
BEFORE="T set -g @resurrect-processes '~codex'" restore "$RESURRECT" < /dev/null
[ "$(started)" = "a:2.1 codex resume id-2" ]; assert "only what is on the list" $?
BEFORE="T set -g @resurrect-processes '\"~claude->claude --inline\"'" restore "$RESURRECT" < /dev/null
[ "$(started)" = "$(printf 'a:1.1 claude --inline\nb c:1.1 claude --inline\nb c:1.3 claude --inline')" ]; assert "inline strategy applied by resurrect" $?
BEFORE="T set -g @resurrect-processes ':all:'" restore "$RESURRECT" < /dev/null
[ "$(started)" = "$WANT" ]; assert ":all: works" $?
printf 'set -g @ai-restore-enabled-tools "claude"\n' | restore "$RESURRECT"
[ "$(started)" = "$(printf '%s' "$WANT" | grep -v codex)" ]; assert "a disabled tool is not started" $?

echo "6. flags and shell characters arrive as saved"
{ pane a 1 1 "claude --dangerously-skip-permissions --resume id-1"; pane a 1 2 "claude 'x;y' \"\$HOME\" ';' '#{pane_id}' ;"
  printf 'state\ta\t\n'; } > "$RDIR/last"
restore "$RESURRECT" < /dev/null
[ "$(started)" = "$(printf 'a:1.1 claude --dangerously-skip-permissions --resume id-1\na:1.2 claude x;y %s ; #{pane_id}' "$HOME_T")" ]
assert "intact" $?

echo "7. more panes than fit in one tmux call"
{ s=1; while [ $s -le 7 ]; do for p in 1 2 3 4 5 6 7 8 9 10; do pane "s$s" 1 $p "claude --resume id-$s-$p"; done; s=$((s+1)); done
  printf 'state\ts1\t\n'; } > "$RDIR/last"
SETTLE=4 restore "$RESURRECT" < /dev/null
[ "$(sort -u "$LOG" | wc -l | tr -d ' ')" = 70 ] && [ "$(wc -l < "$LOG" | tr -d ' ')" = 70 ]; assert "70 panes, each started once" $?

if [ "$fail" -eq 0 ]; then echo "PASS"; else echo "FAILURES"; exit 1; fi
