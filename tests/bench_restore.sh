#!/usr/bin/env bash
# Benchmark: how long does a restore take, and how long until the last AI pane is started?
#
# Restores a made-up save file of 28 AI panes in 8 windows (plus one `less` pane) with the REAL
# tmux-resurrect and the plugin under test, on a private tmux server with a client attached
# (like a terminal at login). `claude` is a stub that only logs when it was started, so this
# measures the restore itself, not Claude Code.
#
#   bash tests/bench_restore.sh [runs]     default 3 runs (1 with a delay: slow, and barely varies)
#   AIR_PLUGIN_ROOT=<dir>   benchmark another checkout of the plugin
#   AIR_BENCH_FAST=off      set @ai-restore-fast off
#   AIR_BENCH_DELAYS="0 60" extra ms added to every tmux/sed/grep/cut/awk start (60 imitates a
#                           Mac where starting a process is slow, e.g. under security software)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN="$(cd "${AIR_PLUGIN_ROOT:-$ROOT}" && pwd)"
RUNS="${1:-3}"
unset TMUX TMUX_PANE
TMUX_BIN="$(command -v tmux)" || { echo "SKIP: needs tmux"; exit 0; }
CC_BIN="$(command -v cc || command -v gcc)" || { echo "SKIP: needs a C compiler"; exit 0; }
SHELL_BIN="$(command -v zsh || command -v bash)"
RESURRECT=""
for d in "${AIR_RESURRECT_DIR:-}" "$HOME/.config/tmux/plugins/tmux-resurrect" "$HOME/.tmux/plugins/tmux-resurrect"; do
	if [ -n "$d" ] && [ -f "$d/scripts/restore.sh" ]; then RESURRECT="$d"; break; fi
done
[ -n "$RESURRECT" ] || { echo "SKIP: tmux-resurrect not found (set AIR_RESURRECT_DIR)"; exit 0; }

SOCK="air_bench_$$"; OUTER="air_bench_outer_$$"
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/air_bench.XXXXXX")" && pwd -P)"
BIN="$WORK/bin"; SLOW="$WORK/slow"; RDIR="$WORK/resurrect"; HOME_T="$WORK/home"
mkdir -p "$BIN" "$SLOW" "$RDIR" "$HOME_T"
T() { "$TMUX_BIN" -L "$SOCK" "$@"; }
cleanup() {
	T kill-server 2>/dev/null; "$TMUX_BIN" -L "$OUTER" kill-server 2>/dev/null
	rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SOCK" "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$OUTER"
	rm -rf "$WORK"
}
trap cleanup EXIT

# claude: log "time<TAB>pane", then wait like an interactive CLI
cat > "$WORK/claude.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <unistd.h>
int main(void) {
	struct timeval t; gettimeofday(&t, 0);
	FILE *f = fopen(getenv("BENCH_LOG"), "a");
	fprintf(f, "%ld.%06ld\t%s\n", (long)t.tv_sec, (long)t.tv_usec, getenv("TMUX_PANE")); fclose(f);
	pause(); return 0;
}
C
# slow: sleep BENCH_DELAY ms, then become the real command of the same name
cat > "$WORK/slow.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int c, char **v) {
	char k[64], *n = strrchr(v[0], '/'); n = n ? n + 1 : v[0];
	(void)c; usleep(1000 * atoi(getenv("BENCH_DELAY")));
	snprintf(k, sizeof k, "REAL_%s", n); execv(getenv(k), v); return 127;
}
C
"$CC_BIN" -O -o "$BIN/claude" "$WORK/claude.c" && "$CC_BIN" -O -o "$WORK/slowbin" "$WORK/slow.c" || exit 1
for c in tmux sed grep cut awk; do ln "$WORK/slowbin" "$SLOW/$c"; done
for rc in .zshrc .bashrc .bash_profile; do printf 'export PATH="%s:$PATH"\n' "$BIN" > "$HOME_T/$rc"; done

# the save file: the pane counts per window seen in a real workspace
{
	w=0; n=0
	for panes in 4 4 7 4 3 1 3 2; do
		w=$((w+1)); p=1
		while [ $p -le $panes ]; do
			n=$((n+1))
			printf 'pane\twork\t%d\t%d\t:\t%d\tt%d\t:%s\t%d\tzsh\t:claude --resume 00000000-0000-4000-8000-%012d\n' \
				$w $((w==5)) $p $n "$HOME_T" $((p==1)) $n
			p=$((p+1))
		done
	done
	printf 'pane\twork\t9\t0\t:\t1\tlog\t:%s\t1\tless\t:less /etc/hosts\n' "$HOME_T"
	w=1
	while [ $w -le 9 ]; do
		printf 'window\twork\t%d\t:w%d\t%d\t:%s\ttiled\toff\n' $w $w $((w==5)) "$([ $w = 5 ] && echo '*')"
		w=$((w+1))
	done
	printf 'state\twork\t\n'
} > "$RDIR/save.txt"
ln -s save.txt "$RDIR/last"
AI_PANES="$(grep -c 'claude --resume' "$RDIR/save.txt")"

cat > "$WORK/tmux.conf" <<EOC
set -g base-index 1
set -g pane-base-index 1
set -g default-shell '$SHELL_BIN'
set -g @resurrect-dir '$RDIR'
set -g @ai-restore-auto-install 'off'
set -g @ai-restore-fast '${AIR_BENCH_FAST:-on}'
run-shell '$RESURRECT/resurrect.tmux'
run-shell '$PLUGIN/ai_sessions_restore.tmux'
EOC

now() { perl -MTime::HiRes=time -e 'printf "%.6f", time'; }
one_run() { # <delay ms> -> "first last total started"
	local log="$WORK/log" path="$BIN:$(dirname "$TMUX_BIN"):/usr/bin:/bin:/usr/sbin:/sbin" t0 t1 i
	: > "$log"
	env -i HOME="$HOME_T" SHELL="$SHELL_BIN" TERM=xterm-256color LANG=en_US.UTF-8 PATH="$path" \
		BENCH_LOG="$log" BENCH_DELAY="$1" REAL_tmux="$TMUX_BIN" REAL_sed="$(command -v sed)" \
		REAL_grep="$(command -v grep)" REAL_cut="$(command -v cut)" REAL_awk="$(command -v awk)" \
		"$TMUX_BIN" -L "$SOCK" -f "$WORK/tmux.conf" new-session -d -s 0 -x 250 -y 120
	"$TMUX_BIN" -L "$OUTER" -f /dev/null new-session -d -x 250 -y 120 "TMUX= '$TMUX_BIN' -L $SOCK attach"
	i=0; while [ -z "$(T list-clients 2>/dev/null)" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
	sleep 0.5
	[ "$1" = 0 ] || path="$SLOW:$path"
	t0="$(now)"
	T run-shell "PATH='$path' '$RESURRECT/scripts/restore.sh'" >/dev/null 2>&1
	t1="$(now)"
	i=0; while [ "$(wc -l < "$log")" -lt "$AI_PANES" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
	sleep 0.3
	sort -n "$log" | awk -v t0="$t0" -v t1="$t1" 'NR==1 {f=$1} {l=$1; if (!($2 in s)) u++; s[$2]=1}
		END {printf "%.2f %.2f %.2f %d/%d\n", f-t0, l-t0, t1-t0, u, NR}'
	T kill-server; "$TMUX_BIN" -L "$OUTER" kill-server 2>/dev/null; sleep 0.3
}

echo "plugin: $PLUGIN ($(git -C "$PLUGIN" rev-parse --short HEAD 2>/dev/null)), @ai-restore-fast ${AIR_BENCH_FAST:-on}, $AI_PANES AI panes"
for delay in ${AIR_BENCH_DELAYS:-0 60}; do
	echo "+${delay}ms per process start   first AI pane  last AI pane  restore done  panes/launches"
	r=1; runs="$RUNS"; [ "$delay" = 0 ] || runs=1
	while [ $r -le "$runs" ]; do
		one_run "$delay" | awk -v r=$r '{printf "  run %-22d %11ss %12ss %12ss  %s\n", r, $1, $2, $3, $4}'
		r=$((r+1))
	done
done
