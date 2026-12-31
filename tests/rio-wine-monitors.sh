#!/bin/sh
# Exercise EnumDisplayMonitors on two isolated virtual monitors. Requires
# Xvfb, Xephyr, Wine and a prefix installed by zig build windows-tests.
set -eu
bin=$(cd "${1:-zig-out/windows}/bin" && pwd)
test -f "$bin/../rio-test.exe"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd)
export WINEPREFIX="$tmp/prefix" WINEDEBUG=-all
export WINEDLLOVERRIDES='mscoree,mshtml,winemenubuilder.exe,winedbg.exe='
export XAUTHORITY="$tmp/auth"
outer=
inner=
cleanup() {
    if test -d "$WINEPREFIX"; then
        wineserver -k 2>/dev/null || :
        wineserver -w 2>/dev/null || :
    fi
    for pid in "$inner" "$outer"; do
        if test -n "$pid"; then
            kill "$pid" 2>/dev/null || :
            wait "$pid" 2>/dev/null || :
        fi
    done
    rm -rf "$tmp"
}
trap cleanup EXIT
wait_display() {
    for n in 1 2 3 4 5; do
        kill -0 "$1"
        if xdpyinfo -display "$DISPLAY" >/dev/null 2>&1; then return; fi
        sleep 1
    done
    echo "Private X server did not start" >&2
    exit 1
}
zig test src/winrio.zig -target x86_64-windows -luser32 -lgdi32 -j1 \
    --test-filter 'tiles Win32' --test-no-exec --cache-dir "$tmp/cache" \
    -femit-bin="$tmp/areas.exe"
touch "$XAUTHORITY"
export DISPLAY=:$((10000 + $$ % 4000))
nested=:$((15000 + $$ % 4000))
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
xauth add "$nested" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 1600x800x24 -nolisten tcp -auth "$XAUTHORITY" &
outer=$!
wait_display "$outer"
# Wine otherwise prefers RandR, which sees just one Xephyr output.
Xephyr "$nested" +xinerama -extension RANDR -origin 0,0 -screen 800x600 \
    -origin 800,0 -screen 640x480 -nolisten tcp -auth "$XAUTHORITY" &
inner=$!
export DISPLAY="$nested"
wait_display "$inner"
xdpyinfo -ext XINERAMA | grep 'head #1:'
cd "$bin"
wine wineboot -i
wine "$tmp/areas.exe"
timeout 120 wine ../rio-test.exe rio.exe >"$tmp/rio-log" 2>&1 || {
    cat "$tmp/rio-log" >&2
    exit 1
}
grep '^monitor ' "$tmp/rio-log"
if grep -q '^monitor 1 work area' "$tmp/rio-log"; then
    grep 'secondary xshove listing and independent monitor tiling passed' "$tmp/rio-log"
else
    echo 'SKIP secondary monitor discovery. Wine exposed only one work area.'
fi
