#!/bin/sh
# Local mbox operations only. No system mailbox or delivery programs.
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
NAMESPACE=$(mktemp -d)
export NAMESPACE
export HOME="$NAMESPACE" home="$NAMESPACE" PLAN9="$NAMESPACE"
cd "$NAMESPACE"
printf 'From a Mon Jan 02 01:02:03 UTC 2006\nMessage-ID: <one@example.invalid>\nSubject: first\n\none\n' >one
printf 'From b Tue Jan 03 01:02:03 UTC 2006\nMessage-ID: <%0300d>\nSubject: second\n\ntwo\n' 0 >two
cat one two >inbox
mkdir log
printf 'prior\n' >log/fs
PLAN9="$NAMESPACE" sysname=fixture "$bin/upas/fs" -bl -S mail -f inbox >biff &
pid=$!
trap 'kill "$pid" 2>/dev/null || :;wait "$pid" 2>/dev/null || :;cd /;rm -rf "$NAMESPACE"' EXIT
n=0
until test -S "$NAMESPACE/mail"; do
    n=$((n+1))
    test "$n" -lt 100
    sleep .05
done
control() { printf "%s" "$1" | "$bin/9p" write mail/mbox/ctl; }
# Format only. -o always points inside the private directory.
printf 'To: test@example.invalid\nSubject: Re: first\n\nreply\n' |
    "$bin/upas/marshal" -o draft -8 -R Mail/mbox/1/ -A Mail/mbox/1/raw
grep -q '^In-Reply-To: <one@example.invalid>$' draft
grep -q '^Content-Type: message/rfc822$' draft
grep -q '^Subject: first$' draft
# Empty input exits without creating a draft unless a part was supplied.
"$bin/upas/marshal" -o empty-draft -s unused test@example.invalid </dev/null
test ! -e empty-draft
"$bin/upas/marshal" -o attached -t text/plain -a one test@example.invalid </dev/null
grep -q '^Content-Disposition: attachment; filename=one$' attached
if "$bin/upas/marshal" -o no-address -8 </dev/null 2>/dev/null; then exit 1; fi
test ! -e no-address
# printinreplyto reads at most 255 bytes and ignores unavailable reply IDs.
"$bin/upas/marshal" -n -o long -R Mail/mbox/2 test@example.invalid
grep '^In-Reply-To:' long >actual-id
printf 'In-Reply-To: <%0254d\n' 0 | cmp - actual-id
"$bin/upas/marshal" -n -o missing -R Mail/mbox/99 test@example.invalid
if grep -q '^In-Reply-To:' missing; then exit 1; fi
if "$bin/upas/marshal" -n -o bad -a Mail/mbox/99/raw test@example.invalid 2>/dev/null; then exit 1; fi
test ! -e bad
control 'save stored 2/'
cmp stored two
control 'save stored 1/'
cat two one | cmp - stored
control 'delete mbox 1'
cmp inbox two
test "$("$bin/9p" read mail/mbox/2/subject)" = second
if "$bin/9p" read mail/mbox/1/subject 2>/dev/null; then exit 1; fi
cat one >>inbox
if control 'delete mbox 2' 2>/dev/null; then exit 1; fi
cat two one | cmp - inbox
control refresh
n=0
until test -s biff; do
    n=$((n+1))
    test "$n" -lt 100
    sleep .05
done
set -- $(wc -c <one)
printf '[ a / first / %s ]\n' "$1" | cmp - biff
test "$("$bin/9p" read mail/mbox/3/subject)" = first
printf 'untouched' >other
ln -s other link
for command in 'save ../outside 2' 'save inbox 2' 'save link 2' 'save other 2' 'delete mbox 3 99'; do
    if control "$command" 2>/dev/null; then exit 1; fi
done
test "$(cat other)" = untouched
cat two one | cmp - inbox
printf 'delete mbox 2' | "$bin/9p" write mail/ctl
cmp inbox one
test "$("$bin/9p" read mail/mbox/3/subject)" = first
echo 'Private upas/fs save, deferred deletion, refresh and conflict checks passed'

rootctl() { printf '%s\n' "$1" | "$bin/9p" write mail/ctl; }
rootctl "open $NAMESPACE/stored archive"
test "$("$bin/9p" read mail/archive/1/subject)" = second
test "$("$bin/9p" read mail/archive/2/subject)" = first
for command in 'open ../stored' 'open link' 'open other' 'open one ctl' 'open two archive' 'open stored duplicate'; do
    if rootctl "$command" 2>/dev/null; then exit 1; fi
done
rootctl 'delete archive 2'
cmp inbox one
cmp stored two
rootctl 'close archive'
if "$bin/9p" read mail/archive/1/subject 2>/dev/null; then exit 1; fi
rootctl 'open stored'
test "$("$bin/9p" read mail/stored/1/subject)" = second
rootctl 'close stored'
test "$("$bin/9p" read mail/mbox/3/subject)" = first
control "save 'user''s mail' 3"
cmp "user's mail" one
rootctl "open 'user''s mail' 'my archive'"
test "$("$bin/9p" read 'mail/my archive/1/subject')" = first
rootctl "delete 'my archive' 1"
test ! -s "user's mail"
rootctl "close 'my archive'"
cmp inbox one
for target in absent link other ../outside inbox; do
    if control "write $target 3" 2>/dev/null; then exit 1; fi
done
test ! -e absent
cp two written
control 'write written 3'
{ cat two one; printf '\n'; } | cmp - written
cat >fields <<'MESSAGE'
From test Mon Jan 02 01:02:03 UTC 2006
From: "User, New" <joe@example.invalid>
Sender: relay@example.invalid
To: "User, Other" <test@example.invalid>, next@example.invalid (team)
Subject: =?UTF-8?Q?Caf=C3=A9?=

text
MESSAGE
rootctl "open fields"
test "$("$bin/9p" read mail/fields/1/from)" = joe@example.invalid
test "$("$bin/9p" read mail/fields/1/to)" = 'test@example.invalid next@example.invalid'
test "$("$bin/9p" read mail/fields/1/replyto)" = joe@example.invalid
test "$("$bin/9p" read mail/fields/1/subject)" = '=?UTF-8?Q?Caf=C3=A9?='
"$bin/9p" read mail/fields/1/info | grep -q '^Café$'
"$bin/9p" read mail/fields/1/header | grep -q '^Subject: Café$'
rootctl 'close fields'
cat >nested <<'MESSAGE'
From test Mon Jan 02 01:02:03 UTC 2006
From: sender@example.invalid
Content-Type: multipart/mixed; boundary=parts

--parts
Content-Type: text/plain

introduction
--parts
Content-Type: message/rfc822

From: forwarded@example.invalid
Subject: Attached

letter
--parts
Content-Type: text/plain

truncated
MESSAGE
rootctl "open nested"
test -z "$("$bin/9p" read mail/nested/1/2/rawheader)"
test -z "$("$bin/9p" read mail/nested/1/2/header)"
test "$("$bin/9p" read mail/nested/1/2/mimeheader)" = 'Content-Type: message/rfc822'
test "$("$bin/9p" read mail/nested/1/2/subject)" = Attached
test "$("$bin/9p" read mail/nested/1/2/from)" = forwarded@example.invalid
test -z "$("$bin/9p" read mail/nested/1/2/1/mimeheader)"
"$bin/9p" read mail/nested/1/2/1/rawheader | grep -q '^Subject: Attached$'
test "$("$bin/9p" read mail/nested/1/2/1/body)" = letter
test "$("$bin/9p" read mail/nested/1/3/body)" = truncated
rootctl 'close nested'
echo 'Local upas/fs multiple mailbox open, alias, close and isolated delete passed'

# Logging appends to an existing private #9/log/fs, never the host's.
test "$(head -1 log/fs)" = prior
grep -q '^fixture .*: reading .*inbox' log/fs
grep -q '^fixture .*: new msg from joe@example.invalid digest ' log/fs
grep -q '^fixture .*: deleting msg from ' log/fs
grep -q '^fixture .*: wrote new mbox' log/fs
if grep -q 'Subject:' log/fs; then exit 1; fi
# Deletion and opening existing mboxes do not report arrivals.
printf '[ a / first / %s ]\n' "$1" | cmp - biff
kill "$pid"
wait "$pid" 2>/dev/null || :
mkdir maildir
mv stored maildir/
mkdir home
mv maildir home/mail
HOME="$NAMESPACE/home" "$bin/upas/fs" -p -n -S empty &
pid=$!
n=0
until test -S "$NAMESPACE/empty"; do
    n=$((n+1))
    test "$n" -lt 100
    sleep .05
done
if "$bin/9p" read empty/mbox/ctl 2>/dev/null; then exit 1; fi
printf 'open stored' | "$bin/9p" write empty/ctl
test "$("$bin/9p" read empty/stored/1/subject)" = second
echo 'Local upas/fs -n opens a named mailbox without a default'
