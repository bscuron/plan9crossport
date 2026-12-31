#!/bin/sh
# Compare byte formatting and large records with the pinned awk.
set -eu
nine=${NINE:-zig-out/bin/9}
ref=${PLAN9:-../plan9port}/bin/awk
tmp=$(mktemp -d)
trap 'rm -f "$tmp/inputs" "$tmp/want" "$tmp/have"; rmdir "$tmp"' EXIT
: >"$tmp/inputs"
compare(){
    "$ref" "$@" <"$tmp/inputs" >"$tmp/want"
    "$nine" awk "$@" <"$tmp/inputs" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
    "$(dirname "$nine")/awk" "$@" <"$tmp/inputs" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
}
compare 'BEGIN{printf "%+06d % d %#08x %#o %08.4d %.0d\n",-12,3,10,8,23,0}'
compare 'BEGIN{printf "%08.2f %+g % e %#.0f\n",-1.25,3,2,5}'
compare 'BEGIN{printf "[%*.*f] [%*s] [%-05d]\n",9,3,1/3,-5,"hi",16}'
compare 'BEGIN{printf "%u %u %o %x %X\n",12,-3,-3,-3,-3}'
compare 'BEGIN{printf "%ld %lu %lld\n",3,-4,42}'
compare 'BEGIN{printf "[%8.2s] [%6c] [%.2s]\n","世界a",955,"λabcd"}'
compare 'BEGIN{printf "[%.0s] [%05s] [%+05d] [%#04x]\n","abc","Q",12,0}'
compare 'BEGIN{OFMT="%.2f";CONVFMT="%.4f";print 1/3,4,2.3,(1/3) "",sprintf("%s",1/3),123456789}'
compare 'BEGIN{print sprintf("%d",3,i++),i}'
compare 'BEGIN{printf "[%#.4o] [%#.5x] [%07d] [%-07.3d]\n",8,16,-42,-2}'
compare 'BEGIN{printf "[%+5.3d] [%#o] [%#x] [%.0d]\n",4,0,0,0}'
python3 - >"$tmp/inputs" <<'PY'
print("A" * (1024 * 1024 + 33) + " 37")
print("9 " * 20000 + "11")
print("tail 19", end="")
PY
compare '{print NR,NF,length($1),$NF}'
