#!/bin/sh
# Local mbox operations only. No system mailbox or delivery programs.
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
NAMESPACE=$(mktemp -d)
export NAMESPACE
cd "$NAMESPACE"
printf 'From a Mon Jan 02 01:02:03 UTC 2006\nMessage-ID: <one@example.invalid>\nSubject: first\n\none\n' >one
printf 'From b Tue Jan 03 01:02:03 UTC 2006\nSubject: second\n\ntwo\n' >two
cat one two >inbox
"$bin/upas/fs" -S mail -f inbox &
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
