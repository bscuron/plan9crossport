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
