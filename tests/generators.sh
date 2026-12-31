#!/bin/sh
# Exercise generated scanners and parsers with the platform C compiler.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/scanner.l "$tmp"/lex.yy.c "$tmp"/scanner "$tmp"/grammar.o "$tmp"/y.tab.c "$tmp"/y.tab.h "$tmp"/figure "$tmp"/tpic "$tmp"/copy.c "$tmp"/calc.y "$tmp"/calc.tab.c "$tmp"/calc.tab.h "$tmp"/calc.output "$tmp"/calc "$tmp"/numbers.l "$tmp"/tokens.c "$tmp"/expected "$tmp"/actual; rmdir "$tmp"' EXIT
cd "$tmp"
cat >scanner.l <<'LEX'
%s BODY
D [0-9]
%%
^"abc"          { BEGIN BODY; fputs("start:", yyout); }
<BODY>{D}{2,4}  { fprintf(yyout, "[%s]", yytext); }
{D}+            { printf("digits(%d)",yyleng); }
[ ]+$
[ ]+            putchar(' ');
[A-Z]           putchar(yytext[0]+'a'-'A');
%%
int main(void) { return yylex(); }
LEX
"$bin/9" lex scanner.l
"$bin/lex" -t < scanner.l >copy.c
cmp lex.yy.c copy.c
cc -std=c99 lex.yy.c -o scanner
test "$(printf '42 abc   Z\nabc  1234 12345 9  \n' | ./scanner)" = "$(printf 'digits(2) abc z\nstart: [1234] digits(5) digits(1)')"
cat >calc.y <<'YACC'
%{
#include <stdio.h>
int yylex(void);
void yyerror(char *s) { fprintf(stderr,"%s\n",s); }
%}
%union { int value; }
%token <value> NUM
%type <value> expr
%left '+' '-'
%left '*'
%%
lines: /* empty */ | lines expr '\n' { printf("%d\n", $2); } ;
expr: NUM | expr '+' expr { $$ = $1 + $3; }
          | expr '-' expr { $$ = $1 - $3; }
          | expr '*' expr { $$ = $1 * $3; }
          | '(' expr ')'  { $$ = $2; } ;
%%
int main(void) { return yyparse(); }
YACC
cat >numbers.l <<'LEX'
%{
#include "calc.tab.h"
#include <stdlib.h>
%}
%%
[0-9]+   { yylval.value = atoi(yytext); return NUM; }
[ \t]+   ;
\n       return '\n';
.        return yytext[0];
LEX
"$bin/9" yacc -Sdv -s calc calc.y
test -s calc.output
grep -q '57346' calc.tab.h
"$bin/lex" -t numbers.l > tokens.c
cc -std=c99 calc.tab.c tokens.c -o calc
test "$(printf '2+3*4\n(8-5)*11\n42-7-3\n' | ./calc)" = "$(printf '14\n33\n32')"
if test -n "${PLAN9:-}" && test -x "$PLAN9/bin/yacc"; then
    for grammar in eqn/eqn pic/picy awk/awkgram tpic/picy lex/parser; do
        file="$PLAN9/src/cmd/$grammar.y"
        if test -f "$file"; then
            "$PLAN9/bin/yacc" -S -o copy.c "$file" >expected
            "$bin/yacc" -S -o calc.tab.c "$file" >actual
            cmp expected actual
            "$bin/yacc" -Sd "$file" >actual
            cc -std=gnu99 -w -I. -I"$(dirname "$file")" -I"$PLAN9/include" -c y.tab.c -o grammar.o
            rm -f expected actual
        fi
    done
fi

# Trailing context counts towards longest match but is returned to input.
cat >scanner.l <<'LEX'
D [0-9]
%%
[a-z]+/{D}+  { printf("name(%s)",yytext); }
{D}+         { printf("num(%s)",yytext); }
(x|y)+/(a|b)+  { printf("xy(%s)",yytext); }
.            ECHO;
%%
int yywrap(void) { return 1; }
int main(void){ yyin=stdin; yyout=stdout; return yylex(); }
LEX
"$bin/9" lex scanner.l
cc -std=c99 lex.yy.c -o scanner
printf 'abc123 456 xyxabab abc0\n' | ./scanner >actual
printf 'name(abc)num(123) num(456) xy(xyx)abab name(abc)num(0)\n' >expected
cmp expected actual
if test -n "${PLAN9:-}" && test -x "$PLAN9/bin/lex"; then
    "$PLAN9/bin/lex" -t <scanner.l >copy.c
    cc -std=c99 copy.c -o scanner
    printf 'abc123 456 xyxabab abc0\n' | ./scanner >expected
    cmp expected actual
fi

# REJECT tries same-length alternatives first, then shorter matches.
cat >scanner.l <<'LEX'
%%
^ab/c+    { printf("head(%s)", yytext); REJECT; }
abc+      { printf("full(%s)", yytext); REJECT; }
ab[c]+    { printf("next(%s)", yytext); REJECT; }
ab        { printf("short(%s)", yytext); }
a+/a+     { printf("cut(%s)", yytext); }
z         { printf("bad(%s)", yytext); REJECT; }
.         ECHO;
%%
int main(void){ return yylex(); }
LEX
"$bin/lex" -t <scanner.l >lex.yy.c
cc -std=c99 lex.yy.c -o scanner
printf 'abcc aaaa z\nabc\n' | ./scanner >actual
printf 'head(ab)full(abcc)next(abcc)head(ab)full(abc)next(abc)short(ab)cc cut(aaa)a bad(z)z\nhead(ab)full(abc)next(abc)short(ab)c\n' >expected
cmp expected actual

# Compile the original tpic grammar and scanner together with the pinned
# support sources. This exercises custom input/unput, YYSTYPE and negative EOF.
if test -n "${PLAN9:-}" && test -x "$PLAN9/bin/tpic" && test -r "$PLAN9/src/cmd/tpic/picl.l"; then
    source_dir="$PLAN9/src/cmd/tpic"
    "$bin/9" yacc -Sd "$source_dir/picy.y" >actual
    "$bin/9" lex "$source_dir/picl.l"
    set -- y.tab.c lex.yy.c
    for source in arcgen blockgen boxgen circgen for input linegen main misc movegen pltex print symtab tex textgen; do
        set -- "$@" "$source_dir/$source.c"
    done
    cc -w -std=gnu99 -I. -I"$source_dir" -I"$PLAN9/include" "$@" -lm -o tpic
    cat >figure <<'FIG'
.PS
box "test"; arrow; circle radius 0.2
.PE
.PS
x = 0.5
line up x then right 1.25
ellipse "value"
.PE
FIG
    "$PLAN9/bin/tpic" <figure >expected
    ./tpic <figure >actual
    cmp expected actual
fi
