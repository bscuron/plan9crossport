#!/bin/sh
# Run Windows fixtures in a private X display and a fresh temporary prefix.
set -eu
tmp=$(mktemp -d)
server=
cleanup() {
    if test -n "$server"; then
        kill "$server" 2>/dev/null || :
        wait "$server" || :
    fi
    rm -f "$tmp/auth"
    rmdir "$tmp"
}
trap cleanup EXIT
export DISPLAY=:$((100 + $$ % 4000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 1280x800x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
for _ in 1 2 3 4 5; do
    kill -0 "$server"
    if xdpyinfo -display "$DISPLAY" >/dev/null 2>&1; then
        RIO_TEST_PRIVATE_DESKTOP=1 python3 tests/windows.py "${1:-zig-out/windows}" --desktop
        exit 0
    fi
    sleep 1
done
echo "Private X display failed to start" >&2
exit 1
