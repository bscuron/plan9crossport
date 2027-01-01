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

# Both power spellings share precedence, assignment and ipow rounding.
compare 'BEGIN{x=2;y=3;x**=y**=2;print x,y,2^3^2,2**3**2}'
compare 'BEGIN{x=2;print ++x^2,x,--x**2,x,x++^2,x,-x^2,x^-2}'
compare 'BEGIN{x=2;print (x+1)^2,x;print (-2)^2;print (x) x}'
compare 'BEGIN{i=1;a[i]=2;a[i++]**=3;print i,a[1],a[2]}'
compare 'BEGIN{for(i=0;i<50;i++){x=1.1;y=x;z=x;printf "%.17g %.17g %.17g %.17g\n",x^i,x**i,y^=i,z**=i}}'
compare 'BEGIN{print 0^0,0^-1,(-0)^3,(-0)^2,(-0)^-3,(-0)^-2,(-2)^3,(-2)^-2}'
compare 'BEGIN{print 2^2147483648,2^4294967295,2^(-2147483648),2^1025}'
compare 'BEGIN{print sqrt(-1),log(-1),log(0),exp(1000),exp(-1000),(-2)^0.5,(-2)^1.5}'

# Input selection distinguishes implicit stdin, explicit "-" operands,
# and empty ARGV entries. nextfile keeps stdin's unread buffer.
printf '01\n02\n03\n' >"$tmp/inputs"
compare 'BEGIN{FILENAME="custom";FNR=5}{print FILENAME,FNR,NR,$0}'
compare 'BEGIN{FILENAME="custom";FNR=5}{print FILENAME,FNR,NR,$0}' -
compare '{print FILENAME,FNR,NR,$0;nextfile}' - "$tmp/inputs" -
compare '{print FILENAME,FNR,NR,$0;ARGC=1}' "$tmp/inputs" "$tmp/inputs"
compare '{print FILENAME,FNR,NR,$0;ARGC=1}' -
compare 'BEGIN{delete ARGV[1]}END{print NR,FILENAME,length(ARGV)}' "$tmp/inputs"
compare 'BEGIN{ARGV[1]=""}END{print NR,FILENAME,x}' "$tmp/inputs" x=4
compare 'BEGIN{ARGC=1}{print NR,FILENAME,$0}' "$tmp/inputs"
compare '{print ARGV[1],ARGV[3],x,NR,FNR}END{print ARGV[1],ARGV[3],x}' x=5 "$tmp/inputs" x=6 "$tmp/inputs"
compare '{print ARGV[1],x,FILENAME,NR,FNR}' x=3
compare 'BEGIN{getline x;print x,(x==1),FILENAME,NR,FNR;getline;print $0,($0==2)}'
compare 'BEGIN{getline x < ARGV[1];print x,(x==1),FILENAME,NR,FNR}' "$tmp/inputs"

# getfval marks mutable numeric strings without discarding their text.
compare 'BEGIN{getline x;print (x==1),x+1,(x==1),x}'
compare 'BEGIN{x="01";print +x,(x==1),int(x),(x==1),x}'
compare 'BEGIN{x="0";print !x,x+1,!x;x="01x";print x+0,(x==1)}'
compare 'BEGIN{x="01";y+=x;print y,(x==1),x;x="02";print -x,(x==2)}'
compare 'BEGIN{a[1]="01";print a[1]+1,(a[1]==1);$1="01";print $1+1,($1==1)}'
compare 'BEGIN{x="01";print sprintf("%s",x),(x==1),sprintf("%d",x),(x==1)}'
compare 'BEGIN{x="02";print sprintf("%*s",x,"a"),(x==2)}'
compare 'BEGIN{x="01";z=substr("",x);print (x==1);z=substr("abc",x);print z,(x==1)}'
compare 'BEGIN{x="01";z=substr("abcdef",x,x=3);print z,x;print atan2(x,x=1)}'
compare '{x="01";print $x,(x==1);x="1abc";print $x}'
printf '01\n01x\n1e-500\n0x10\n1_0\n0x01p0\n01\r\n\01301\n 01 \n 01\014\n-0\n0\n0x01\nNaN\nInf\n-Inf\n' >"$tmp/inputs"
compare '{print ($0==1),($0==0),$0+0,($0==1),($0==0)}'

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

# Precision beyond 200 digits, including beyond the exact binary64
# decimal expansion, with padding both before and after the exponent.
compare 'BEGIN{printf "%.201f\n%.300e\n%.800f\n",1/3,1/7,0.1}'
compare 'BEGIN{printf "[%+01120.1100f][%-1120.1100E]\n",-1/3,1e-214}'
compare 'BEGIN{printf "[%#.1536g][%#.1536G][%.2048g]\n",1e-30,1/3,1/3}'
compare 'BEGIN{printf "%.*f\n%.*e\n",2048,1/10,1200,3.14159}'
compare 'BEGIN{printf "%.1074f\n%.1075f\n",5e-324,5e-324}'
compare 'BEGIN{printf "%.1100f\n",1.7976931348623157e308}'

# A numeric zero in printf emits a NUL. sprintf exposes only the
# C-string prefix, while other values narrowing to zero keep left padding.
compare 'BEGIN{printf "a%cb%cc\n",0,""; x=sprintf("a%cb",0);print length(x),x}'
compare 'BEGIN{printf "[%4c][%-4c][%04c][%03c]\n","",256,65,0.5}'
# The C conversion buffer is 100 bytes. High precision %g discards
# trailing zeros, so these outputs fit even at a large precision.
compare 'BEGIN{CONVFMT="%% %.3lf %%";print 1/3,2;CONVFMT="%%";print 1/3;CONVFMT="[%+07.2F]";print 2/3}'
compare 'BEGIN{CONVFMT="%.2048g";print 1/3;CONVFMT="%.65536G";print 1/7;CONVFMT="%99.2f";print 2/3}'
compare 'BEGIN{x=1/3;CONVFMT="%.2f";print x; y=x;CONVFMT="%.4f"; print x,y,x+0; x=1/3;print x}'
compare 'BEGIN{a[0]=1/3; x=2/3; y=4/3; CONVFMT="%.2f";print a[i++],x "",length(y);CONVFMT="%.4f"; print a[0],x,y,i}'
compare 'BEGIN{CONVFMT="%.1f";print .12345;CONVFMT="%.3f";print .12345,0.12345,.123450,1.2345e-1; x=.12345;print x}'
compare 'BEGIN{x=1/7;CONVFMT="%.3f";printf "%s\n",x;CONVFMT="%.1f";print x; x+=0; print x}'

# A field write invalidates the record, but NF by itself does not.
printf 'a   b c\nd e f\n' >"$tmp/inputs"
compare '{$1="x"; OFS=":"; print NF,$0; OFS="-"; print $0}'
compare '{NF=1;print NF,$0,$2; NF=4;print NF,$0,$2}'
compare '{$2="x";NF=1;OFS=":";print NF,$0,$2}'
compare '{NF=1;$3="z";print $0,$2,NF}'
compare '{$1=1/3;CONVFMT="%.2f";print $1;CONVFMT="%.4f";print $0}'
compare '{$1=1/3;CONVFMT="%.2f";print $0;CONVFMT="%.3f";print $1,$0}'
compare '{$1=$1; OFS=":"; if (/a:b/ || length()==5) print; $0="hello there";print NF,$0}'

# A composite membership test constructs one key and never inserts it.
compare 'BEGIN{a[1,2]=3;print ((1,2) in a),((2,1) in a),length(a);delete a[1,2];print (1,2) in a,length(a)}'
compare 'BEGIN{a[1,2]=1;print (1,2);print (1,2) in a,(2,1) in a;print (1,2) in a ? "yes" : "no"}'
compare 'BEGIN{SUBSEP=":";a[1,2,3]=1;print (1,2,3) in a,("1:2:3" in a);SUBSEP="-";print (1,2,3) in a,length(a)}'
compare 'BEGIN{a[1,2]=3;if ((++i,++i) in a) print i,length(a);print ((++i,++i) in a),i,length(a)}'
compare 'BEGIN{a[1,2]=1;print (1,2) in a && (2,1) in a;print ((1,2) in a || (2,1) in a)}'
compare 'function f(a){print ((1,2) in a);print length(a)}BEGIN{x="abc";f(x);print length(x)}'
compare 'function f(a){for(i in a)print i;delete a[++j];print length(a),j}BEGIN{x="abc";f(x);print length(x),j}'
compare 'function hit(a,i,j){return (i,j) in a} BEGIN{a["x","y"]=1;print hit(a,"x","y"),hit(a,"x","z"),length(a)}'
compare 'BEGIN{a[1,2]=1;a[2,3]=1} (NR,NR+1) in a {print NR,$0}'
compare 'function swap(){SUBSEP="-";return 2} BEGIN{SUBSEP=":";a["1:2-3"]=1;print (1,swap(),3) in a}'

# for-in walks chains in bucket order. Growth reverses the old chains.
# The third colliding key disappears while the second key remains live.
compare 'BEGIN{a["d"]=1;a["2"]=2;a["d2"]=3;for(k in a){print k;if(k=="d2")delete a["d"]}}'
compare 'BEGIN{a[1]=1;a[10]=1;a["alpha"]=3;a["日"]=5;a["β"]=4;for(k in a) print k,a[k],(k<2),k+0}'
compare 'BEGIN{for(i=0;i<100;i++)a[i]=i;for(k in a)print k;a[100]=100;for(k in a)print k;for(i=101;i<402;i++)a[i]=i;for(k in a)print k}'
compare 'BEGIN{for(i=0;i<105;i++)a[i]=i;for(k in a){print k;delete a[k]};print length(a);a[1]=1;a[51]=2;for(k in a)print k}'
compare 'BEGIN{a["aa"]=1;a["aa"]=2;a["ab"]=3;delete a["ab"];a["ab"]=4;for(k in a)print k,a[k];delete a;print length(a)}'
compare 'function show(a,i) {for(i in a)print i,a[i]} BEGIN{split("A B C D E F G",a);show(a);ARGV[0]="awk";show(ARGV)}'
compare 'BEGIN{a["d"]=1;for(k in a){print k;a["e"]=2;other[k]=3}}'

# A failed match sets both position variables to zero. The regexp
# compiler follows libregexp's range handling and escaped literals.
compare 'BEGIN {print match("abc", /b/),RSTART,RLENGTH; print match("abc", /z/),RSTART,RLENGTH; print match("abc", /x*/),RSTART,RLENGTH}'
compare 'BEGIN {print match("b", /[a-b-c]/),RLENGTH;print match("c", /[a-b-c]/),RLENGTH; print match("a\nb",/[^a]+/),RLENGTH}'
long_pattern=$(printf '%0511d' 0 | tr 0 x)
compare -v "p=$long_pattern" 'BEGIN {print match("abc",p),RLENGTH}'
compare -v "p=$long_pattern" 'BEGIN {q=p "\\t"; print match("abc",q),RLENGTH}'
compare -v "p=$long_pattern" 'BEGIN {q=p "\\."; print match("abc",q),RLENGTH}'
