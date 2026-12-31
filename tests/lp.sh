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
