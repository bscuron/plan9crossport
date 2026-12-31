#!/bin/sh
# Exercise the queue with a private configuration. Nothing leaves this directory.
set -eu
nine=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)/9
PLAN9=$(mktemp -d)
export PLAN9 sysname=testhost user=reader
trap 'rm -rf "$PLAN9"' EXIT
mkdir -p "$PLAN9/lp"
ln -s "$(dirname "$nine")/../postscript" "$PLAN9/postscript"
ln -s "$(dirname "$nine")/../troff" "$PLAN9/troff"
cat > "$PLAN9/lp/devices" <<'EOF'
# device location host output speed class process spooler status kill daemon sched
local desk testhost - - post noproc generic generic generic - FIFO
stream desk testhost - - post noproc nospool - - - -
ps desk testhost - - post noproc generic generic generic psdev FIFO
EOF
echo local > "$PLAN9/lp/default"
unset LPDEST LPPROC
"$nine" lp -d '?' | grep -q '^stream .*desk .*testhost .*post$'
printf 'hello\000queue\n' > "$PLAN9/input"
"$nine" lp -d stream < "$PLAN9/input" > "$PLAN9/result"
cmp "$PLAN9/input" "$PLAN9/result"
"$nine" lp -Q "$PLAN9/input" | grep -q '^testhost testhost$'
cmp "$PLAN9/input" "$PLAN9"/lp/queue/local/*.1
"$nine" lp -q > "$PLAN9/status"
grep -q 'reader[[:space:]]0[[:space:]]12$' "$PLAN9/status"
job=$(awk '/^testhost[0-9]/ {print $1}' "$PLAN9/status")
"$nine" lp -k "$job" | grep -q "^$job removed from local queue on testhost$"
test -z "$("$nine" lp -q)"
printf 'p1\ns10\nf1\ncA\n' | "$nine" lp -d stream -p tr2post -L -c 2 > "$PLAN9/post"
grep -q '/landscape true def' "$PLAN9/post"
grep -q '/#copies 2 store' "$PLAN9/post"
grep -q '(A) 0 0 w' "$PLAN9/post"
# Both protocols share the same queue. Verify handshakes and byte counts.
printf '%s\n' '-dlocal -Mhost -uuser' 3 > "$PLAN9/request"
printf 'a\000b\000' >> "$PLAN9/request"
"$nine" lpdaemon < "$PLAN9/request" > "$PLAN9/ack"
printf '\000\000' > "$PLAN9/expected"
cmp "$PLAN9/expected" "$PLAN9/ack"
printf '\002local\n\0033 dfA023host\na\000b\000\00224 cfA023host\nHhost\nPuser\nodfA023host\n\000' | "$nine" lpdaemon > "$PLAN9/ack"
printf '\000\000\000\000\000' > "$PLAN9/expected"
cmp "$PLAN9/expected" "$PLAN9/ack"
printf '\004local\n' | "$nine" lpdaemon > "$PLAN9/status"
test "$(grep -c '^host[0-9].*user[[:space:]]0[[:space:]]3$' "$PLAN9/status")" -eq 2
printf 'a\000b' > "$PLAN9/expected"
for file in "$PLAN9"/lp/queue/local/*.1; do cmp "$PLAN9/expected" "$file"; done

printf '%%!PS\n%%%%DocumentFonts: LuxiMono00\nshowpage\n' | "$nine" lp -Q -dps > /dev/null
"$nine" LOCK "$PLAN9/lp/queue/ps/LOCK" testhost 123
if "$nine" LOCK "$PLAN9/lp/queue/ps/LOCK" testhost 456; then exit 1; fi
test "$(cat "$PLAN9/lp/queue/ps/LOCK")" = "testhost 123"
"$nine" UNLOCK "$PLAN9/lp/queue/ps"
"$nine" lp -R -dps > "$PLAN9/result"
grep -q '^showpage$' "$PLAN9/result"
test "$(wc -c < "$PLAN9/result")" -gt 1000
test -z "$("$nine" lp -q -dps)"
printf 'one\ntwo\n' | "$nine" lp -d stream -p ppost -l1 -fCourier.12 -r > "$PLAN9/text"
grep -q '/pointsize 12 def' "$PLAN9/text"
test "$(grep '^%%Page:' "$PLAN9/text" | head -1)" = '%%Page: 2 2'
