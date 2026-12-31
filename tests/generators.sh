#!/bin/sh
# Exercise generated scanners and parsers with the platform C compiler.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/scanner.l "$tmp"/lex.yy.c "$tmp"/scanner "$tmp"/copy.c; rmdir "$tmp"' EXIT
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
