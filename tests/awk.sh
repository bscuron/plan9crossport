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
compare 'BEGIN{printf "%.2f %.2f %.2f %.0f %.6g %.17g\n",2.675,.125,.375,.5,100000.5,.1}'
compare 'BEGIN{print 1e12,100000.5,1e-5,1e-9,1e35;print sprintf("%#.4g %.3E %.17g",3,1e-40,1/3)}'
compare 'BEGIN{for(i=1;i<=150;i++)printf "%7.2f %.6g %.16E %+#.8g\n",i/40,i/17,i*1e-11,-i/9}'
compare 'BEGIN{s="日aα";print length(s),index(s,"a"),match(s,/aα/),RLENGTH,substr(s,1,3),match(s,/日/),RLENGTH; print split(s,a,""),length(a[1])}'
compare 'BEGIN{s="日abc";print gsub(/a*/,"@",s),s;print match(s,""),RLENGTH}'
compare 'BEGIN{s="ababa"; print gsub(/(a|ab)/,"[&]\\1\\&\\\\&",s),s}'
compare 'BEGIN{for(i=1;i<100;i++){p="a" i;if(match(p,p))n++} print n}'
python3 - >"$tmp/inputs" <<'PY'
print("abbc" * 25000)
PY
compare '{print gsub(/(a|abb)/,"[&]"),length($0),substr($0,1,10)}'
python3 - >"$tmp/inputs" <<'PY'
for i in range(20000):
    print("abbc:   value-" + str(i))
PY
compare -F ':[ ]+' '/abc|abbc/{n+=match($2,/[0-9]+/);m+=RLENGTH;t+=gsub(/b+/,"#",$1)} END{print NR,n,m,t}'

python3 tests/awk-tools.py
compare 'BEGIN{s="A-B\t";print match(s,/[-AB]+/),RLENGTH,match(s,/[^-]+/),RLENGTH;print match(s,/\x41/),RLENGTH,match(s,/[]/),RLENGTH}'
compare 'BEGIN{s="A-B\t";print match(s,/[A-Z-]+/),RLENGTH,match(s,/\t/),RLENGTH;print match(s,/\101/),RLENGTH,match(s,/()/),RLENGTH}'
compare 'BEGIN{s="abc";print split(s,t,/./),t[1],t[2];print split(s,t,"."),t[1]; print split(s,t,//),t[1]}'
compare 'BEGIN{print split("x  y",t,/ /),t[2];print split("",t,/ /);print split("",t," ")}'
compare 'BEGIN{print "\x41!", "\x0042c", "\101";print match("a.b",/\x2e/),RLENGTH}'

# Field splitting saves FS at read time. A later update affects split()
# immediately, while assigning or substituting $0 uses the saved value.
printf 'x:y z\nx:y z\n' >"$tmp/inputs"
compare 'BEGIN{FS=":";$0="a:b";print NF,$1,$2}{FS=" ";$0="a:b c";print NF,$1,$2,split($0,a),a[1],a[2]}'
compare 'BEGIN{FS=":"}{FS=" ";sub(/z/,"z");print NF,$1,$2,$3}'
compare 'BEGIN{FS=":";getline line;FS=" ";$0=line;print NF,$1,$2}'
compare 'BEGIN{FS=":";getline line < ARGV[1];FS=" ";$0=line;print NF,$1,$2}' "$tmp/inputs"

# Record regex separators restart on the remaining text. split() keeps
# the original start of string, including when it defaults to FS.
printf 'aaab\nabc\n\n' >"$tmp/inputs"
compare 'BEGIN{FS="^a"}{print NF,$NF,split($0,a),a[1],a[2],split($0,b,/^a/),b[2]}'
compare 'BEGIN{FS="^."}{print NF,$1,$2,$3,split($0,a,FS),a[2]}'
compare 'BEGIN{FS="a*"}{print NF,$1,$2,split($0,a,FS),a[1],a[2]}'

# Plain one-character separators also recognize newline. An empty
# separator yields rune-sized values with numeric attributes on digits.
printf 'a:b\nc:d\n\n1:2\n3:4\n' >"$tmp/inputs"
compare 'BEGIN{RS="";FS=":"}{print NF,$1,$2,$3,$4,split($0,a,":"),a[3]}'
compare 'BEGIN{print split("a:b\nc:d\n",a,":"),a[1],a[2],a[3],a[4],a[5]}'
printf '02界\n' >"$tmp/inputs"
compare 'BEGIN{FS=""}{print NF,($1?1:0),($2<10),$3,split($0,a,""),(a[1]?1:0),(a[2]<10),a[3]}'
printf 'a b\000c d\n\000hidden\nvisible\n' >"$tmp/inputs"
compare '{print NR,NF,length($0),$0,$2}'
compare -F "$(printf '%099d' 0)" '{print NF,$1}'

# Bare and parenthesized builtins default to $0. Array arguments to
# length() use the element count, including aliases in function calls.
printf '65 abc\n81 xyz\n' >"$tmp/inputs"
compare '{print int,int(),sqrt,sqrt(),toupper,tolower(),utf,fflush($0)}'
compare 'BEGIN{print utf(65),length(utf(0)),utf("97"),index("",""),index("a","")}'
compare 'BEGIN{print srand(0),srand(7),srand(13.4),srand(-5)}'
compare 'BEGIN{print length(ARGV);a[1]=3;a[7]=9;print length(a);delete a[1];print length(a);delete a;print length(a)}'
compare 'function count(a){return length(a)} BEGIN{x["a"]=2;x["b"]=3;print count(x)}'
compare 'BEGIN{print split("abc",a,""),length(a);split("foo",a);print length(a)}'
compare 'BEGIN{print toupper("a",++i),i,utf(65,++j),j}'
