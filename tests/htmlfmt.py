"""Check HTML layout against plan9port through both entry points."""
from pathlib import Path
import os
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/htmlfmt"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(example, *options):
    def run(*command):
        result = subprocess.run([*command, *options], input=example.encode(),
                                capture_output=True, timeout=20)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for command in ((nine, "htmlfmt"), (nine.with_name("htmlfmt"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((example, command, options, expected, actual))


examples = [
    'before<table><tr><td>1</td><td>2</td></tr><tr><td>three</td></tr></table>after',
    '<p>one</p><table><caption>caption</caption><tr><th>A</th><td>x</td></tr></table>two',
    'a<table><tr><td>b<table><tr><td>c</td></tr></table>d</td><td>e</td></tr></table>f',
    'a<form action="foo">b<input name="n" value="v">c<input type=hidden name=x>d</form>e',
    'a<form><select><option>one<option>two</select>c<textarea>body text</textarea>z</form>e',
    'a<input name=x> b<textarea>text</textarea>c',
    '<form><input type=checkbox> check <input type=radio> radio <input type=submit></form>',
    'a<form>1<button>click</button>2<label>name <input name=x></label>3</form>b',
    'a<form><select name="f"><option>first</option><option>second</option></select> b <textarea name="f">hello\nworld</textarea></form>c',
    'one<br>two<br><br>three<br>four<br>',
    'before<hr>after<hr>',
    'a<pre>  one  two\n\n   three\tfour\n</pre>b',
    '<ol start="4"><li>first<li>second<ul><li>a<li>b</ul></ol>after',
    '<ol type="A"><li>first<li value="9">second<li>third</ol>',
    '<dl><dt>term<dd>definition<dt>other<dd>something</dl>',
    'a<blockquote>quote</blockquote>b<address>hi</address>c',
    '<a href="p">link <b>bold</b> words</a> after',
    '<a name="anchor">title</a> <a href="#anchor">here</a>',
    'one <img src="img.png" alt="test"> two <img alt=x> end',
    'a<a href="p"><img src="img.png"></a>b',
    'before<p>text &amp; &quot;quoted&quot; &nbsp; word&#33;</p>after',
    '<title>title</title><style>Style</style><script>x</script>body',
    '<a href="a>b&bad;>c" title="d>e">x</a>',
    '<a href="a&bad;>b&bad;\nc">x</a>',
    'before<a href="a>b&bad;',
    'before<script>x</!oops',
    'before<script>x</!--unfinished',
    'before<script>x</!--comment>y-->z</script>after',
    'before<script>x</!--fallback>y',
    '<p>hello, <strong>world</strong>!</p><p>goodbye.</p>',
    'before<div>one <div>two</div>three</div>after',
    'alpha <a href="foo">x</a>.<a href="/bar">y</a>, <a href="https://other/page">z</a>',
    'a <form><input type="text" value=x><input type=hidden><input type=password></form> b',
    'one<br><br><br>two',
    'text<form></form>end',
    '<hr>text<hr>',
    '<pre>line1\nline2\n\nline3\n</pre>',
    'text<table><tr><td></td><td>data</td></tr></table>end',
    'foo&nbsp;bar&#160;baz&nbsp;.',
    'a <b>b</b>c<i>d</i>!e',
    'a <img src="x" align=left>b',
    'a<ol><li>one</li><li>two</li></ol>end',
    'a<dl><dt>Name</dt><dd>description</dd></dl>b',
    '<p>top</p><h1>heading</h1><p>bottom</p>',
    '<ol type="I" start="4"><li>A<li>B<li>C</ol>',
    '<ol type="i" start="9"><li>A<li>B<li>C</ol>',
    '<ul type="square"><li>X<li type="circle">Y<li>Z</ul>',
    '<ol><li>Outer<ol><li>child<li>child</ol><li>Outer</ol>',
    'a<li>x<li>y',
    '<form><input type=image src=x><input type=image><input type=checkbox name=z><input type=radio name=x><input type=radio name=x value=1></form>',
    '<img src=x align=left>foo',
    '<p>a</p><img src=x align=right>foo<br>z',
    'a<caption>caption</caption>b',
    'a<menu><li>x<li>y</menu>b',
]

for data in examples:
    check(data)
    check(data, "-a")
    check(data, "-u", "https://host/dir/page", "-w15")

check("", "-l0")
check("", "-u")
check("", "-X")
check("", "/absent-test-case-831.html")

# These are strings for the formatter only. The original accepts a fixed
# scheme list, strips the last path component and does no URL normalization.
links = ('<a href="x">x</a> <a href="custom://other">c</a> '
         '<a href="ftp://h">ftp</a> <a href="mailto:b@a">m</a> '
         '<img src="/absolute"> <img src="file:///local">')
for base in ("https://host/dir//file", "http://host?x=y", "custom://host/dir/file",
             "http://user@host:8080", "https://[::1]/path", "HTTP://host/name",
             "ftp://a-b.c_d:90/dir/page", "gopher://host..part", "news://host"):
    check(links, "-u", base, "-w1000")

for length in ("010", "0x8", "09", "2147483648", "4294967304", "-5", "+8x"):
    check("1234 5678 abc", "-w" + length)
    check("1234 5678 abc", "-l", length)

for listing in (
    '<ol start=3><li>A<li>B<ol type=a><li>nested<li>next</ol>here<li>C</ol>done',
    '<ol start="x"><li>foo<li value="8foo">bar</ol>',
    '<ol><li type=a>A<li>B</ol><li>C',
    '<ol type=A start=-2><li>negative<li value=27>hi<li>there</ol>',
    '<ol><li>one<ul><li>sub<li>sub2</ul><li>two</ol>',
    '<a href=x><ol><li>foo<li>bar</ol></a>',
    '<ol>' + '<li>item' * 43 + '</ol>',
):
    check(listing)
    check(listing, "-a")

for markup in (
    '<a href="a b &amp; c">one <i>two</i></a><img src="x y">',
    '<a href=x><hr>text</a>',
    '<a href=x><img src=i align=left>text</a>',
    '<a href=x><table><tr><td>word<td>text</table>after</a>',
    '<a href=x><br>one<br>two</a>',
    '<a href=x><form><input type=hidden><input name=q></form></a>',
    'a<pre>one\ttwo\nthree\n\nfour</pre>end',
    'one ' + 'x' * 205 + ' end',
    'abc &#256; &#289; &#300; def',
):
    check(markup, '-a', '-w13')
    check(markup, '-u', 'https://host/dir/file', '-w60')
