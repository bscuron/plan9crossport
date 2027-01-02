"""Compare htmlfmt table ordering, cell scopes, frames and legacy markup."""
from pathlib import Path
import os
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/htmlfmt"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*cmd):
        result = subprocess.run([*cmd, *args], input=data.encode(),
                                capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for command in ((nine, "htmlfmt"), (nine.with_name("htmlfmt"),)):
        actual = run(*command)
        if actual != expected:
            raise AssertionError((data, args, expected, actual))


examples = [
    "pre<table></table>post",
    "pre<table>text<tr>more</tr></table>post",
    "before<table><caption>title</table>after",
    "before<table><caption>title<tr><td>cell</table>after",
    "before<table><caption>A<caption>B</caption>C</caption>D<td>E</table>after",
    "before<table><td>A<caption>B</caption>C<td>D</table>after",
    "before<table><td>A</caption>B<td>C</table>after",
    "before<table><caption>A<td>B</caption>C<td>D</table>after",
    "before<table><caption>A<table><td>inner</table>rest</table>after",
    "pre<table><caption>title</caption></table>post",
    "pre<table><caption>one</caption><caption>two</caption><td>three</table>post",
    "one<tr>two<td>three</td>four</tr></table>five",
    "pre<table>foo<tr>bar<td>one</td>baz<td>two</td></tr>more</table>post",
    "a<table><td>one<td>two",
    "a<table><td>hello</td>tail",
    "pre<table><td>A<td><ol><li>item<li>two</ol><td>after</table>post",
    "a<ol><li>one<table><td><li>two<td>three</table><li>four</ol>",
    "pre<table><td><pre>one\ntwo<td>three\nfour</table>post",
    "pre<table><td>first<p>second</p>third<td><p>para</p>four</table>post",
    "a<table><tr><th colspan=2>header<tr><td rowspan=2>left<td>right<tr><td>more</table>b",
    "a<table><td>one<table><tr><td>inner</td></tr></table>after<td>next</table>b",
    "a<table><td><table><td>inner</table>later<td>next</table>b",
    "a<table><td><a href=foo>one<td>two</a><td>three</table>b",
    "a<a href=link><table><td>x<td>y</table></a>c",
    "a<form><table><td><input name=x><td><input name=y></table></form>b",
    "a<table><td><div>one</div><td><div>two</div></table>b",
    "a<table><td>one</td></table><table><td>two</td></table>c",
    "a<center>center</center>b</br>c</hr>d",
    "a<noframes>fallback</noframes>b<noscript>plain</noscript>c",
    "a<frameset><frame></frameset>b",
    "a<frameset><frameset></frameset><noframes>hidden</noframes></frameset>b",
    "a<!-- </frameset> -->b",
    "a<script>text </frameset></script>b",
]
for align in ("left", "right", "center"):
    for cell in ("first", "<br>first", "<p>first", "<img src=icon>", ""):
        examples.append(f"before<table align={align}><td>{cell}<td>next</table>after")

for data in examples:
    check(data)
    check(data, "-a")
    check(data, "-u", "https://host/dir/page", "-l", "12")

# The reference can abort during isindex cleanup or on an empty prompt.
# Check the captured successful output and the port's empty-prompt fallback
# without repeating those crashes.
for data, args, expected in (
    (b"a<isindex>b", [], b"a\n\nIndex search terms:\n\nb\n"),
    (b"a<isindex>b", ["-a"], b"a\n\nIndex search terms: [formfield]\n\nb\n"),
    (b"a<isindex prompt='Search &amp; find:'>b", ["-u", "https://host/dir/page", "-l", "12"],
     b"a\n\nSearch &\nfind:\n[formfield]\n\nb\n"),
    (b'<isindex prompt="">', ["-a"], b"[formfield]\n"),
):
    for command in ((nine, "htmlfmt"), (nine.with_name("htmlfmt"),)):
        result = subprocess.run([*command, *args], input=data, capture_output=True,
                                check=True, timeout=10)
        assert (result.stdout, result.stderr) == (expected, b"")
