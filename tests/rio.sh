#!/bin/sh
# Authenticated, private displays only. Do not modify the user's desktop.
set -eu
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
server=
first=
second=
cleanup() {
    for pid in "$second" "$first" "$server"; do
        if test -n "$pid"; then kill "$pid" 2>/dev/null || :; wait "$pid" || :; fi
    done
    rm -f "$tmp/auth" "$tmp/actual" "$tmp/expected"
    rmdir "$tmp"
}
trap cleanup EXIT
export DISPLAY=:$((9800 + $$ % 1500)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -screen 1 640x480x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
sleep 1
kill -0 "$server"
xmessage -name alpha -geometry 220x110+10+10 first &
first=$!
xmessage -display "$DISPLAY.1" -name bravo -geometry 110x100+30+30 second &
second=$!
sleep 1
listing() {
    "$nine" xshove -s "$1" >"$tmp/actual"
    if test -n "${PLAN9:-}"; then
        "$PLAN9/bin/xshove" -s "$1" >"$tmp/expected"
        diff -u "$tmp/expected" "$tmp/actual"
    fi
    grep -q "$2" "$tmp/actual"
}
listing 0 'alpha .*Xmessage'
listing 1 'bravo .*Xmessage'
"$nine" xshove alpha 140x130@33,15
listing 0 '34,16,174,146'
"$nine" xshove -s1 Xmessage +1,2,21,32
listing 1 '33,34,163,164'
id=$(cut -d' ' -f1 "$tmp/actual")
"$nine" xshove -s 1 "$id" -5x3
listing 1 '34,35,159,162'
