# Acme 9P comparisons

For FS-03 through FS-05, run each Acme with a private namespace and a file
containing at least three lines. Write `#1,#4` to `1/addr` and close
the fid. Reopening it for reading returned 0,0 in plan9port and 1,4 in the
old Zig service. The new service resets the address on the first open,
preserving the address across concurrent opens.

Write `1,2,3`, then write `dot=addr` to ctl and read rdsel. Both editors
return the first three lines. Writing a line number followed by a newline
or space produces `bad address syntax`. A missing regex match or an
out-of-range rune offset produces `address out of range`. An unknown
control directive produces `ill-formed control message`. Other server
errors still need comparison.

A reversed range followed by dot=addr disconnected the reference editor
during testing. The port rejects an inverted byte range to protect the
buffer and keep the session alive.

For FS-01, open log and index over one connection. Issue a log read with
tag 4 and then an index read with tag 5. The original replied to tag 5
and acknowledged Tflush of tag 4. The old port timed out on tag 5.
Both now return Rread and Rflush in sequence. The acme-mux.py test also
queues an event read, cancels both, and checks the next log entry reaches
the surviving reader. It disconnects with an outstanding event read.

For FS-08 and FS-24, append abc, a backspace byte and D to the body.
Both editors now append abD. Read the tag before opening event, while
a reader waits, and after disconnect. Undo and Put disappear during the
read and reappear on disconnect. The old port kept both commands visible
and stored a literal backspace.

For FS-21, set nomark, insert D at rune six through data, close data,
append zzz through body, then middle-click Undo. The reference removes
only zzz. The old port also removed D. Closing data now ends the group.

FS-28. Bind a Unix socket at the temporary namespace's acme path and
close the socket before starting Acme. The reference started normally.
The old port exited with AddressInUse. The listener now retries only
after a refused connection and a second check of the socket inode and
file type. The service tests cover live listeners and ordinary files.

FS-19 and FS-20. On an 800×600 private display, move to the first file,
execute Zerox, then move between the two files. Both editors log
`1 focus`, `2 zerox`, `2 focus` and `1 focus` with the file name.
The port previously emitted an extra new entry and no focus entries.
Index now lists only view 2 after cloning and omits text after the first
newline in a tag. Open log, create 265 windows with walks to new/ctl,
then read log. Both editors return the first new record. The old ring
buffer returned a read error.

FS-36 and FS-38. Walk two fids to 1/rdsel. The reference rejected the
second concurrent open with `already in use`. The port allowed both.
A test now checks that another client can open the file after the first
clunks its fid. Walking a missing name returned `file does not exist` and
walking 1/bad returned one qid on both servers, so those paths were left
unchanged.

FS-18 (partial). Run Mail against two fabricated numbered messages
served by ramfs on a private display. The original lists 2 then 1.
Button 3 on 2/ opens the message and button 2 on Reply opens a clean
draft with an Include line. The port lacked Mail and added Get to
9P window labels ending in a slash. tests/acme-mail.py checks the
captured tags and bodies with a local upas/fs fixture. No delivery is
attempted. See the later multipart and plumbing checks. Live delivery is untested.

For the mailbox operations I used installed Mail with ramfs supplying two
fabricated messages and recorded the writes to mbox/ctl. Startup wrote
`refresh`. Clicking Save in message 2 wrote `save stored 2/` and appended
a tab and `[saved]` to the first menu line. Delmesg closed that message
and marked its row with `(deleted)-`. Put wrote `delete mbox 2`, removed
both lines of the row and left the menu clean. The expanded Acme Mail test
checks the displayed changes, archive bytes, deferred deletion and Put,
plus reopening a marked message and using UnDelmesg.

The installed tree has no bin/upas/fs. The pinned upas/fs source handles
local mbox deletion through the root ctl file. Mail expects the mailbox
ctl file. The Zig service accepts both and provides local Save and refresh
there. Run `NINE=zig-out/bin/9 sh tests/acme-mailfs.sh` with a built tree.
It creates a private mailbox and namespace, checks unchanged message IDs
and refuses a deletion after the backing file changes. Each existing 9P
connection keeps its read snapshot. A new connection sees committed
changes. Save currently accepts simple mailbox names beside the inbox.
Absolute paths, nested destinations and symbolic links are excluded.

The Mail UI regression also appends a fabricated third delivery to the
private inbox after marking message 2. Get keeps the mark and the saved
annotation. Put removes only message 2 and leaves messages 1 and 3 intact.
Replacing message 3 from outside Mail while it is marked makes Get warn
in +Errors without redirecting the mark to the replacement. Before Save
or Put, the client compares the target's rawunix bytes on the connection
used for the control write. The server also checks the on-disk inbox
under an advisory lock before replacing it. This does not coordinate
with external processes that ignore the lock during the final rename.

For Post, I ran the installed Mail with PLAN9 set to a temporary private
tree whose only marshal was a local recording script. Replying to message
2 and appending `hello offline` invoked marshal with
`-8 -R Mail/mbox/2/ -A Mail/mbox/2/raw`. Its input retained To and
Subject, omitted the Include line and ended with two newlines. The draft
kept its body, became clean and was renamed
`Mail/mbox/Mail/mbox/Reply1-R`. The menu gained a tab and `[replied]`.

The port requires an explicitly configured absolute PLAN9_MAIL_MARSHAL
path. Without one, Post reports that delivery is unavailable. No system
mailer is selected automatically. Run `python3 tests/acme-mail.py zig-out`
to check the exact arguments, input and window changes against a local
recorder. Repeat with a final argument of `reject` or `unconfigured` to
check that a failed command leaves the draft dirty and the original
message unmarked. The private upas/fs test also uses marshal -o to verify
the In-Reply-To field and the embedded RFC 822 message in a local draft.

I opened a fabricated multipart/mixed message in the installed Mail client
on private Xvfb. The temporary RAM 9P service supplied two numbered parts,
plain text and demo.bin. Mail printed a blank line before Hello, then a
blank line followed by `===> 2/ (application/octet-stream) []` and a
tab-indented `9p read mail/mbox/2/2/body > $home/demo.bin` with the
private home expanded. No attachment was written. Run
`zig test src/acmemail.zig -j1` for the exact rendering, nested alternative
selection and extraction paths. The port confines suggested destinations
to basenames under home and quotes rc arguments. It uses its own HTML text
renderer for HTML-only messages.

I also connected the installed Mail to a private plumber with three local
ports. A `showmail` event for Mail/mbox/2 opened the same multipart message.
A `seemail` event for Mail/mbox/1 with mailtype=delete removed only row 1.
A `sendmail` event containing test@example.invalid and Subject=Sample opened
Mail/mbox/Mail1 containing the address, the Subject header and two blank
lines. No Post action or mail transport was involved.

Run `python3 tests/acme-mail.py zig-out plumb` for an isolated integration
check. It also appends a synthetic mixed message, checks its local upas/fs
digest with a new-mail notification, reads the decoded attachment, rejects
a stale digest and proves the delete notification leaves the file intact.
Mail subscribes at startup if a local plumber exists. Restart Mail after
restarting that plumber to re-establish subscriptions.

With the installed plumber and Mail on private Xvfb, I requested
Mail/mbox/2/2 via showmail. The passive image reader received a text
request from Mail containing only `Mail/mbox/2/2/body.png`, with an empty
working directory and no attributes. The plumb integration test checks
the exact frame for its own synthetic part, repeats the lookup with button
3 on the selected extraction path, and closes Mail with active readers.
It does not run an image viewer.

## Plumber port multiplexing

Run `python3 tests/plumber-mux.py "$PLAN9"` against the installed plumber
and `python3 tests/plumber-mux.py zig-out` against the port. The test
creates two ports in a private namespace and uses one connection for both
pending reads, a flush, and writes to send. The installed plumber canceled
just the named read and delivered to both ports. The previous Zig plumber
stalled on the first read before it could answer the flush. The test also
checks that a short read leaves the rest of a message for the next read.

I repeated the PNG check above with the installed Mail client using the
Zig plumber. Its shared connection now delivers the identical viewer
request while the other mail ports have outstanding reads.

The same test now edits the temporary plumber's rules file. Both plumbers
permit one writer, publish complete rule groups at blank lines, commit a
final unterminated group on close, and retain variables and ports across
truncation. A pending image read survives replacement and receives data
routed by a new rule. `zig test src/plumber.zig -j1` additionally checks
that a malformed update leaves the previous rules usable.

On OpenBSD the installed plumber and Zig port both returned local file
descriptors for rules, image and send. The test reads the published rules,
reuses the transferred fid number and closes the 9P socket before sending
the synthetic data to the private reader. These descriptor checks require
Unix socket descriptor passing. Ordinary 9P still works without it.

For launch actions, the test uses an explicit private rules file and a
temporary recorder. Both the installed and Zig plumbers pass quoted text,
message data and regexp captures as separate arguments. A `plumb client`
action queues the synthetic request for the first subscriber to its port.
No external viewer or mail transport runs in this test.

Both plumbers rewrite `left,right` with `click=8` to `right`. The
capture becomes a word attribute, the old attribute is preserved and the
click marker disappears. An additional installed-client probe with
`ééé,right` and `click=5` found no match for ASCII words. The unit tests
preserve the reference's offset rounding at UTF-8 boundaries and check
that chained expressions must cover the same span.

`python3 tests/plumber-background.py "$PLAN9"` verified that the installed
plumber returns to its caller with a listening service. The same test
passes for the Zig command and, with an extra argument `nine`, for
`9 plumber`. A recorder in the disposable directory confirms the child
processed a local request after the launcher returned. Cleanup is limited
to the test's own processes. This POSIX fixture requires Python 3.11+.

I checked three plumb send outcomes before any port had a subscriber.
Both clients report a missing destination for an unmatched message and a
missing start action for a declared idle port. An explicitly named port
absent from the table is silently acknowledged. The test compares exit
status and stderr. I also checked `plumber -fd` on both implementations.
The Zig trace shows the 9P tags in its direct connection. The installed
plumber logs remapped 9pserve tags and additional Fcall details.

## Automatic local mailbox updates

The installed tree has no upas/fs binary. I checked the 15-second poll,
the `-p` switch and the seemail frame layout in the pinned upas/fs
fs.c and mbox.c. `python3 tests/acme-mail.py zig-out watch` runs the Zig
server on a synthetic mbox. It appends a message, checks every field of
the resulting notification and waits for the new Mail row without using
Get. A second server with polling disabled retains its old view. The
test also deletes one entry through the private control file and checks
the notification, menu and remaining bytes. The default notification
prefix is /mail/fs. The -m option selects another prefix. The port can
combine closely spaced changes into the difference between two snapshots.

I passed `Mail -o` an existing temporary archive and set PLAN9 to a
temporary tree with the recording stub as its only marshal. The installed
Mail appends an mbox envelope, From and Date, Include lines, MIME headers,
the outgoing message and attachment markers. A body line starting with
From gains a space only in the archive. The Zig Mail tests compare both
streams. The port writes only to an explicitly named existing regular
archive after the configured helper succeeds. Rejecting the draft or
leaving the helper unconfigured does not append a record.

In a private Xvfb session the installed Mail closed its clean message
window on mailbox Del and warned in +Errors about a modified reply. The
draft and mailbox stayed open until the second Del. The Zig client now
tracks child windows and requests Acme's checked del for each of them.
The plumb case in tests/acme-mail.py checks this with an unsent synthetic
draft and verifies shutdown of the local plumber subscriptions.

The pinned upas/fs fs.c root ctl accepts open path [name], close name
and delete name id... . The installed tree has no upas/fs executable
for differential testing. tests/acme-mailfs.sh exercises those operations
against synthetic mboxes, including -n with no default mailbox. Runtime
opens are limited to existing regular, single-link mboxes beside the
configured file (under HOME/mail for -n). New 9P connections see changes
to the mailbox list. A connection keeps its original directory snapshot,
and control handles cannot target a replacement store after close. The root and
per-mailbox controls follow lib9/tokenize for spaces and doubled single
quotes. The fixture includes a filename containing both. Remote stores
and creating new mailboxes via open remain out of scope for this test.

With a private 9P tree and two synthetic messages, installed Mail stored
opened Mail/stored/ and listed message 2 before 1. The named mode of
tests/acme-mail.py checks an existing store and new sibling paths with
an explicit alias. Mail leaves shared stores open and releases the
aliases it creates on exit. A collision with mbox chooses mbox-0.
The dynamic open case uses the Zig root ctl. The original source opens
the per-box ctl first, which cannot exist yet for a new local store.

On the same synthetic tree, selecting both message rows in the installed
Mail window and pressing button 3 opened Mail/stored/2/ and Mail/stored/1/.
The multi mode in tests/acme-mail.py verifies both windows from one look,
using multibyte subjects long enough to require reading the event's rune
range from the body.

With only "sample" selected in a synthetic message, the installed Mail
put "> sample" in a new QReply1 window. A second Q appended the same
line to QReply1 and left it dirty. The quote mode of tests/acme-mail.py
checks the exact draft body after each Q, without posting anything.

Installed Mail Write appended the unixheader, raw message and one newline
to an existing private HOME/mail/stored, then appended [wrote] to the
message's mailbox row. The Zig quote test verifies the same bytes and
annotation. The local server handles Write with its checked atomic update
and limits destinations to existing regular sibling mboxes. Unlike Save,
it will not create a file. The named test also closes and reopens an
alias externally before Mail exits. The server rejects the stale close
with MailboxChanged and leaves the replacement open.

For a synthetic message with From, Sender, two To addresses and a CC,
installed Mail displayed the bare addresses. With no Reply-To, Reply
used Sender. Dragging button 2 over Reply all produced a separate To
line for From and another for both To addresses, then CC. The quote
case verifies this with commas in display names and a trailing comment.
The pinned fs.c and mbox.c also use bare addresses in per-header files
and notification sender attributes, with spaces between addresses.
Their replyto file falls back to From before Sender. The subject file
preserves the encoded header value while info and header decode it.

The pinned mbox.c distinguishes MIME-part headers from the full headers
of an attached RFC 822 letter. tests/acme-mailfs.sh checks the two
header namespaces, promotion of the letter's From and Subject to a
bare wrapper, and retention of the last part of a truncated delivery.
The private plumb UI case also still renders the expected mixed body.

The pinned mailplumb implementation prints the sender, subject and byte
count when -b is set, independently of the plumber. The private service
test captures stdout and checks exactly one line for a new message,
excluding the initial load and deletion. A stdio 9P server reserves
stdout for protocol frames, so its biff output goes to stderr.

The -l test supplies its own PLAN9 and pre-existing log/fs in the
temporary namespace. It checks the initial read, new message sender and
digest, deletion, and successful rewrite without message bodies. The
port appends to that file when available and falls back to stderr.

The installed tree has no upas/nedmail binary. The pinned nedmail.c
parseaddr, parsesearch and parsecmd routines specify relative offsets,
forward and backward summary searches and global matching. Raw searches
skip the Unix envelope. tests/mail.sh checks offsets, both directions,
raw matches, repeated patterns, inclusive ranges and recovery after a
failed search with two local synthetic messages. Summary dates are still
printed in full. The same fixture checks sibling MIME ranges, prompt
paths, empty lines advancing beyond a parent's final part, and quoting
plain text from an alternative without printing its HTML version.

`python3 tests/msgcat-reference.py zig-out` compares the installed
$PLAN9/bin/upas/msgcat script with the port on one temporary 9P service.
All nine cases matched byte for byte. HTML includes the first line,
the stripped text and the remaining tags. Related mail picks a plain
text alternative from the first two parts, while mixed, alternative
and PDF messages print the type. The Mail and nedmail readers keep
their own MIME display logic. The installed script uses a temporary
file and sam. Zig renders the same views in memory.

The installed distribution has no faces binary. The pinned faces/main.c
redraws on resize. tests/faces.py uses a private Xvfb screen and three
fabricated messages. It verifies reflow into two columns, shrinking
below one cell, restoring three columns, and right-clicking the newly
visible third sender.

### Faces

The installed tree lacks a faces executable. The reference for live updates
is `src/cmd/faces/plumb.c` and `src/cmd/faces/main.c`. Run
`python3 tests/faces.py zig-out` under Xvfb with XTest available.
The test uses a private display, namespace and rule file. It checks mailbox
filtering, two messages from the same sender, digest deduplication, deletion
by path and digest, and the complete button-3 showmail frame. With `-h`,
deleted entries remain visible but stop sending showmail, and button 1 clears
the list. The Zig client also accepts notices from the default local
`/mail/fs` mount and normalizes outgoing paths to `Mail/`.
