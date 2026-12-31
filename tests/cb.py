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
    'unsigned long x;char *p;long long *f(int a, int b){return a*b;}\n',
    'int main(int argc,char **argv){return 0;}\n',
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
    'struct Node {struct Node *next;char *text;};\n',
    'void f(){if(x){y();}else if(z){a();}else{b();}}\n',
    'void f(){x = a + b + c + d + e + f + g + h + i + j + k;}\n',
    'int f(){\n\t/* first\n\t * second */\n\tx=1;\n}\n',
    'int f(){x++;/* comment */}\n',
    '#include <u.h>\nint f(int a,int b){if(a){x=1;y=2;}else{x=3;}return a+b;}\nvoid g(){puts("};");return;}\n',
]

for source in examples:
    check(source)
    check(source, "-s")
    check(source, "-j")
