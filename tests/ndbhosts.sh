#!/bin/sh
# The pinned command has no output directory option. Redirect only its
# /lib/ndb prefix in a temporary source copy, and run both in private dirs.
set -eu
PLAN9=$(cd "${PLAN9:-../plan9port}" && pwd)
export PLAN9
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
zig build-exe --dep hosts -Mroot=tests/ndbhosts.zig -Mhosts=src/ndbhosts.zig -lc -femit-bin="$tmp/port"
cd "$tmp"
sed 's@/lib/ndb/@./@g' "$PLAN9/src/cmd/ndb/ndbmkhosts.c" > hosts.c
"$PLAN9/bin/9c" hosts.c
"$PLAN9/bin/9l" -o original hosts.o -lndb
mkdir c zig
cat >one <<'DB'
ipnet=alpha ip=192.0.2.0 dom=net.example
ipnet=beta ip=10.0.0.0
sys=x dom=x.example ip=192.0.2.1 dom=y.example mx=mail.example mx=mail2.example
 ip=192.0.2.2 dom=longer-than-fifteen.example dom=other.test
dom=ab.example ip=192.0.2.3
dom=αβ.example ip=192.0.2.4
dom=notexample ip=192.0.2.5
dom=none.invalid ip=192.0.2.6
flavor=console ip=192.0.2.7 dom=stop.example
ip=192.0.2.8 dom=skip.example
DB
cat >two <<'DB'
ip=192.0.2.9 flavor=console dom=include.example
ip=192.0.2.10 dom=test.a.very.long.domain.example
ip=192.0.2.11 dom=extra.sub.example
DB
for domain in example a.very.long.domain.example sub.example missing; do
    (cd c && ../original "$domain" ../one ../two)
    (cd zig && ../port "$domain" ../one ../two)
done
diff -ru c zig

# ndbopen compares file names literally when reordering the main file.
mkdir -p root/ndb
base="$tmp/root/"
printf 'database file=child file=%s/ndb/local\nip=192.0.2.10 dom=main.example\n' "$base" >root/ndb/local
printf 'ip=192.0.2.11 dom=child.example\n' >root/ndb/child
printf 'ip=192.0.2.12 dom=x\377.example dom=alias.example mx=y\377.example\nipnet=ab\377 ip=192.0.2.0\n' >root/ndb/friends
(cd c && PLAN9="$base" ../original example)
(cd zig && PLAN9="$base" ../port example)
diff -ru c zig

# After an output write error the next two listings are still created.
mkdir c-short zig-short
python3 - <<'PY'
import resource
import signal
import subprocess

def limit():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (3, 3))

for exe, cwd in (("../original", "c-short"), ("../port", "zig-short")):
    subprocess.run([exe, "example", "../one"], cwd=cwd, preexec_fn=limit, check=True)
PY
diff -ru c-short zig-short
