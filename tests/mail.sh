#!/bin/sh
# Offline fixtures only. Stub all browser and terminal launches.
set -eu
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH"
export BROWSER="$tmp/browser"
export LOG="$tmp/log"
cat >"$BROWSER" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$LOG"
STUB
chmod +x "$BROWSER"
cp "$BROWSER" "$tmp/9term"
cp "$BROWSER" "$tmp/open"
MAILER=browser "$nine" wmail test@example.invalid
grep -q '^mailto:test@example.invalid$' "$LOG"
MAILER='test-mailer -r' "$nine" wmail user@example.invalid
printf '%s\n' test-mailer -r user@example.invalid >"$tmp/expected"
cmp "$tmp/expected" "$LOG"
printf 'Subject: =?utf-8?Q?Caf=C3=A9?=\n' | "$nine" upas/unesc >"$tmp/result"
printf 'Subject: Café\n' >"$tmp/expected"
cmp "$tmp/expected" "$tmp/result"
mkdir "$tmp/msg"
cat > "$tmp/msg/rawunix" <<'MESSAGE'
From local Fri Dec 25 00:00:00 2026
Subject: =?UTF-8?B?SGVsbG8=?=
Content-Type: multipart/alternative; boundary="test"

--test
Content-Type: text/html

<p>other</p>
--test
Content-Type: text/plain
Content-Transfer-Encoding: quoted-printable

One=20message.
--test--
MESSAGE
"$nine" upas/msgcat "$tmp/msg" > "$tmp/result"
grep -q '^Subject: Hello$' "$tmp/result"
grep -q '^multipart/alternative$' "$tmp/result"
! grep -q 'other' "$tmp/result"
"$nine" msgcat - <"$tmp/msg/rawunix" >"$tmp/again"
cmp "$tmp/result" "$tmp/again"
printf 'Content-Type: text/html\n\n<p>first</p><!--cut-->\n<b>second</b>\n' |
    "$nine" upas/msgcat - >"$tmp/html"
printf 'Content-Type: text/html\n\n<p>first</p><!--cut-->\nfirst\nsecond\n<p></p><b></b>\n' >"$tmp/expected"
cmp "$tmp/html" "$tmp/expected"
printf 'Content-Type: multipart/related; boundary=b\n\n--b\nContent-Type: text/plain\n\nhello\n--b--\n' |
    "$nine" upas/msgcat - >"$tmp/related"
grep -q '^hello$' "$tmp/related"
(
    export NAMESPACE="$tmp"
    cp "$tmp/msg/rawunix" "$tmp/msg/inbox"
    "$(dirname "$nine")/upas/fs" -s -f "$tmp/msg/inbox" &
    server=$!
    trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true' EXIT
    i=0
    while [ ! -S "$tmp/upasfs" ]; do
        i=$((i + 1))
        [ "$i" -lt 100 ] || exit 1
        sleep 0.05
    done
    # fs.c returns subject822 directly for subject. The header and info
    # readers perform RFC 2047 conversion separately.
    test "$("$nine" 9p read upasfs/mbox/1/subject)" = '=?UTF-8?B?SGVsbG8=?='
    "$nine" 9p read upasfs/mbox/1/header | grep -q '^Subject: Hello$'
    "$nine" 9p read upasfs/mbox/1/info | grep -q '^Hello$'
    test "$("$nine" 9p read upasfs/mbox/1/2/body)" = 'One message.'
    "$nine" upas/msgcat upasfs/mbox/1 > "$tmp/remote"
    cmp "$tmp/result" "$tmp/remote"
    printf "1.2p\nq\n" | "$nine" upas/nedmail -S upasfs >"$tmp/remote-display"
    grep -q "One message." "$tmp/remote-display"
    printf '1s\n1h\n1.2s %s\nq\n' "$tmp/part" | "$nine" upas/nedmail -S upasfs >"$tmp/remote-save"
    grep -q "1   H s " "$tmp/remote-save"
    cmp "$tmp/msg/rawunix" "$tmp/msg/stored"
    head -1 "$tmp/msg/rawunix" >"$tmp/expected"
    printf 'Content-Type: text/plain\nContent-Transfer-Encoding: quoted-printable\n\nOne=20message.\n\n' >>"$tmp/expected"
    cmp "$tmp/expected" "$tmp/part"
    # Directory numbers survive a deletion. -n uses them as addresses,
    # while -r still numbers the remaining messages consecutively.
    printf 'From two Fri Dec 25 00:01:00 2026\nSubject: second\n\ntwo\n' >>"$tmp/msg/inbox"
    sed 's/^Subject:.*/Subject: third/' "$tmp/msg/stored" >"$tmp/msg/third"
    cat "$tmp/msg/third" >>"$tmp/msg/inbox"
    printf refresh | "$nine" 9p write upasfs/mbox/ctl
    printf 'delete mbox 2' | "$nine" 9p write upasfs/mbox/ctl
    printf '2=\n1+=\n$-=\n1,3=\ng/^3/=\n3.2p\n.=\nq\n' |
        "$nine" upas/nedmail -nrSupasfs >"$tmp/natural"
    printf '2 messages\n: !address\n: 3\n: 1\n: 1\n3\n: 3\n: One message.\n3.2: 2\n3.2: ' | cmp - "$tmp/natural"
    # -s assigns ID 1 even under -n, while keeping server ID 3 for saves.
    printf '=\n3=\n1s singleton\nq\n' | "$nine" upas/nedmail -nSupasfs -s mbox/3 >"$tmp/single"
    grep -q '^One message.1: 1$' "$tmp/single"
    grep -q '^1: !address$' "$tmp/single"
    cmp "$tmp/msg/third" "$tmp/msg/singleton"
    printf '=\n$=\n2=\nq\n' | "$nine" upas/nedmail -Supasfs -smbox/3/2 >"$tmp/part-address"
    printf 'One message.1.2: 2\n1.2: 1\n1.2: !address\n1.2: ' | cmp - "$tmp/part-address"
    # The singleton command loop rejects i. Synchronizing with y picks
    # up later IDs without losing the current MIME part.
    printf 'i\ny\ng=\nq\n' | "$nine" upas/nedmail -Supasfs -smbox/1/2 >"$tmp/incorporate"
    printf 'One message.1.2: !illegal command\n1.2: 1 new message\n2.2: 1\n2\n2.2: ' | cmp - "$tmp/incorporate"
    printf 'y\ni\ng=\nq\n' | "$nine" upas/nedmail -nSupasfs -smbox/1/2 >"$tmp/incorporate"
    printf 'One message.1.2: 1 new message\n1.2: !illegal command\n1.2: 1\n3\n1.2: ' | cmp - "$tmp/incorporate"
    ln -s "$tmp/upasfs" "$tmp/mail"
    printf 'q\n' | "$nine" upas/nedmail -s mbox/3/2 >"$tmp/default-service"
    printf 'One message.1.2: ' | cmp - "$tmp/default-service"
    printf 'q\n' | "$nine" upas/nedmail -S upasfs -s mbox/3/4 >"$tmp/missing"
    printf 'no message\n' | cmp - "$tmp/missing"
    printf '2=\n3=\nq\n' | "$nine" upas/nedmail -rSupasfs >"$tmp/dense"
    printf '2 messages\n: 2\n: !address\n: ' | cmp - "$tmp/dense"
    sed 's/One=20message/Archive=20message/' "$tmp/msg/stored" >"$tmp/msg/saved"
    printf 'open saved archive' | "$nine" 9p write upasfs/ctl
    printf '1.2p\n1s copy\nq\n' | "$nine" upas/nedmail -S upasfs -farchive >"$tmp/archive"
    grep -q '^1 message$' "$tmp/archive"
    grep -q 'Archive message.' "$tmp/archive"
    printf 'q\n' | "$nine" upas/nedmail -S upasfs -s archive/1/2 -f mbox >"$tmp/direct"
    printf 'Archive message.1.2: ' | cmp - "$tmp/direct"
    cmp "$tmp/msg/saved" "$tmp/msg/copy"
    printf '1.2d\nh\nu\n1d\nx\n' | "$nine" upas/nedmail -nSupasfs >"$tmp/discard"
    grep -q '1: 1   Hd ' "$tmp/discard"
    cat "$tmp/msg/rawunix" "$tmp/msg/third" | cmp - "$tmp/msg/inbox"
    printf '1.2d\ny\n=\nq\n' | "$nine" upas/nedmail -nSupasfs >"$tmp/commit"
    printf '2 messages\n: 1: !1 message deleted\n3: 3\n3: ' | cmp - "$tmp/commit"
    cmp "$tmp/msg/third" "$tmp/msg/inbox"
    printf '1d\n' | "$nine" upas/nedmail -Supasfs -farchive >"$tmp/direct"
    test ! -s "$tmp/msg/saved"
)
printf 'q\n' | "$nine" upas/nedmail -s "$tmp/msg/rawunix" >"$tmp/local-single"
grep -q '^One message.$' "$tmp/local-single"
mkdir "$tmp/save" "$tmp/save/out"
printf 'From local Fri Dec 25 00:00:00 2026\nContent-Type: text/plain; name="sub/part.txt"\nContent-Transfer-Encoding: quoted-printable\n\nbody=21' >"$tmp/save/mbox"
printf 'old contents much longer' >"$tmp/save/overwrite"
printf '1w overwrite\n1h\n1w\n1w %s\n1s\n1s %s\n1s %s\nq\n' "$tmp/save/out" "$tmp/save/newbox" "$tmp/save/newbox" |
    "$nine" upas/nedmail -f "$tmp/save/mbox" >"$tmp/save/log"
printf 'body!' >"$tmp/expected"
cmp "$tmp/expected" "$tmp/save/overwrite"
cmp "$tmp/expected" "$tmp/save/part.txt"
cmp "$tmp/expected" "$tmp/save/out/part.txt"
cmp "$tmp/save/mbox" "$tmp/save/stored"
( cat "$tmp/save/mbox"; printf '\n\n'; cat "$tmp/save/mbox"; printf '\n\n' ) > "$tmp/expected"
cmp "$tmp/expected" "$tmp/save/newbox"
grep -q "1     s " "$tmp/save/log"
grep -Fq "!saved in $tmp/save/part.txt" "$tmp/save/log"
printf 'keep' >"$tmp/save/part.txt"
printf '1w\n1s\nq\n' | "$nine" upas/nedmail -f "$tmp/save/mbox" >"$tmp/log" 2>"$tmp/err"
test "$(cat "$tmp/save/part.txt")" = keep
( cat "$tmp/save/mbox"; printf '\n'; cat "$tmp/save/mbox" ) > "$tmp/expected"
cmp "$tmp/expected" "$tmp/save/stored"
# f derives a local folder name from the sender. Every mailbox here
# lives under the fixture, including the symlink target.
mkdir "$tmp/file"
printf 'From a Fri Dec 25 00:00:00 2026\nFrom: Sender <host!abc/def@example.invalid>\n\nfirst\n' >"$tmp/file/one"
printf 'From b Fri Dec 25 00:00:00 2026\nFrom: forward@example.invalid\n\nsecond\n' >"$tmp/file/two"
cat "$tmp/file/one" "$tmp/file/two" >"$tmp/file/inbox"
printf 'f\n1f arg\n1f\n2f\n1h\n=\nq\n' | "$nine" upas/nedmail -rf "$tmp/file/inbox" >"$tmp/file/log" 2>"$tmp/file/errors"
grep -q "^: !f doesn't take an argument$" "$tmp/file/log"
grep -q "^!won't overwrite forward$" "$tmp/file/errors"
grep -q '1: 1     s ' "$tmp/file/log"
test ! -e "$tmp/file/forward"
( cat "$tmp/file/one"; printf '\n' ) | cmp - "$tmp/file/abc_def"
mkdir "$tmp/file/f"
printf '1,2f\n1f\nq\n' | "$nine" upas/nedmail -rf "$tmp/file/inbox" >"$tmp/file/log"
( cat "$tmp/file/abc_def" "$tmp/file/abc_def" ) | cmp - "$tmp/file/f/abc_def"
( cat "$tmp/file/two"; printf '\n' ) | cmp - "$tmp/file/f/forward"
printf 'keep' >"$tmp/file/f/forward"
mv "$tmp/file/f/abc_def" "$tmp/file/original"
ln -s "$tmp/file/original" "$tmp/file/f/abc_def"
printf '1,2f\nq\n' | "$nine" upas/nedmail -rf "$tmp/file/inbox" >"$tmp/file/log" 2>"$tmp/file/errors"
test "$(cat "$tmp/file/f/forward")" = keep
cat "$tmp/file/abc_def" "$tmp/file/abc_def" | cmp - "$tmp/file/original"
# helpcmd returns the selected part, including the top for address zero.
printf '1.2help\n=\n0help\n=\nhelp extra\nq\n' |
    "$nine" upas/nedmail -f "$tmp/msg/rawunix" >"$tmp/help"
grep -Fqx ': Commands are of the form [<range>] <command> [args]' "$tmp/help"
grep -Fqx '"        print a quoted version of msg' "$tmp/help"
grep -Fqx '1.2: 2' "$tmp/help"
grep -Fqx '1.2: Commands are of the form [<range>] <command> [args]' "$tmp/help"
grep -Fqx ': 0' "$tmp/help"
grep -Fqx ": !help doesn't take an argument" "$tmp/help"
# Compare nedmail's reply and forwarding argv with rcmd, acmd and
# mcmd. The private stub only logs arguments and never sends mail.
(
    export PLAN9="$tmp/replies"
    mkdir "$PLAN9"
    export PLAN9_MAIL_MARSHAL="$PLAN9/capture"
    unset FAIL_MAILER
    cat >"$PLAN9_MAIL_MARSHAL" <<'STUB'
#!/bin/sh
test -z "$FAIL_MAILER" || exit 1
printf '[%s]' "$@" >>"$PLAN9/log"
printf '\n' >>"$PLAN9/log"
STUB
    chmod +x "$PLAN9_MAIL_MARSHAL"
    cat >"$PLAN9/box" <<'MESSAGE'
From alice Fri Dec 25 00:00:00 2026
From: Alice <alice>
Reply-To: "a b"@example.invalid
To: Bob <bob>, carol
Cc: dave
Subject: draft test
Content-Type: multipart/mixed; boundary=a

--a
Content-Type: text/plain

first
--a
Content-Type: text/plain

second
--a--
MESSAGE
    "$nine" upas/nedmail -f "$PLAN9/box" >"$PLAN9/out" 2>"$PLAN9/err" <<'COMMANDS'
0m extra
1M
1.2r extra
1R extra
1A extra
1a extra
1m extra
1.2M extra
q
COMMANDS
    grep -q '^: !address$' "$PLAN9/out"
    grep -q '^!usage: M list-of addresses$' "$PLAN9/err"
    grep -q "^: : !$PLAN9_MAIL_MARSHAL -s 'Re: draft test' -R mbox/1/2 extra '\"a b\"@example.invalid'$" "$PLAN9/out"
    cat <<'ARGS' | cmp - "$PLAN9/log"
[-s][Re: draft test][-R][mbox/1/2][extra]["a b"@example.invalid]
[-s][Re: draft test][-R][mbox/1][-t][message/rfc822][-A][mbox/1/raw][extra]["a b"@example.invalid]
[-s][Re: draft test][-t][message/rfc822][-A][mbox/1/raw][extra][alice][bob][carol][dave]
[-s][Re: draft test][extra][alice][bob][carol][dave]
[-t][message/rfc822][-A][mbox/1/raw][-n][extra]
[-t][mime][-A][mbox/1/2/raw][extra]
ARGS
    cp "$PLAN9/box" "$PLAN9/original"
    printf '1dm extra\nq\n' | FAIL_MAILER=1 "$nine" upas/nedmail -f "$PLAN9/box" >"$PLAN9/out" 2>"$PLAN9/err"
    grep -q '^mailer failed' "$PLAN9/err"
    cmp "$PLAN9/box" "$PLAN9/original"
    printf '1dr\nq\n' | PLAN9_MAIL_MARSHAL=relative "$nine" upas/nedmail -f "$PLAN9/box" >"$PLAN9/out"
    grep -q '^: !mailer unavailable$' "$PLAN9/out"
    cmp "$PLAN9/box" "$PLAN9/original"
    sed 's/Subject: draft test/Subject: RE: test/' "$PLAN9/original" >"$PLAN9/box"
    printf '1rf\n1Rf\nq\n' | "$nine" upas/nedmail -f "$PLAN9/box" >"$PLAN9/out"
    tail -2 "$PLAN9/log" >"$PLAN9/filed"
    cmp "$PLAN9/filed" - <<'ARGS'
[-s][RE: test][-R][mbox/1][-F]["a b"@example.invalid]
[-s][RE: test][-R][mbox/1][-F][-t][message/rfc822][-A][mbox/1/raw]["a b"@example.invalid]
ARGS
    test -s "$PLAN9/alice"
    sed 's/^Reply-To:.*/Reply-To: -option/' "$PLAN9/original" >>"$PLAN9/box"
    : >"$PLAN9/log"
    printf '1r\n1.2M extra\nq\n' | "$nine" upas/nedmail -f "$PLAN9/box" >"$PLAN9/out"
    grep -q '^: !invalid address$' "$PLAN9/out"
    printf '[-t][mime][-A][mbox/2/2/raw][extra]\n' | cmp - "$PLAN9/log"
    printf 'Subject: orphan\n\nbody\n' >"$PLAN9/orphan"
    printf '1r\nq\n' | "$nine" upas/nedmail -f "$PLAN9/orphan" >"$PLAN9/out"
    grep -q '^: !no reply address$' "$PLAN9/out"
)
# Capture rc arguments and pipeline bytes privately. Nothing in the
# message or command text is interpreted by the capture program.
(
    export PLAN9="$tmp/commands"
    mkdir -p "$PLAN9/bin"
    cat >"$PLAN9/bin/rc" <<'RC'
#!/bin/sh
test "$1" = -c || exit 1
printf '[%s]\n' "$2" >>"$PLAN9/args"
case "$2" in
    'reader input ') IFS= read -r line; printf '%s' "$line" >"$PLAN9/input";;
    'body ') cat >"$PLAN9/body";;
    'raw ') cat >"$PLAN9/raw";;
esac
RC
    chmod +x "$PLAN9/bin/rc"
    "$nine" upas/nedmail -f "$tmp/msg/rawunix" >"$PLAN9/out" <<'COMMANDS'
!reader    input
test input
|
||cmd
1.2|body
1|| raw
=
!!oops
q
COMMANDS
    printf '[reader input ]\n[body ]\n[raw ]\n' | cmp - "$PLAN9/args"
    printf 'test input' | cmp - "$PLAN9/input"
    printf 'One message.' | cmp - "$PLAN9/body"
    cmp "$tmp/msg/rawunix" "$PLAN9/raw"
    printf '1 message\n: !\n: !usage: | cmd\n: !address\n: !\n1.2: !\n1: 1\n1: !illegal command\n1: ' | cmp - "$PLAN9/out"
)
# Capture attachment requests in a private file. No viewer or plumb rules.
(
    export NAMESPACE="$tmp"
    cat >"$tmp/attachments" <<'MESSAGE'
Content-Type: multipart/mixed; boundary=z

--z
Content-Type: text/plain

first
--z
Content-Type: image/jpeg
Content-Disposition: attachment; filename="../../other.png"

private
--z
Content-Type: application/pdf

private
--z
Content-Type: application/octet-stream; name=file.jpg

private
--z--
MESSAGE
    printf '1.2p\nq\n' | "$nine" upas/nedmail -f "$tmp/attachments" >"$tmp/no-plumber"
    grep -q 'cannot display messages of type image/jpeg' "$tmp/no-plumber"
    "$nine" ramfs -S plumb &
    server=$!
    trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true' EXIT
    i=0
    while [ ! -S "$tmp/plumb" ]; do
        i=$((i + 1))
        [ "$i" -lt 100 ] || exit 1
        sleep 0.05
    done
    "$nine" 9p create plumb/send
    printf '1p\n1.2p\n1.3p\n1.4p\nq\n' | "$nine" upas/nedmail -f "$tmp/attachments" >"$tmp/viewers"
    grep -q 'using plumber to display message of type image/jpeg' "$tmp/viewers"
    grep -q 'using plumber to display message of type application/pdf' "$tmp/viewers"
    grep -q 'cannot display messages of type application/octet-stream' "$tmp/viewers"
    printf 'mail\nimage\n\ntext\n\n17\nmbox/1/2/body.jpgmail\npostscript\n\ntext\n\n17\nmbox/1/3/body.pdf' >"$tmp/expected"
    "$nine" 9p read plumb/send >"$tmp/frames"
    cmp "$tmp/expected" "$tmp/frames"
)
cat "$tmp/msg/rawunix" >"$tmp/mbox"
cat >>"$tmp/mbox" <<'MESSAGE'
From two Tue Dec 29 00:00:00 2026
Subject: Another

Second message.
MESSAGE
cp "$tmp/mbox" "$tmp/delete"
printf '1d' | "$nine" upas/nedmail -f "$tmp/delete" >"$tmp/partial"
cmp "$tmp/mbox" "$tmp/delete"
printf '1,2d\n2u\nq\n' | "$nine" upas/nedmail -f "$tmp/delete" >"$tmp/remove"
cmp "$tmp/msg/rawunix" "$tmp/delete"
# dp marks the enclosing letter and prints the next sibling. Even
# when no sibling is left, the mark and current address remain.
cp "$tmp/mbox" "$tmp/combine"
printf '1.1dp\n1.2dp\n=\n1du\n2dp\n=\nq\n' | "$nine" upas/nedmail -rf "$tmp/combine" >"$tmp/combined"
printf '2 messages\n: One message.\n1.2: !address\n1.2: 2\n1.2: 1: !address\n2: 2\n2: !1 message deleted\n' | cmp - "$tmp/combined"
cmp "$tmp/msg/rawunix" "$tmp/combine"
cp "$tmp/mbox" "$tmp/combine"
printf '1dp extra\n2dz\n2dq extra\n1ds %s\nq\n' "$tmp/missing-dir/archive" |
    "$nine" upas/nedmail -rf "$tmp/combine" >"$tmp/combined" 2>"$tmp/save-error"
cmp "$tmp/mbox" "$tmp/combine"
grep -q "^: !p doesn't take an argument$" "$tmp/combined"
grep -q '^: !illegal command$' "$tmp/combined"
grep -q "^: !q doesn't take an argument$" "$tmp/combined"
grep -q "^!can't open" "$tmp/save-error"
printf 'g%%Second message%%ds %s\nq\n' "$tmp/combined-save" | "$nine" upas/nedmail -rf "$tmp/combine" >"$tmp/combined"
cmp "$tmp/msg/rawunix" "$tmp/combine"
grep -q '^Second message\.$' "$tmp/combined-save"
# Relative and regexp addresses, global selection, repeated expressions,
# and unsuccessful searches should not terminate the reader.
"$nine" upas/nedmail -r -f "$tmp/mbox" >"$tmp/search" <<'COMMANDS'
/Hello/=
//=
%Second message%=
g/Hello|Another/=
g%One=20message%=
1+=
$-=
1,2=
/missing/=
2,1=
0,1=
q
COMMANDS
printf '2 messages\n: 1\n: 1\n: 2\n: 1\n2\n: 1\n: 2\n: 1\n: 1\n2\n: !search\n: !null address range\n: 1\n: ' >"$tmp/expected"
cmp "$tmp/expected" "$tmp/search"
printf '2p\n?Hello?=\nq\n' | "$nine" upas/nedmail -r -f "$tmp/mbox" >"$tmp/reverse"
grep -q '^2: 1$' "$tmp/reverse"
# Unsigned zero names the mailbox root even inside a MIME part.
# Signed $ follows the address scope, and signed zero keeps the selection.
"$nine" upas/nedmail -f "$tmp/msg/rawunix" >"$tmp/root" <<'COMMANDS'
0.=
0.1.2=
0.$=
1.0=
1.0,1=
1.0.1.2=
1.0+2=
1.+$=
1.2+0=
1.0.2=
1.2p
+$=
.-$=
-=
-0=
q
COMMANDS
printf '1 message\n: 1\n: 2\n: 1\n: 0\n: 1\n: 2\n: 2\n: 2\n: 2\n: !address\n: One message.\n1.2: 1\n1.2: 1\n1.2: 1\n1.2: 2\n1.2: ' | cmp - "$tmp/root"
# Multipart locations persist in the prompt. A blank line advances to
# the next part, then to the next enclosing message when parts run out.
"$nine" upas/nedmail -r -f "$tmp/mbox" >"$tmp/parts" <<'COMMANDS'
1.1,1.2=
1.$=
2.1=
1.1p
+=

=

=
q
COMMANDS
grep -q '^: !no sub parts$' "$tmp/parts"
grep -q '^1.1: 2$' "$tmp/parts"
grep -q '^1.1: One message\.$' "$tmp/parts"
grep -q '^1.2: 2$' "$tmp/parts"
grep -q '^2: 2$' "$tmp/parts"
if grep -Eq '!address|!null address range' "$tmp/parts"; then exit 1; fi
printf '1"\nq\n' | "$nine" upas/nedmail -r -f "$tmp/mbox" >"$tmp/quoted"
printf '1"\nq\n' | "$nine" mail -rf"$tmp/mbox" -- >"$tmp/grouped"
cmp "$tmp/quoted" "$tmp/grouped"
printf '1"\nq\n' | "$nine" upas/nedmail -nrf "$tmp/mbox" >"$tmp/grouped"
cmp "$tmp/quoted" "$tmp/grouped"
grep -q '^> One message\.$' "$tmp/quoted"
if grep -q 'other' "$tmp/quoted"; then exit 1; fi
printf '1p\n2.2w %s\n2H\nq\n' "$tmp/body" | "$nine" mail -f "$tmp/mbox" >"$tmp/display"
grep -q '^2 messages$' "$tmp/display"
grep -q '^Second message\.$' "$tmp/display"
grep -q '2.1    text/html' "$tmp/display"
test "$(cat "$tmp/body")" = 'One message.'
printf '1P\nq\n' | "$nine" upas/nedmail -r -f "$tmp/mbox" >"$tmp/display"
grep -q 'One=20message' "$tmp/display"
printf 'From abc Wed\nTo: bob\nSubject: FREE!!!\n\nHello World! 123\n' | "$nine" upas/msgtok >"$tmp/tokens"
grep -q '^Subject\*FREE!!!$' "$tmp/tokens"
grep -q '^stem\*world$' "$tmp/tokens"
# ARGBEGIN consumes -r after the classifier is loaded. The token length
# uses Plan 9 atoi even for grouped flags and a hexadecimal argument.
printf 'first abc' >"$tmp/message"
"$nine" upas/msgtok -Dn0x4 -rmissing -- "$tmp/message" >"$tmp/got" 2>"$tmp/trace"
printf 'irst\nabc\n' >"$tmp/expected"
cmp "$tmp/expected" "$tmp/got"
printf 'f¦irst¦ ¦abc¦' | cmp - "$tmp/trace"
printf 'foo\377 xyz' | "$nine" upas/msgtok -D >"$tmp/got" 2>"$tmp/trace"
printf 'foo\nxyz\n' | cmp - "$tmp/got"
printf 'foo¦ ¦xyz¦' | cmp - "$tmp/trace"
if "$nine" upas/msgtok -n 2>"$tmp/trace"; then exit 1; fi
printf 'usage: msgtok [-D] [-r /mail/lib/classify.re] [file]\n' | cmp - "$tmp/trace"
printf '# hash table\n*nmsg*\t10 2000000000\nwork\t9 2000000000\nbuy\t1 2000000000\n' >"$tmp/good"
printf '# hash table\n*nmsg*\t10 2000000000\nwork\t1 2000000000\nbuy\t8 2000000000\n' >"$tmp/bad"
printf '# hash table\nbuy\t1\nunknown\t1\n' >"$tmp/tokens"
"$nine" upas/bayes -k "$tmp/good" "$tmp/bad" '~' "$tmp/tokens" >"$tmp/got"
printf '%s 0.615385 buy 0.888889 unknown 0.100000\n' "$tmp/bad" >"$tmp/expected"
cmp "$tmp/expected" "$tmp/got"
# ARGBEGIN takes the rest of a flag group as the maximum word count.
"$nine" upas/bayes -Dkm0x1 -- "$tmp/good" "$tmp/bad" '~' "$tmp/tokens" >"$tmp/got"
printf '%s 0.888889 buy 0.888889\nbuy 0.888889\n' "$tmp/bad" | cmp - "$tmp/got"
"$nine" upas/bayes -km -1 "$tmp/good" "$tmp/bad" '~' "$tmp/tokens" >"$tmp/got"
printf '%s 0.500000\n' "$tmp/good" | cmp - "$tmp/got"
if "$nine" upas/bayes -m33 2>"$tmp/trace"; then exit 1; fi
printf 'bayes: cannot keep more than 32 words\n' | cmp - "$tmp/trace"
printf '# hash table\nbuy\t 1\n' >"$tmp/broken"
if "$nine" upas/bayes "$tmp/good" '~' "$tmp/broken" 2>"$tmp/trace"; then exit 1; fi
printf 'bayes: bad hash table format\n' | cmp - "$tmp/trace"
"$nine" upas/addhash -o "$tmp/good" "$tmp/good" 1 "$tmp/bad" -1
printf '# hash table\nwork\t8 2000000000\n' >"$tmp/expected"
cmp "$tmp/expected" "$tmp/good"
(
    export HOME="$tmp/home"
    mkdir -p "$HOME/mail" "$tmp/box/1"
    cp "$tmp/msg/rawunix" "$tmp/box/1/rawunix"
    printf '# hash table\n' >"$HOME/mail/_prof.mbox"
    printf '# hash table\n' >"$HOME/mail/_prof.spam"
    "$nine" upas/spam "$tmp/msg"
    grep -q '^Subject\*Hello' "$HOME/mail/_prof.spam"
    "$nine" upas/unspambox "$tmp/box" > "$tmp/progress"
    grep -q '^Subject\*Hello' "$HOME/mail/_prof.mbox"
    status=0
    "$nine" upas/isspam "$tmp/msg" >"$tmp/verdict" || status=$?
    test "$status" = 1
    grep -q '^ok$' "$tmp/verdict"
)
(
    export HOME="$tmp/home"
    export PLAN9="$tmp/distribution"
    mkdir -p "$HOME/lib/face/48x48x2" "$HOME/lib/face/48x48x8" "$PLAN9/face"
    printf 'mail\\.example local\n' > "$HOME/lib/face/.machinelist"
    printf 'local/alice a/alice.1\nlocal/unknown u/fallback.1\n' > "$HOME/lib/face/48x48x2/.dict"
    printf 'local/alice a/alice.8\n' > "$HOME/lib/face/48x48x8/.dict"
    test "$("$nine" dblook alice server.mail.example)" = "$HOME/lib/face/48x48x8/a/alice.8"
    test "$("$nine" dblook bob mail.example)" = "$HOME/lib/face/48x48x2/u/fallback.1"
)
"$nine" faces -i -m "$tmp/mbox" -W 108x84 >"$tmp/faces"
"$nine" topng "$tmp/faces" >"$tmp/faces.png"
test -s "$tmp/faces.png"
(
    export PLAN9="$tmp/distribution" sysname=127.0.0.1
    mkdir -p "$PLAN9/mail/lib"
    printf 'names.local\n' >"$PLAN9/mail/lib/namefiles"
    printf 'group\tone two@example.invalid\nself\tself@127.0.0.1\n' >"$PLAN9/mail/lib/names.local"
    "$nine" upas/aliasmail Group SELF 'other%%21user' >"$tmp/got"
    printf 'one\ntwo@example.invalid\nlocal!self\nlocal!other!user\n' >"$tmp/expected"
    cmp "$tmp/expected" "$tmp/got"
)
(
    export PLAN9="$tmp/filter"
    mkdir -p "$PLAN9/log" "$PLAN9/mail/lib"
    : >"$PLAN9/log/mail"
    "$nine" upas/filter -h user "$tmp/default" '^Subject:' "$tmp/headers" < "$tmp/msg/rawunix"
    "$nine" upas/filter -b user "$tmp/default" 'One=20message' "$tmp/headers" < "$tmp/msg/rawunix"
    test "$(grep -c '^From local' "$tmp/headers")" = 2
    test ! -f "$tmp/default"
    printf 'From first Mon remote from outer\n>From user Tue remote from inner\nFrom next Wed\nFrom unfinished' |
        "$nine" upas/filter -- user "$tmp/default" '^inner!(.*)$' "$tmp/route-\\1"
    printf 'From inner!user Tue\nFrom: inner!user\n From next Wed\nFrom unfinished\n' | cmp - "$tmp/route-user"
    printf 'From: other\n\nBody\n' |
        upasname=local!owner "$nine" upas/filter user "$tmp/default" '^owner$' "$tmp/owner"
    grep -q '^From owner ' "$tmp/owner"
    test ! -f "$tmp/default"
    printf 'outer,inner\n' >"$tmp/filter/mail/lib/equivlist"
    printf 'From user@example.invalid Fri\nFrom: outer!inner!friend\n\nouter!body\n' |
        "$nine" upas/filter -h user "$tmp/default" '^From: friend$' "$tmp/equiv"
    printf 'From user@example.invalid Fri\nFrom: friend\n\nouter!body\n\n' | cmp - "$tmp/equiv"
    test ! -f "$tmp/default"
    # -b and MIME detection see the 64 KiB prefix only. m_escape
    # restarts at the beginning of each 4 KiB spill block.
    dd if=/dev/zero bs=4096 count=17 2>/dev/null | tr '\000' x >"$tmp/pad"
    {
        printf 'From sender@example.invalid Wed\n'
        cat "$tmp/pad"
        printf 'From café marker\n'
    } | TMPDIR="$tmp" "$nine" upas/filter -b user "$tmp/large" marker "$tmp/unexpected"
    test ! -f "$tmp/unexpected"
    {
        printf 'From sender@example.invalid Wed\nFrom: sender@example.invalid\n'
        cat "$tmp/pad"
        printf ' From café marker\n\n'
    } | cmp - "$tmp/large"
    # Invalid patterns terminate evaluation before opening a mailbox.
    if "$nine" upas/filter user "$tmp/default" '[' "$tmp/bad-rule" <"$tmp/msg/rawunix" 2>"$tmp/trace"; then exit 1; fi
    printf "regerror: malformed '[]'\n" | cmp - "$tmp/trace"
    test ! -f "$tmp/default"
    test ! -f "$tmp/bad-rule"
    # Redirecting a message still locks the default mailbox directory.
    mkdir -p "$tmp/normal" "$tmp/route/folder"
    printf 'From sender@example.invalid Wed\nSubject: hello\n\nbody\n' >"$tmp/input"
    printf 'older\n' >"$tmp/route/folder.tmp"
    "$nine" upas/filter host!reader "$tmp/normal/main" '^sender' "$tmp/route/folder" <"$tmp/input"
    test -f "$tmp/normal/L.mbox"
    test ! -f "$tmp/route/L.mbox"
    test ! -f "$tmp/normal/main"
    printf 'older\nFrom sender@example.invalid Wed\nFrom: sender@example.invalid\nSubject: hello\n\nbody\n\n' |
        cmp - "$tmp/route/folder.tmp"
    grep -F "error: used $tmp/route/folder.tmp" "$PLAN9/log/mail" >/dev/null
    grep -q ' delivered reader From sender@example.invalid Wed 21$' "$PLAN9/log/mail"
    if "$nine" upas/filter reader "$tmp/normal/main" '^sender' "$tmp/absent/box" <"$tmp/input" 2>"$tmp/trace"; then exit 1; fi
    printf "can't open mail file %s\\n" "$tmp/absent/box" | cmp - "$tmp/trace"
)
printf '\000\001\002' >"$tmp/bytes"
printf 'A café\n' | "$nine" upas/marshal -o "$tmp/draft" -s 'Offline' -C cc@example.invalid -t application/octet-stream -a "$tmp/bytes" recipient@example.invalid
grep -q '^Subject: Offline$' "$tmp/draft"
grep -q '^AAEC$' "$tmp/draft"
printf '1.2w %s\nq\n' "$tmp/extract" | "$nine" upas/nedmail -f "$tmp/draft" >"$tmp/log"
cmp "$tmp/bytes" "$tmp/extract"
printf 'To: offline@example.invalid\n\nHello\n' | "$nine" mail -o - -8 >"$tmp/preview"
grep -q '^Hello$' "$tmp/preview"
