"""Check C beautifier layout against plan9port through both entry points."""
from pathlib import Path
import os
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/cb"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(example, *options):
    def run(*command):
        result = subprocess.run([*command, *options], input=example.encode(),
                                capture_output=True, timeout=20)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for command in ((nine, "cb"), (nine.with_name("cb"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((example, command, options, expected, actual))


examples = [
    'int x',
    'int a;int b',
    'void f()',
    'void f(){foo()',
    'void f(){x();y',
    'int a[2]',
    'int a[x[i+1] * 2];\n',
    'int f(){x[ i + 1 ]=y[a[b+2]]*3;}\n',
    'struct S{unsigned x: 2,y : 3;int :4;};\n',
    'int x;\nint y[',
    'int a[b[c[d]];',
    'int a[1;\n',
    'int a;char *s="x',
    'void f(){printf("foo',
    'char *s="abc\nx',
    "'a",
    'char *s="foo"',
    '// trailing spaces   ',
    '/* unfinished',
    '#define foo',
    '#foo\\\nbar',
    'int a;\n#define X 2',
    'void f(){\n#define Z 2',
    'int f(){}\n#define Z 2',
    '',
    '  \n\t\n',
    '\n\nint a; \n\nint b;\n\n\n',
    'int a;   ',
    'int a;\r\nint b;\r\n',
    'void f(){\r\n x();\r\n}\r\n',
    'int\fx;\vint\vy;\f\n',
    'int f(){x\r=\ry;}\n',
    'void f(){x   =   1;y\t+=\t2;x \t= \ty;}\n',
    'void f(){foo(  x  ,  y  );z=x  .  y;}\n',
    'void f(){x ++  ;x =   -  i;}\n',
    'void f(){x}\n',
    'void f(){if(x){y  }}\n',
    'void f(){if(x){y\n}}\n',
    'struct S{int x};\n',
    'int f()  {   \n x();   \n }   \n\n\n\n',
    'int f(){\nint a,\n b,\n c;\n}',
    'int f(){\nint a =\n x+y;\n}',
    'int f(){\nint a = x\n + y;\n}',
    'int f(){\nx=\n y+\n z;\n}',
    'int f()\n{\nx=\n y+\n z;\n}',
    'typedef struct Foo\n{int a;}\nFoo;\n',
    'int f(){struct A\n*a;}',
    'int a[]={{1}};\n\n\n',
    'int a[]={1};\n\n\n',
    'int a[]={{1}};\n\nint b;\n',
    'int a[2][2][2]={{{1,2},{3,4}},{{5,6},{7,8}}};\n',
    'int a[]={{{{1},{2}},{{3},{4}}}};\n',
    'int a[]={{1,{2,3}},{4,{5,6}}};\n',
    'int a[]={1,{2,3}};\n',
    'int a[]={{1,2},3};\n',
    'void f(){int a[]={{{1,2},{3,4}},{{5,6},{7,8}}};foo();}\n',
    'typedef enum E{A,B,C} E;\n',
    'typedef enum{A,B,C}E;\n',
    'typedef struct S{int a;}*P;\n',
    'typedef struct S {struct S*next;int n;} S, *Sp;\n',
    'typedef struct T T;struct T{T*next;int v;};T a[]={{0,1},{0,2}};\n',
    'typedef union{char*x;int i;}U;\n',
    'typedef void (*Fn)(void*);\n',
    'typedef  unsigned   long  int   U;U *p;U*q;\n',
    'int a[]={1,2,3};\n',
    'int a[][2]={{1,2},{3,4}};\n',
    'struct S {int x;int y;};\nstruct S a[]={{1,2},{3,4}};\n',
    'char *x[]={"a","b","c",0};\n',
    'unsigned long x;char *p;long long *f(int a, int b){return a*b;}\n',
    'int main(int argc,char **argv){return 0;}\n',
    'void f(){int a[]={1,2};if(a[0])x++;else y--;}\n',
    'void f(){if(a)if(b)x++;else y--;else z--;}\n',
    'void f(){for(i=0;i<n;i++)x+=a[i];}\n',
    'void f(){do{x++;}while(x<5);}\n',
    'void f(){switch(x){case 1:y=1;break;case 2:case 3:y++;break;default:return;}}\n',
    'void f(){x=1;/* hi */y=2;}\n',
    'void f(){/* hi */ x=1;}\n',
    'void f(){x=1; // hi\ny=2;}\n',
    'void f(){a=x?x:y;do x++;while(x<5);}\n',
    'void f(){goto end;end:return;}\n',
    'void f(){y=foo(a,\nb,\nc);}\n',
    'void f(){int *p;x=*p;y=&x;z=(int)-x;return -x;}\n',
    'void f(){if(a&&b||c)z=1;else if(y)z=2;else z=3;}\n',
    'void f(){\n#ifdef OK\nx=1;\n#endif\ny=2;\n}\n',
    'typedef struct A{int a;char *s;}A;\n',
    'struct Node {struct Node *next;char *text;};\n',
    'enum {A=1,B,C};\n',
    'void f(){if(x){y();}else if(z){a();}else{b();}}\n',
    'void f(){x = a + b + c + d + e + f + g + h + i + j + k;}\n',
    'int f(){\n\t/* first\n\t * second */\n\tx=1;\n}\n',
    'int f(){x++;/* comment */}\n',
    'static int pairs[][2] = {\n{1, 2},\n{3, 4},\n};\n',
    '#include <u.h>\nint f(int a,int b){if(a){x=1;y=2;}else{x=3;}return a+b;}\nvoid g(){puts("};");return;}\n',
]

for source in examples:
    check(source)
    check(source, "-s")
    check(source, "-j")
    check(source, "-s", "-l40")

nested = "void f(){if(a){if(b){if(c){if(d){x++;}}}}}\n"
check(nested, "-l40")
check(nested, "-s", "-l", "40")
