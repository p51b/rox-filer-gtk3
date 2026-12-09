#!/bin/bash
# host-sync.sh - pull the rox-filer-gtk3 build out of the rox-build container,
# verify it, and optionally deploy it on the host (Cougar).
#
# The host deliberately has no compiler toolchain: the binary is built in the
# Incus container `rox-build` and pulled over `incus exec ... cat`.
#
#   ./host-sync.sh                 # pull into $TEST_APP, run smoke tests
#   ./host-sync.sh --deploy        # additionally install into ~/.local/bin/ROX-Filer
#   ./host-sync.sh --no-smoke      # pull only
#   ./host-sync.sh --keep          # keep the previous test tree (no re-extract)
#
# Exit code 0 = every check passed.
set -u

CT=${CT:-rox-build}
CT_ROOT=${CT_ROOT:-/root/src/rox-filer-gtk3/ROX-Filer}
DEPLOY_DIR=${DEPLOY_DIR:-$HOME/.local/bin/ROX-Filer}
TEST_APP=${TEST_APP:-$HOME/tmp/rox-app}
DISPLAY=${DISPLAY:-:0}
export DISPLAY

deploy=0
smoke=1
keep=0
for arg in "$@"; do
	case $arg in
	--deploy) deploy=1 ;;
	--no-smoke) smoke=0 ;;
	--keep) keep=1 ;;
	-h|--help) sed -n '2,12p' "$0"; exit 0 ;;
	*) echo "unknown option: $arg" >&2; exit 2 ;;
	esac
done

fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; fail=$((fail + 1)); }
info() { printf '\033[1m==> %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------- pull
pull_tree() {           # $1 = destination directory
	local dst=$1
	mkdir -p "$dst"
	info "pulling resources into $dst"
	incus exec "$CT" -- tar -C "$CT_ROOT" -cf - \
		AppInfo.xml AppRun Help Messages Options.xml ROX Templates.ui \
		hicolor images style.css subclasses .DirIcon 2>/dev/null |
		tar -C "$dst" -xf - || return 1
	info "pulling binaries"
	incus exec "$CT" -- cat "$CT_ROOT/ROX-Filer"     > "$dst/ROX-Filer"     || return 1
	incus exec "$CT" -- cat "$CT_ROOT/ROX-Filer.dbg" > "$dst/ROX-Filer.dbg" || return 1
	chmod 755 "$dst/ROX-Filer" "$dst/AppRun"
}

info "container: $CT   test tree: $TEST_APP"
if [ "$keep" = 0 ]; then rm -rf "$TEST_APP"; fi
pull_tree "$TEST_APP" || { bad "pull from $CT failed"; exit 1; }
ok "pulled $(stat -c %s "$TEST_APP/ROX-Filer") bytes from $CT"

# ---------------------------------------------------------------- ldd
missing=$(ldd "$TEST_APP/ROX-Filer" 2>/dev/null | grep -c 'not found')
if [ "$missing" = 0 ]; then ok "ldd: all shared libraries present"
else bad "ldd: $missing library/libraries missing"; fi

# ---------------------------------------------------------------- smoke
stop_filer() { pkill -x ROX-Filer 2>/dev/null; sleep 0.5; }

wait_for() {            # $1 = test command, $2 = timeout seconds
	local t=0
	until eval "$1" >/dev/null 2>&1; do
		t=$((t + 1))
		[ "$t" -ge "$2" ] && return 1
		sleep 0.2
	done
	return 0
}

ourfilers() { pgrep -c -f -- "config=$cfg" 2>/dev/null || true; }

smoke_test() {
	local d d2 w pid
	local cfg="rox-smoke-$$"
	d=$(mktemp -d /tmp/rox-smoke.XXXXXX) || { bad "mktemp"; return; }
	d2=$(mktemp -d /tmp/rox-smoke2.XXXXXX) || { bad "mktemp"; return; }
	local home xdg
	home=$(mktemp -d /tmp/rox-home.XXXXXX)
	xdg=$(mktemp -d /tmp/rox-xdg.XXXXXX)

	# A private --config namespace keeps the smoke test out of the way of a
	# filer that is already running in the user's own namespace.
	if xprop -root 2>/dev/null | grep -q "_ROX_FILER_.*$cfg"; then
		bad "stale IPC registration for namespace $cfg"
		return
	fi

	info "smoke: plain launch (--config=$cfg)"
	( cd "$TEST_APP" && HOME=$home XDG_CONFIG_HOME=$xdg NO_AT_BRIDGE=1 \
		setsid ./AppRun --config="$cfg" "$d" >/tmp/rox-sync-1.log 2>&1 </dev/null & )
	if ! wait_for "xwininfo -root -tree | grep -qF '$d'" 15; then
		bad "no filer window for $d after 15s"
	else ok "filer window mapped for $d"; fi

	if [ "$(ourfilers)" = 1 ]; then
		ok "exactly one instance in namespace $cfg"
		pid=$(pgrep -f -- "config=$cfg" | head -1)
		case $(cat /proc/$pid/wchan 2>/dev/null) in
		poll*|*epoll*) ok "main thread is in the GTK main loop ($(cat /proc/$pid/wchan))" ;;
		*) bad "main thread not polling: $(cat /proc/$pid/wchan 2>/dev/null)" ;;
		esac
		[ -s /tmp/rox-sync-1.log ] && bad "stderr not empty: $(cat /tmp/rox-sync-1.log)" || ok "stderr empty"
	else
		bad "expected 1 instance in namespace $cfg, found $(ourfilers)"
	fi

	info "smoke: second launch is forwarded to the primary"
	SECONDS=0
	( cd "$TEST_APP" && HOME=$home XDG_CONFIG_HOME=$xdg NO_AT_BRIDGE=1 \
		setsid ./AppRun --config="$cfg" "$d2" >/tmp/rox-sync-2.log 2>&1 </dev/null & )
	wait_for "xwininfo -root -tree | grep -qF '$d2'" 10 &&
		ok "second window opened in the primary" || bad "second window never appeared"
	wait_for "[ \$(pgrep -c -f -- 'config=$cfg') -le 1 ]" 10 &&
		ok "secondary exited after ${SECONDS}s" || bad "secondary still running after 10s"
	if grep -q 'not responding' /tmp/rox-sync-2.log 2>/dev/null; then
		bad "secondary reported 'not responding'"
	fi

	info "smoke: closing windows"
	for target in "$d2" "$d"; do
		w=$(xdotool search --name "$target" 2>/dev/null | tail -1)
		if [ -z "$w" ]; then bad "window for $target not found"; continue; fi
		xdotool windowactivate --sync "$w" 2>/dev/null
		xdotool key --clearmodifiers alt+F4
		sleep 1.5
	done
	wait_for "[ \$(pgrep -c -f -- 'config=$cfg') -eq 0 ]" 10 &&
		ok "process exited after the last window closed" || bad "process still alive"

	if xprop -root 2>/dev/null | grep -q "_ROX_FILER_.*$cfg"; then
		bad "_ROX_FILER_* property for $cfg still set after exit"
	else ok "_ROX_FILER_* property removed on exit"; fi

	rm -rf "$d" "$d2" "$home" "$xdg"
}

if [ "$smoke" = 1 ]; then
	smoke_test
else
	info "smoke tests skipped"
fi

# ---------------------------------------------------------------- deploy
if [ "$deploy" = 1 ]; then
	info "deploying into $DEPLOY_DIR"
	if pgrep -x ROX-Filer >/dev/null; then
		bad "ROX-Filer is running - close it before deploying"
	else
		mkdir -p "$DEPLOY_DIR"
		stamp=$(date +%Y%m%d-%H%M%S)
		for f in ROX-Filer ROX-Filer.dbg; do
			if [ -f "$DEPLOY_DIR/$f" ]; then
				cp -a "$DEPLOY_DIR/$f" "$DEPLOY_DIR/$f.bak-$stamp" &&
					ok "backed up $f -> $f.bak-$stamp"
			fi
			install -m 755 "$TEST_APP/$f" "$DEPLOY_DIR/$f" &&
				ok "installed $f"
		done
	fi
else
	info "not deploying (use --deploy to install into $DEPLOY_DIR)"
fi

echo
if [ "$fail" = 0 ]; then echo "ALL CHECKS PASSED"; else echo "$fail CHECK(S) FAILED"; fi
exit "$([ "$fail" = 0 ] && echo 0 || echo 1)"
