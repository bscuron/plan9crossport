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
grep -q '^One message\.$' "$tmp/result"
! grep -q 'other' "$tmp/result"
"$nine" msgcat - <"$tmp/msg/rawunix" >"$tmp/again"
cmp "$tmp/result" "$tmp/again"
