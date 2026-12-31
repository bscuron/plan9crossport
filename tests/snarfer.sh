#!/bin/sh
# Test clipboard ownership on an isolated, authenticated X server only.
set -eu
export PLAN9_TEST_PRIVATE_PASTEBOARD=1
tmp=$(mktemp -d)
server=
manager=
cleanup() {
    for pid in "$manager" "$server"; do
        if test -n "$pid"; then kill "$pid" 2>/dev/null || :; wait "$pid" || :; fi
    done
    rm -f "$tmp/auth" "$tmp/log" "$tmp/sent" "$tmp/received"
    rmdir "$tmp"
}
trap cleanup EXIT
export DISPLAY=:$((8100 + $$ % 1500)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
sleep 1
kill -0 "$server"
"${NINE:-zig-out/bin/9}" snarfer -v >"$tmp/log" &
manager=$!
sleep 1
kill -0 "$manager"
for data in "café" "two lines
第二"; do
    printf %s "$data" >"$tmp/sent"
    # The producer terminates after the selection manager claims ownership.
    timeout 5 xclip -quiet -selection clipboard -in <"$tmp/sent"
    kill -0 "$manager"
    timeout 5 xclip -selection clipboard -out >"$tmp/received"
    cmp "$tmp/sent" "$tmp/received"
done
grep -q '^snarf{café}$' "$tmp/log"
