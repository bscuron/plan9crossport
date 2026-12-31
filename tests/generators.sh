#!/bin/sh
# Exercise generated scanners and parsers with the platform C compiler.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/scanner.l "$tmp"/lex.yy.c "$tmp"/scanner "$tmp"/copy.c "$tmp"/calc.y "$tmp"/calc.tab.c "$tmp"/calc.tab.h "$tmp"/calc.output "$tmp"/calc "$tmp"/numbers.l "$tmp"/tokens.c "$tmp"/expected "$tmp"/actual; rmdir "$tmp"' EXIT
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
            rm -f expected actual
        fi
    done
fi
