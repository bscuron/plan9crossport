# Acme file behavior

I checked the installed plan9port `$PLAN9/bin/acme` on a private Xvfb
display with its own home, namespace and scratch directory. I used
`9p read acme/index` and window `tag`, `body`, `ctl` and `event`
files. I appended each command to the tag and sent an `Mx` event
covering that command, then read the disk file, body and dirty flag.
All writes and deletes used temporary files.

| Finding | Reproduction and reference result |
| --- | --- |
| CMD-19, KEY-34 | Read a file, change its disk contents and backdate it. The first Put warned in +Errors and left the disk untouched. Repeating Put saved the buffer. A changed timestamp with identical disk bytes succeeded on the first Put. |
| KEY-35 | Name a new buffer after an existing unread file. The first Put warned that the file already exists. A second Put overwrote it. Removing an already read file and issuing Put recreated it immediately. |
| CMD-21, KEY-42 | Modify a regular file, an absent file, guide and a window with an open event reader. Putall wrote only the existing regular file. |
| KEY-33 | With file a open, Put copy overwrote the existing copy and kept the name a. Get b replaced the body with the bytes of b while keeping name a and marking it dirty. |
| KEY-39, CMD-22 | Set addr to #8,#10 and issue dot=addr. Lengthen the first line on disk and issue Get. Reading rdsel before and after returned the same second-line text, xx. Get nonexistent cleared the reference buffer and marked it dirty. Removing the original file then executing Get cleared the reference buffer and marked it clean. Both cases now clear the shared text in the port. Undo recovers it. |
| KEY-40 | Read bytes `41 00 42 ff 43 0a`. The clean body contained `41 42 ef bf bd 43 0a` and +Errors reported NUL bytes elided. An explicit Put wrote these converted bytes. |
| CMD-20 | Indent on then Put trimmed trailing spaces and tabs in the body and on disk. The reference kept leading spaces and also trimmed the final line without a newline. |
| KEY-36, CMD-04, FS-07 | Write to acme/cons directly, then write to acme/1/errors and run echo in a file in folder. The console used bare +Errors. The other two outputs shared folder/+Errors. Rightmost placement and include inheritance follow util.c errorwin1. The 9P index does not expose columns, so those two properties have Zig tests rather than a reference measurement. |
| CMD-07 | Pass inherited acmeaddr to Acme, select and run printenv acmeaddr without an argument chord. The reference reported printenv exited 1. The command environment must omit acmeaddr by default. |
| CMD-05, CMD-08, CMD-09 | Use a scratch acmeshell wrapper that logs each invocation and runs /bin/sh. Run `echo one; sleep 1; echo two >&2; echo three`. During sleep the log already contained one. After exit it contained one, two, three in order. The wrapper ran even for false, which reported `false: exit 1`. Large output and more than 16 jobs were identified from the port source, without stressing the reference desktop. |
| CMD-10 | Select init in initial and run a filter that writes first, sleeps, writes second and exits 4. The reference replaced the selection before exit and kept both lines after failure. Direct filters now match. Run `python3 tests/acme-filter.py zig-out` or pass the original plan9port root. The command waits for a file before writing its second chunk, proving the first is already visible. Undo restored the original selection in both editors. Addressed Edit filters still use editout. |
| CMD-06 | Start sleep 2 in the private editor, then issue Kill sleep. The reference reported sleep: exit signal: kill in folder/+Errors. Kill no_such_command reported Kill: no process no_such_command in bare +Errors. Row insertion follows acme.c waitthread. The Zig test checks the row before and after killing only its own spawned command. |
| CMD-03 | Select echo replay, open the event reader and press B2 on the selection. The reference returned MX2 2 followed by the expansion MX0 11. Writing MX2 2 back ran echo replay and appended replay to folder/+Errors. Replaying Send with init selected appended init and a newline. |
| CMD-12 | Append two lines, echo first and echo second, to a scratch body. Replay one MX range covering both lines. Both outputs appeared in order in folder/+Errors. The port regression test sweeps the same two lines locally. |
| CMD-14, CMD-16, CMD-24 | Set HOME and home to the private directory. Dump created acme.dump there. Dump foo.dump used the editor process directory. Load appended a second dirty copy of the saved sibling window without replacing the live one. The reference overwrote a scratch acme.dump. A SIGHUP after appending unsaved text exited 1 and saved the text upstream. The old port exited on signal 1 without saving. tests/acme-recovery.py checks atomic replacement, reload and unchanged disk contents in a temporary home. |
| CMD-39 | Select argument one and argument two across a newline on the private display. Hold B2 over echo, press and release B1, then release B2. The reference printed both lines. The Zig tests cover a single multiline argument and a chorded Tab builtin. |
| KEY-37, CMD-36 | In an unnamed window Put and Get each appended no file name to +Errors. A missing include, load, create or Get identified the target and reported No such file or directory. Tab nonsense printed the current tab width. These cases have specific messages. Less common port errors use a readable fallback whose wording can differ. |
| CMD-26 | Start the reference with -l pointing to a truncated scratch dump. It opened the working directory and reported bad load file in +Errors. Ten columns follow rows.c and are covered by a parser test. The port keeps its process directory. |
| CMD-33, CMD-34, CMD-51 | Run Zerox in a directory. The reference reported the directory path and Zerox illegal. Edit the directory and +Errors bodies. Neither tag showed file commands. Indent ON and OFF printed their settings in +Errors. The Newcol width guard follows rowadd in rows.c. |
| CMD-15 | Local ran a wrapper in the file directory with winid, samfile, % and acmeaddr absent. Its standard output was discarded and stderr went to bare +Errors. The first Abort in the reference warns that the next invocation will abort the editor. The port intentionally leaves this crash command unimplemented. No second Abort was attempted. |
| CMD-31, KEY-30 | Look needle immediately selected needle. Look without an argument repeated the search. The port also leaves an empty selection alone as in exec.c. |
| CMD-18 | Select echo in the left body, create two windows via New in the right column, then B2 Cut in the right column tag. The reference removed echo from the left window. The port test also checks paste, Zerox and file-only commands in a column header. |
| CMD-35 | Set Tab 7 then Font fix and Zerox. The reference ctl fields reported 63 pixels in the source and 36 in the copy, both using the fixed font. Font var with an explicit font file changed the default for the next window. Font missing.font produced a warning in +Errors. |

For CMD-26, reload from a second directory and hang up again.
Both editors wrote the second directory on the first line of the new
dump. With a nonexistent first line the reference opened the current
directory and +Errors. The port now rejects that session before restoring
windows or commands. The parser accepts ten columns.

Runtime Load restores the saved windows, layout and tags. It resolves paths
against the saved directory while retaining the running process directory
and default fonts. For CMD-25, start win -n check /bin/cat under a temporary
home, hang up Acme, and reload the resulting dump on an isolated display.
Both editors recorded the command and working directory and recreated the
-check window. Only load trusted dumps since these records run commands.

The port permits external commands, Send and command arguments on a
reply to a complete local B2 gesture read from that window. It accepts
either the original click or the expanded range once. A changed tag or
body, closing the last event reader before replying, or more than 256
outstanding gestures invalidates old requests. Unsolicited event writes
cannot launch external commands. The reference accepts such writes, so
clients that synthesize commands without reading a gesture differ.

Run the regression tests with `zig test src/acmefs.zig -j1`.
The Put tests also change the disk file again after the first warning
and check that two views of one document cannot confirm a warning in
a single Putall.

## 9P control files

FS-15 was reproduced with two files under private Xvfb and Acme -b -c1.
After clicking and typing z in the first window, I set the other window's
addr to $, wrote dot=addr and show, and typed y. Installed Acme kept zy
in the first file. The port used to append y to the second file. The
same probe now matches. tests/xwindow.sh checks typing focus and selects
the second body explicitly before testing editing at its revealed address.
It enumerates numeric directories to count shared views because index
lists one current view per document.

For FS-25 and FS-29 through FS-35 I sent control writes to the installed
Acme from 9p inside a fresh private Xvfb session. cleanshow succeeded.
Leading LF and unterminated name, font, dump and dumpdir failed. NULs in
string arguments produced argument-specific diagnostics. A missing font
and Get on a modified buffer succeeded at the protocol level and printed
warnings in +Errors. The scratch conflict test in tests/acme.sh now checks
the Put warning and the bytes on disk as well as Get and font failures.

A font symlink under a directory called Ben's fonts was printed inside
single quotes with the apostrophe doubled. Width 690 had no leading plus.
After clean then dirty, the ctl dirty bit was set and Put stayed absent.
With a second view open, dirty then del on a named file returned file dirty.
Reading existing body, ctl and event fids after delete returned deleted
window. These cases have regression coverage in src/acmefs.zig. An
unmatched unlock terminated the isolated reference Acme. The port keeps
returning explicit errors for unbalanced unlock and a second lock from
the same connection. Invalid control characters in a name leave the old
file name intact.

## FS-16 and FS-17 win

Run `python3 tests/acme-win.py "$PLAN9"` and repeat with the Zig install
prefix. Both sessions use private Xvfb, a private namespace and a shell
that reads lines and responds with got- followed by the line. After typing
ab and triggering delay output, installed win showed delay before ab.
Typing cd and Enter then produced got-abcd. B2 on run and Send on a
selection each added run and got-run to the transcript. Before the fix,
the port appended delay after ab, dropped the rest of the line and
showed the B2 response without the clicked command. Send then appended
run without delivering it to the child. Both implementations now pass
the same byte-for-byte transcript checks.

## FS-02 local openfd

I ran tests/acme-openfd.py with a fresh scratch window in a private
namespace, first against installed Acme on Xvfb and then against the port.
Both returned Ropenfd followed by a Unix descriptor. The same walk fid
could immediately be reused. The test reads and appends to body, reads
rdsel, replaces wrsel with UTF-8, receives an event after opening event
read/write, and reads a descriptor after disconnecting the 9P client.

The Acme service now handles descriptor transfer on supported Unix
platforms. Windows clients still use ordinary 9P requests. The transport
test in src/openfd.zig checks the separate control byte and that the
received descriptor is usable. tests/acme.sh runs the service test.

## Additional command comparisons

These checks used separate 800×600, single-column editors on private Xvfb
displays with lucm/unicode.9.font and scratch files. The installed original
and Zig produced the same results in each case.

- **CMD-01, CMD-02** A one-word B2 click on mark ran a temporary script
  from PATH in the file's directory. B2 within a selected `mark arg`
  passed arg to that script. Both actions wrote the expected marker without
  another keypress. The same command path is exercised by tests/acme-mouse.py.
- **CMD-11, FS-10** With the event file open, a click on the first part
  of `a/b@c-d+e.f_g|<>:tail` expanded to rune range 0–16, stopping at
  the colon. A click to the right expanded to 17–21. With `écho!tail`
  on the next line, the first expansion covered 22–26. Clicking inside
  selected `Tab 3` gave MX33 33 with flags 3 followed by MX32 37 with
  flags 0 and text Tab 3. See also the FS-10 reply test in parity-keys.md.
- **CMD-13, CMD-32** Append dirty text and click Delete in the body.
  In another session click the ordinary Del tag on the only clean file.
  The index became empty in both cases without a replacement window.
- **CMD-17** With dirty text in the only file, B2 Delcol warned that
  the file was modified. Holding an event reader open and clicking Delcol
  again reported a running external command. After releasing the reader
  and marking the file clean, Delcol removed the column and its windows.
- **CMD-23** A directory with 29 entries yielded identical tab-separated
  bytes in both editors, arranged down six columns across five rows.
- **CMD-27, CMD-28, CMD-29** The typing run, undo and redo selections
  are covered by KEY-06 and KEY-17 in parity-keys.md. The same document's
  KEY-09 and KEY-16 checks cover paste selection.
- **CMD-30** Append abcdef to the tag, sweep abcd with button 1, click
  Snarf in the column header, move the insertion point to the beginning
  of the body and click Paste. The body began with abcd. Selecting the
  same four tag letters and clicking Cut left the tag ending in ef.
  See KEY-20 in parity-keys.md for the tag chord checks.
- **CMD-37** Open, Name, Next and Run launch external programs. See [the MOUSE-31 checks](parity-keys.md) for the local
  program fixture and prompt behavior.

### Acme Edit

On a private display with the file containing `one\ntwo\none\n`,
execute these tag selections via Mx and compare body, rdsel and +Errors.
The Zig editor previously ignored the selected Edit event. The in-memory
evaluator now handles these without attaching a shell or file handles.

* CMD-43/44. `Edit 2` selects the second line without output. `Edit 1,2=`
  and `Edit 2=#` print the filename followed by `:1,2` and `:#4,#8`.
* CMD-46. `Edit ,x/one/p` and `Edit ,x//p` each print oneone.
* CMD-41. `Edit "file"2p` prints two and `Edit X/file/ ,s/o/O/g` changes
  all three lines. Tests also exercise two documents in one operation.
* CMD-40. A group with address comma, 1c/hi/ and 3c/end/ on separate
  lines between braces selects the full resulting text on both editors.
* CMD-45. In a fresh fixture, 1c with hello, world and a period on
  separate lines replaces line one with two lines in the reference.
  A unit test covers this with a quoted file address.
* CMD-49. Nonempty Edit arguments from a local sweep already submit
  immediately through selectedCommand.

In two files starting with one and two, sweep
`Edit X/file|second/ 1s/o/O/g` with button 2. Then click Undo and Redo
in the first file. Plan9port restored both lines and reapplied both
changes. The old port changed only the first file during Undo. The new
port also checks the next history entry of each peer, keeping a later
independent change intact.

Compound process and file operations remain open. Top-level process commands require local
input or a matching delegated gesture.

CMD-47, 48 and 50. With the same three-line file in a fresh display,
`1w export` replaced the contents of an existing temporary file with
the first line. The editor now rechecks the export's identity before
overwriting. The original rejected `1k` and `'p` with specific messages.
These marks are still available in standalone sam. A group containing
`3c/END/` followed by `1c/HI/` warned about the sequence, produced
`HItwo\nonEND` and selected HI. Unordered edits now apply in reverse
with rune addresses constrained to the current document at each step.

CMD-42 (partial). In plan9port, applying `,x/one/|tr a-z A-Z` to
the three-line fixture uppercases both matches. In a fresh window,
`,g/two/ 2w export` saves the second line and `,x/one/r export`
replaces each match with its contents including the newline. A separate
`,g/two/e export` loads the entire file. tests/acme-edit.py drives the
first three operations by button 2 on the port. The drag selects
each command in the document and excludes those command lines from
the edit. One nested operation can run against multiple ordered ranges.
See the grouped command checks below.

For CMD-41 and CMD-42, open file and second with one and two on their
first lines. Put xx and a newline in source. Sweep
`Edit X/file|second/ 1r source` with button 2. The original replaced
both first lines and set both dirty bits. The old port reported an
error. The new port stages the reads relative to each file, then
applies them in the same undo group. A missing source in the second
directory leaves the first file untouched.

Sweep `Edit X/file|second/ 1|tr a-z A-Z` over two files with one and
two on their first lines. The reference returned ONE and TWO, then
restored both on a single Undo. The old port opened +Errors. The new
port runs each filter with its own winid and directory, checks that
both inputs are still current and applies the results together.
`tests/acme-edit.py` drives both cases with button 2 and verifies Redo.

With a two-line file and a one-line second file,
`Edit X/file|second/ 1w` wrote only the first line of each to disk.
Only the longer document was dirty and its tag had no Put word.
In a fresh session `Edit X/file|second/ e source` loaded and renamed
both documents, opened +Errors for the duplicate name, and showed Undo
and Put with both dirty bits clear. The reference and Zig index entries
and file bytes matched in the two private runs.

CMD-42 grouped file operands. In a private reference window containing
one and two on separate lines, sweep a comma-addressed group with
1r source and 2r second. Both lines change to their respective file
contents. With 2w tail followed by 1w head the two exports contain two
and one respectively, each with a newline. The port tests both orders,
Undo for a grouped read and a missing second file. With 1r source
followed by 1w head, the reference wrote the original line to head
and displayed the replacement. The port also tests a subsequent
2r head in the same group. With 1|tr a-z A-Z and
2|tr t T on separate lines in a group the reference displayed ONE
and Two. The port also checks Undo after two different filters.
Using 2<echo other in place of the second pipe produced ONE and other.
Sending 1>cat after the first filter sent the original one to +Errors
and left ONE in the editor. The port now checks mixed filter input,
output and Undo in one group. Groups combining shell commands with
file reads or substitutions remain open.

## Command arguments and tab widths

Run `python3 tests/acme-commands.py ../plan9port` and repeat with
`zig-out`. The fixture uses the same private Xvfb layout and 9P reads.
The existing one-word and argument command cases from CMD-01 and CMD-02
already run immediately at 47188aa4. The extra CMD-16, CMD-34, CMD-35
and CMD-39 probes exposed these differences.

* `Tab 010` gave 72 pixels in the reference and 90 in the port. The
  original accepts base-zero digit prefixes and ignores later words.
  A leading plus requests the current setting.
* Sweeping `Tab 3` and chording with a selected 6 gave 54 pixels in
  plan9port. The port treated the two numbers as one invalid argument.
  `Look target` keeps the explicit search term when chorded.
* The reference printed the two supplied include paths as `. .. ` with
  a trailing space and accepted the first word of `Indent ON extra`.
  The port printed absolute paths and ignored the global indent command.

These checks now pass on both editors. The event reply restrictions
described above still apply.

The same fixture selects `missing face` with button 1 and supplies it
to `Font fix` with a 2-1 chord. The original editor reports the entire
file name. The port used to report only `face`. Inline flags and names
are parsed first, then the chord replaces one flag or one complete name.

For `New abc` with `two` selected as a chord, window 2 opens `two`,
window 3 holds the missing `abc`, and window 4 reports the missing
file in `+Errors`. No file is created until Put. With `Kill abc` the
two missing process warnings also list `two` before `abc`.

### Missing files on 9P Get

In a private Acme with a disposable file containing `αβγ\nrow\n`, set
`addr` to `#1,#3`, write `dot=addr` to `ctl` and remove the disk file.
Writing `get` clears the body and selection, leaves the file absent,
and clears the dirty field in `ctl`. A subsequent `data` read reports
`address out of range`. Setting `dirty` before Get requires sending Get
twice. The first request warns and leaves `βγ` selected. As with
interactive Get, the port keeps a recovery entry for Undo. The
reference shows no Undo entry after this reset.

### Get after Put with a Zerox window

Use a temporary file containing `Zerox\nUndo\nRedo\nabcλ\nrow\n` and
append `a` through `1/body`. Run two trials, sending `put` to `1/ctl`
just before or just after middle-clicking Zerox. Set each selection
using `addr` and `dot=addr`, with `#17,#20` for the original and
`#22,#24` for the copy. Replace the last two lines on disk with
`abcλdef\nworld\n` and send `get` to `2/ctl`.

Both views are clean. Their selections read `bcλ` and `or`. Undo
leaves the new contents in place. Append `t` to the second body and
invoke Undo in the first. The reference results depend on which
views existed at the last Put.

| Put timing | Tags showing Put after Get | Dirty views after editing and Undo |
| --- | --- | --- |
| Before Zerox | Original only | Original only |
| After Zerox | Both | Both |

With no prior Put, a dirty window first warns and retains its text.
Repeating Get reloads both views. Neither reports dirty after the
subsequent edit and Undo.

### Autoindent Put through a Zerox control file

Start with `-a` and a temporary file containing
`Zerox\nUndo\nRedo\naλ  \nxx\t\nend  `. Middle-click Zerox and open both
`event` files for reading. Send `put` to `2/ctl` and then `1/ctl`.
Both readers receive `FD28 30`, `FD23 24` and `FD18 20` in order, once
each. The previous port reported these as `KD` keyboard deletions.

Repeat after replacing the disk file with `external\n` and backdating it.
The first Put trims the shared body but leaves the disk unchanged and
both windows dirty. The second Put saves the trimmed body and clears
both dirty flags. In a separate trial, typing immediately before a
trimming Put with both readers open made the reference exit with
`acme: text.delete`. The port keeps its existing pending-typing commit.

### Putall after Undo in Zerox windows

Open a disposable file containing `Zerox\nUndo\nRedo\nPutall\n`, create a
second view and append `a` to the first body. Use a fresh pair for
each trial. Invoke Undo in the first view and Putall in the row tag.

- Send `put` to the second view, then Undo. Both windows report dirty
  in `ctl`, yet Putall leaves the saved `a` on disk.
- Send `clean` to the first view, then `dirty` to the second. Append
  `b` in the second view and Undo. Both windows report clean in `ctl`,
  yet Putall saves the remaining `a`. Omitting `dirty` skips the save.
- Holding one `event` reader open allows Putall through the other
  view. Holding readers in both views skips it. A refused Get in one
  view acknowledges only that window's warning and Putall still saves.

The reference restores the shared file's modification flag from the
undo record. It computes each window's dirty flag from the last Put
sequence separately.

### Unmarked appends across saved versions

Use a disposable file starting with `Undo\nRedo\n`. Append `a` to
`1/body`, send `put` and `nomark` to `1/ctl`, then append `b` and `c`
separately. The reference keeps all three letters in one Undo group.
The tag shows Undo without Put. Redo restores `abc` and reports clean
in `ctl` even though the disk still contains only the first letter.

Send `mark`, append `λ`, send `put`, Undo and append `Ω`. The reference
keeps Redo available. Redo produces `abcλΩ`. Undo, mark and append `x`
to start a different history branch. Redo now leaves `abcΩx` intact.
The port retains its existing guard against stale byte offsets for
unmarked replacements away from the end of the buffer.

### Zerox selections at data write boundaries

Open a disposable file containing `Zerox\nabcλdef\n` and execute Zerox.
Write `#6,#8` to each window's `addr` and send `dot=addr` to each
`ctl`. Write `#6` to the first window's `addr` and `Ω` to its `data`.
The first window's `rdsel` returns `ab`, the second returns `Ωab`.
Sending `addr=dot` in each window and reading `xdata` gives the same
two strings.

Set both selections to `#6,#8` again and insert `Ω` at `#8` in the
second window. The first window now selects `Ωa` and the second
selects `ΩaΩ`. Only the writer advances an endpoint exactly at the
insertion, including endpoints brought there by a deletion.

Starting with a fresh copy of the same file and a Zerox, send `name`
with the current filename to the second window. Read both tags after
each of `addr=dot`, `limit=addr` and `dot=addr`. Only the last command
publishes Put, in both tags. Each keeps its own commands after the bar.

In a fresh pair, write `#7,#13` to the first address and replace
`#9,$` with `X` in the second. Sending `dot=addr` to the first clamps
the end of its selection. Its `rdsel` and subsequent `addr=dot` plus
`xdata` return `bcX`. The second selection remains empty.

### Address search limit and open handles

With a body of `λaλaλ`, hold `1/addr` open for reading and writing.
Write `#1,#4`, send `limit=addr` to `1/ctl`, then open a second
address handle. The address remains `#1,#4`. Starting from `0`, three
successive writes of `/λ/` return `#0,#1`, `#2,#3` and an address
error. The first endpoint of the limit does not restrict the search.
From either `$` or `0`, the backward search `?λ?` finds `#4,#5`.

Close just the second handle. Insert `ab` via `data` at `0`. From
`#3`, `/λ/` still fails since the limit stays at rune four. Close
the remaining handle and reopen `addr`. Dot in the address file is
now `#0`, and `/λ/` from `#4` now finds `#4,#5`.

### Short data reads and cached typing

Use a disposable body of `λa🦊βz` and keep the address handle open.
Set `#0,#3` and read with counts 0, 1, 4, 3, 4 and 3, always at offset
333. Both files return empty, empty, `λa`, empty and `🦊` for the
first five reads. The last read returns `βz` from `data` and nothing
from `xdata`. Read `addr` after each request. Even the zero-byte read
collapses `data`'s address to `#0`. For `xdata`, the end stays at `#3`.

Reset the address to `0`, click the end of the body and type `abc`.
Immediately issue two 48-byte reads of `data`. The first returns
`λa🦊βz` and the second returns `abc`. Repeat on a fresh file with the
click at the start. The reads return `abcλa` and `🦊βz`. The first
read ends at the old rune count in the newly committed body.

### Live selections during wrsel writes

Open `Zerox\nabcλdef` and execute Zerox. Set both selections to
`#7,#10` and hold both `rdsel` handles open. Open `wrsel` in the first
window, write `Ω` and use `addr=dot` to inspect both selections.
Both stay at `#7`. Set the first selection to `#6,#8` and write `abc`
on the same handle. The first selection remains `#6,#8` until clunk,
then becomes `#7,#11`. The second selection stays at `#7`.

The original handles read `bcλ` at offset zero throughout. Reopen both
after clunk to read `Ωabc` and the empty string respectively.

### Empty wrsel and partial runes

On a disposable file containing `Undo\nRedo\nabcλdef`, append `!`
through `body`, execute Undo and set an empty selection at `#11`.
Open `wrsel` and inspect the last two fields of `ctl`. They change
from `0 1` to `1 0` immediately. Send separate writes of zero bytes,
NUL, hex F0, hex 9F and zero bytes. Close the handle. The tag still
shows Redo, but sending `dot=addr` refreshes it to Put, and Redo
cannot restore the exclamation mark.

Reopen `wrsel` and send `🦊λ` one byte at a time with an empty write
after the second byte. Each rune appears only after its final byte.
Clunk selects both runes, and one Undo restores the original file.

### Undo groups while wrsel is open

On each fresh copy of `Undo\nRedo\nabc`, select `b`, open `wrsel`,
write `X`, perform the action below, then write `Y` and `Z` separately.
Clunk `wrsel` and append `!` through `body`. The first Undo removes
just `!` in all four cases. Further Undo commands give these last lines.

| Action after X | Second Undo | Third Undo | Fourth Undo |
| --- | --- | --- | --- |
| Send `clean` to ctl | aXYZc | aXYZc | aXYZc |
| Send `mark` to ctl | aXc | abc | abc |
| Send `nomark` to ctl | abc | abc | abc |
| Open and clunk data | aXYc | aXc | abc |

### Shared wrsel history in Zerox

Open `Zerox\nUndo\nRedo\nabcλdef` and create a Zerox. Set both
selections to `#17,#20`. In window 2 open `wrsel` and write `Ω`. In
window 1 send `mark` to ctl. Write `abc` and `z` separately to the
open handle, then close it. Window 2 selects `Ωabcz`.

Execute Undo twice in window 1. The first leaves `Ω` selected in
window 2. The second restores `bcλ` selected in window 1, with the
window 2 caret at `#20`. Redo twice. Window 1 now selects just `z`
and window 2 has its caret at `#22`. Using `nomark` instead reaches
these same endpoints in one Undo and one Redo. With `clean`, the
subsequent writes have no Undo record and the output stays intact.

### Offscreen Zerox selections during Undo

At 800×600 in one column with lucsans/unicode.8, open a file starting
with `Zerox\nUndo\nRedo\nabcλdef\n` followed by 150 copies of
`012345678\n`. Execute Zerox. Replace `#17,#20` in the first window
via `wrsel` with `Ωxyz`. Set the second window's selection with
`dot=addr` and inspect it with `addr=dot` after Undo and Redo in
the first window. Each row continues from the previous one.

| Second selection | After Undo | After Redo |
| --- | --- | --- |
| #600,#610 | #154 | #155 |
| #22,#610 | #21,#154 | #22,#155 |
| #600,#610 followed by show | #599,#609 | #600,#610 |
| #6,#8 | #564 | #565 |

With a fresh pair replace `#600,#610` in the second window via
`wrsel` with `Ωxyz`. Clunk reveals the output. Set the second dot to
`#6,#8` without sending show, then execute Undo in the first window.
The second dot lands at its new frame origin, `#564`.

### Addressed writes across the visible frame

In one 800×600 column with lucsans/unicode.8, open 180 copies of
`012345678\n`. Set dot to `#600,#604` and send show. The first visible
line starts at rune 510. To sample the origin, click (18,55), send
`addr=dot` and subtract the rune count of a full `data` read from
the body length. Restore dot without sending show before each edit.

Read `#10,#14`, `#1400,#1404` and `#650,#654` through `xdata`, then
reset each address before writing through `data`. Each read returns
`0123`. Replace the first two ranges with `Ω12x`. Neither scrolls.
Replace the third with 50 copies of `Ω01234567\n`. The insertion starts
in the visible frame, so Acme scrolls to rune 1060 to reveal its end.
The original selection still reads `0123` after each write.

### Ordering show and dot=addr

Use the same 180-line fixture and replace `#10,#14` with `Ω12x`.
Set dot to `#600,#604`, then set addr to `#10,#13`. In a single ctl
write send `show\ndot=addr`. The first visible rune is 510 while
`rdsel` returns `Ω12`. Repeat with `dot=addr\nshow`. The selection
is the same and the first visible rune is 0.

From the top, showing `#359,#361` keeps the view in place, but showing
`#360,#362` scrolls to rune 270. Return to the top and insert `λ\n`
at rune zero via `data`. The corresponding boundary is now rune 352.
Showing `#351,#353` leaves the origin at 0 and showing `#352,#354`
moves it to 262.

### Control batches with an uncommitted keyboard insertion

On a fresh file containing `Undo\nRedo\nabc`, type `xy` after `abc`.
Send each batch below to `1/ctl` in a single write with newline
separators. Inspect ctl, read `1/addr` to commit the insertion, then
execute Undo and Redo. The tag still shows Undo and Put immediately
after the address read, including when ctl reports no undo history.

| Batch | Dirty before addr read | Dirty after addr read | Last line after Undo |
| --- | --- | --- | --- |
| clean dirty show mark | 1 | 1 | abc |
| mark dirty show | 1 | 1 | abc |
| mark show clean | 0 | 1 | abcxy |
| clean show mark | 0 | 1 | abc |
| dirty clean show | 0 | 1 | abcxy |

The last line after Redo is `abcxy` in every case.

### libacme address handle lifetime

Use a private Acme window containing `aλbλc`. Compare plan9port's
`winaddr` and `winreadaddr` with `Window.addr` and `Window.readAddr`.
Write `#1,#3` and read back 1 and 3. Send `limit=addr`, write `0`,
then search for `/λ/`. The endpoints are 1 and 2. Read `λ` through
`xdata`. The next `/λ/` fails and the endpoints remain 2 and 2.
Close the C client's files with `winclosefiles` or release the Zig
address handle with `closeAddr`. A fresh address read returns 0 and 0.

### libacme interpreted event and reply

Feed the following records to plan9port's `winreadevent` and the Zig
`Event.read` followed by `interpret`. In the private C fixture use
`Win.bufp` and `Win.nbuf` for input and capture the event write.
Include a trailing space after the first record's final zero.

```text
MX3 3 10 0
Mx1 6 1 5 a λ'b
MA0 2 0 2 λδ
ML0 4 0 4 x:#0
ML2 3 2 1 λ
ML0 3 5 3 xyλ
```

The empty click uses the second record with flags 10, original range
3 to 3, five runes and six bytes. The C event formatter and Zig
`{f}` produce `Mx 1 6 10 5 'a λ''b'`. The reply is `Mx1 6 \n`.
The explicit selection consumes its expansion but formats as
`ML 2 3 2 1 λ` and replies with `ML2 3 \n`.

### libacme window file offsets

Use fresh private windows containing `aλbλc`. Compare C `winread`,
`winwrite` and `winseek` with Zig `readBytes`, `write` and `seek`.
Read one then two bytes from body. Its offset reaches 3. Seek back
two bytes, then attempt another three backwards. The latter fails
and a three-byte read still returns `λb`. Seeking to the end returns
0, the length reported by the Acme file stat.

Set the rune address to `#1,#4`. A one-byte xdata read returns
nothing. A three-byte read returns `λb`, then a two-byte data read
returns `λ`. Replace `#1,#3` with `Ω` via data. The data offset is
4. Write bytes CE and BC separately to body. Its offset reaches 2.
Seek to the beginning and read back `aΩλcμ` in eight bytes.

### libacme window cleanup

Use `newwin` and `Window.connect` with a null id against separate
private Acme servers. Name the new window `scratch-λ`, write `aλbc`
to body and set the address to `#1,#3`. Read the tag, open event
and consume the first menu change. Call `winclosefiles` or
`Window.closeFiles` twice. The next address read gives 0 and 0 and
the body offset is zero. The body still contains `aλbc` and the tag
again contains `scratch-λ Del Snarf Undo Put | Look`. A regular
`del` fails because the file is modified. Force deletion of this
disposable window with `windel(w, 1)` or `Window.del(true)`.

### libacme event channel

Feed C `wineventchan` a private `Win` with the following event bytes
buffered and an `fsread` stub returning EOF. The last record ends
with a space and has no newline.

```text
MX1 1 2 0 \nMX0 3 0 3 Del\nKI0 1 0 1 x\nKI0 1 0 1\x20
```

The first two receives yield `MX 0 3 2 Del` and `KI 0 1 0 x`
with the expanded range and original flag on the first event.
The last receive yields nil. The Zig `Events.pump` test splits the
expansion across two 9P reads and checks for a closed queue after
the same pair of events.

### lib9pclient file cursor

Run C `read.c`, `write.c` and `seek.c` with a private `CFid`,
`msize = IOHDRSZ + 4` and a stub for `_fsrpc`. Return successive
counts of 2, 1, 0, 3, 2, 1, 0, 4, −1, 1, −1 and −1. Negative
counts indicate failed RPCs. The Zig file cursor test uses encoded
9P responses for this sequence.

* `fsreadn` of six bytes reads at 0, 2 and 3 and returns three.
* `fspread` of two bytes at 9 clamps a three-byte reply to two.
* `fswrite` of abc writes at 3, retries c at 5 and returns three.
  An empty write sends one request at 6.
* A relative seek by −10 fails and leaves the cursor at 6.
* `fspwrite` of five bytes at 20 returns four after failure at 24.
* The next two six-byte `fsreadn` calls return one and then an error.
  The final cursor is 7.

### lib9pclient directory reads

Encode two stat records with C `convD2M`, using names `abc` and
`second` and the same uid, gid and muid of `x`, `y` and `z`.
Supply a private `fsread` stub to `lib9pclient/dirread.c` and repeat
from offset zero for each case.

* Split at byte 17, then return EOF. `fsdirreadall` returns both entries
  in wire order. A single `fsdirread` fails on the first fragment.
* Return the complete pair followed by an error. `fsdirreadall` still
  returns both entries.
* Fail the first read. `fsdirreadall` returns an error.

The Zig tests also check malformed trailing data, ownership across
subsequent RPCs and sorted `9p ls` output after a split size field.

### lib9pclient access and metadata operations

Run C `access.c` with private `fsopen`, `fsdirstat` and `fsclose`
stubs. Mode 0 calls stat. Modes 1 through 8 open with modes
3, 1, 2, 0, 3, 2, 2 and 0 respectively, then close the fid.

Pass `fsdirwstat` a `nulldir` with length 5 and a name containing
`next`, a NUL and `ignored`. Make `fswalk` return fid 42 and the
RPC stub fail. The Twstat carries 53 bytes with name `next` and mode
4294967295. The function closes fid 42 and returns −1. The Zig tests
also check that a second error during close preserves the open error,
that a failed second walk clunks the first batch's fid and that a
loopback ramfs truncation is visible in a later stat.

### lib9pclient multiplexed reads

Use `fsinit` on one end of a private full-duplex pipe. Have the peer
return version 9P2000 and msize 8192. The version request has tag 65535.
Launch two libthread readers calling `fsread` for one byte on fids 2
and 3. Wait for both reads on the peer before answering. With fid 2
first, the requests have tags 0 and 1. Reply to tag 1 with b and then
tag 0 with a. Fid 2 receives a and fid 3 receives b.

The Zig loopback test uses a `Multiplexer` after version negotiation
and checks both reply buffers after both readers finish. A second
fixture checks tag reuse, unrelated replies, per-client error text and
a reply type mismatch.

### lib9pclient fid lifetime

With a private C `CFsys` initialized with one reference and no attached
fids, call `_fsgetfid` 35 times. The IDs are 0 through 34 and
`nextfid` is 64. Set fid 2's offset to 88, mode to 2 and qid path to
55. Return fid 33, then fid 2 using `_fsputfid`. The next two IDs are
2 and 33. Reused fid 2 has offset 0, mode −1 and qid path 0.

The Zig tests reserve ID 0 for the root. The first walk failure needs
no clunk. Failed opens and creates clunk the walked fid. Tremove consumes
the fid even if it fails. Every path returns the number to the free list.
The loopback ramfs test also creates, writes, reopens and removes a file.

### lib9p read-only fid dispatch

Run the C mntgen Srv over private stdin and stdout with no namespace
posting. Negotiate 9P2000 with msize 128 and attach fid 1. Send the
requests in the mntgen read-only fid test in order. The first read
succeeds before open. A duplicate open reports a protocol botch and
a subsequent walk cannot clone the open fid. A rejected remove still
consumes the fid, so the final clunk reports an unknown fid.

With the C read callback replaced by one that fills the requested
buffer, a 1000-byte request at offset zero returns 104 bytes. The Zig
fontsrv test uses a cached 120-byte descriptor and checks the same
limit before and after opening the file.

### 9660srv open fids and directory positions

Generate a disposable ISO with a single regular file using C
`dump9660 -M -s src cd`. Run the C 9660srv request loop against a
private socket pair, keeping it in the foreground and stopping on EOF.
Attach fid 1 and send the sequence from the Zig ISO open-fid test.
An unopened read fails, ORCLOSE is rejected, and a failed remove
leaves the opened fid available for stat. After reading the root
directory, clone the fid with a zero-element walk. A read at the
previous directory byte count on the clone returns EOF. A walk from
the open root to the regular file allows reading without another
open. Opening that walked fid reports `open on open file`.

### ramfs parent permissions on remove and clunk

Run the C `ramfs -i` over private pipes and attach once as the owner
and again as visitor. Walk the built-in file as visitor and open it
with ORCLOSE. The first attempt fails with permission denied. Change
the root mode to 0777 through the owner fid, retry the open, and walk
the same file on a separate visitor fid. Change the root mode to 0755
and record its mtime. After a second, an explicit remove on the second
file fid fails. Clunking the first file fid succeeds and removes the
file without changing the recorded parent mtime. Clunking an unused
fid also succeeds.

### lib9p server fid pool

Install a destroy callback on the C `allocfidpool` that logs the fid
number and its aux label or blank. Allocate fid 4, label it one,
close the allocation reference and retain a lookup. A duplicate
allocation returns nil and logs a blank fid. Remove and close the
map reference. A new lookup now returns nil and the destruction
count is still one. Allocate fid 4 again, label it two, close the
old lookup and close the new allocation reference. Freeing the pool
completes the log in order of blank, one and two.

The Zig tests cover that sequence and a fontsrv partial walk followed
by clunk and ID reuse while a request retains the original cached data.

### lib9p request references

Create private C request and fid pools with callbacks logging IDs.
Allocate requests 10 and 11 and attempt a duplicate 10. Request 10
owns fid 4. Request 11 owns newfid 5, afid 6 and a lookup of request
10 as its oldreq. Remove all fid map references and retain a lookup
of 11. Remove and close both requests. Only the rejected duplicate
has been destroyed. Closing the held lookup logs fids 5, 6 and 4,
then requests 10 and 11.

The Zig mntgen test also retains a request over a clunk. Its generated
directory survives until the last request reference is released.

### lib9p server response and flush order

Use a private pipe for the C Srv output, allocate a Tread request on
tag 7 and call `respond` on four flushes. Flush tags 8 and 9 refer
to 7, tag 10 refers to 8, and tag 11 refers to absent tag 99. Reply
to 7 with the error denied. Reuse tag 7 for a read returning xyz
and flush it with tag 12 before replying.

The wire order is Rflush 11, Rerror 7, Rflush 8, Rflush 10,
Rflush 9, Rread 7 and Rflush 12. Zig also checks duplicate tags,
late responders, and encoding borrowed data before closing the
last fid reference and writing the response.

### lib9p server loop and deferred request ownership

Run a private C `srv` on stdin and stdout with start, end, read and
write callbacks. Attach fid 1 and open it for read/write. Hold the
Twrite carrying old and its subsequent flush until a Tread callback
returns the saved write bytes. Then acknowledge the write and clunk
the fid. With negotiated msize 128 the start and end callbacks report
8216 and 128. The reply tags are NOTAG, 1, 2, 5, 3, 4 and 6.

The Zig lifecycle test checks that order and payload. A separate
fontsrv wire test checks session cleanup on a truncated next frame.

### mntgen responder and attach checks

Run the C mntgen Srv with argv0 set to mntgen on private pipes.
Use tag 1 for each message in the Zig responder test and msize 128.
Authentication on fid 1 fails and releases it. Attaching with afid 77
fails with unknown fid, and retrying without authentication succeeds.
Reusing fid 1 takes precedence over an invalid attach specifier or
authentication error. Attaching fid 2 with afid 1 succeeds only after
the invalid specifier is cleared. Walk to x, flush an absent tag and
clunk the walked fid. The next root read is empty. Walk to x again
and disconnect with the fid live to check session cleanup.

### lib9p root attach and default authentication

Run the C lib9p Srv over private pipes with argv0 set to fontsrv,
no auth callback and an attach callback returning the root directory
qid for any name, as in fontsrv xattach. Send the seven requests in
the fontsrv fid validation test with aname x and tag 1. Check that
Tauth reports the server name, a failed attach releases its number,
and a duplicate fid takes precedence over an unknown afid. The last
two attaches succeed with an existing afid and with afid equal to
the newly allocated fid. The mntgen test exercises the same lib9p
helpers with its additional attach name check.

### lib9p version renegotiation

Drive the C mntgen Srv over private pipes with Tversion 9P2000 at
msize 512 and attach fid 1. Renegotiate with 9P2000.u at msize 24,
open fid 1, then renegotiate again with 9P2000.u at msize 128.
Both replies use 9P2000 and the requested size. A second attach of
fid 1 reports duplicate fid, and reading the empty root still works.
The Zig responder keeps its frame cap and rejects unsupported versions
and sizes below IOHDRSZ. The C server aborted on version wrong and
when opening the root after negotiating msize 21.

### lib9p readbuf, readstr and fontsrv subfont reads

Call the original fontsrv xread with a cached Memsubfont in fid.aux,
qid.path Qsubfontfile and a stub load function. Use an 8 by 4 GREY1
image, n 32, height 4, ascent 3 and 33 zeroed Fontchars. For count
512 at offsets 0, 59, 60, 63, 64, 297, 298 and 299, capture the
counts in a stub respond. They are 60, 1, 4, 1, 234, 1, 0 and 0.
The header goes through readstr. Bitmap and metrics go through
separate readbuf calls, each with its own relative offset.

### lib9p control commands

In a private C fixture include src/lib9p/parse.c with respond renamed
to a stub that captures the error string. Install the quote formatter
and pass a four-field set command followed by a variadic wildcard in
the Cmdtab. The quoted set command in the Zig test resolves to the
first entry and preserves the empty final field. A two-field set fails
without trying the wildcard, whitespace alone reports an empty message,
and an unterminated quoted field loses its final newline. With the
format string failed, a hi command followed by twelve repetitions of
long word in a single quoted argument yields 118 bytes ending in
lon, a closing single quote and a closing double quote.

### lib9p synthetic file tree

Use the pinned lib9p alloctree with ann, staff, mode 0755 and a
destroy callback logging names. Create directory a without a uid and
file a/b owned by staff with DMAPPEND, DMEXCL and mode 0421. The first
child has path zero and muid unknown. The file has path one, qid type
0x60 and grants combined permissions 7 to staff only. Walking a/b/../
returns a and removing it fails because b is still linked.

Create root child c, open the root directory, remove c and create d.
A two-byte read returns zero and the next full read lists d then a.
Remove b, a and d. The C destroy callback logs c, b, a and d. The Zig
test additionally holds b across removal, closes the tree and injects
allocation failures at each allocation during nested creation.

### lib9p default tree responder

Run a C Srv on private pipes with no callbacks. Set argv0 to tree,
create the ann/staff tree above with a and b, then replay the 28
requests in the lib9p tree responder test with msize 512. A partial
walk releases the destination fid. Opening b for read and write as
staff succeeds but reading returns no srv->read. Removing b as staff
fails and clunks the fid. Reading a with count two, then count 512,
returns zero bytes then a 65-byte stat. Offset one fails and offset
zero at the end still returns zero bytes. Check the remove diagnostics
for nonempty a and root. Removing a/b as ann succeeds and walking the
same path again returns one qid.

### lib9p tree file callbacks

Include the pinned src/lib9p/ramfs.c in a private fixture with threadmain
renamed. Serve fs over private pipes on an ann/staff tree with mode 0755.
Wrap fsopen to reject mode 1 and fswrite to reject offset 900 and report
a successful two-byte write at offset 800. Replay the 19 requests in
the Zig tree callback test. At msize 128 the 105-byte write stores
104 bytes, and a 512-byte read returns those 104 bytes. Stat shows
version 1 after the write and after the rejection, then version 2 after
the short write. Reopening with truncation after a failed open clears
the length and leaves version 2.

### lib9p tree stat, wstat and remove callbacks

Replay the 24 requests in the 9ptree metadata test against a private
C Srv. Create x with length zero and y with length one. The stat
callback adds seven to the reply only. Remove rejects empty files.
Wstat rejects length 42 and otherwise applies an explicit length.
A rejected remove consumes the fid but leaves x in the tree.

The pinned OpenBSD amd64 C server stores the 32-bit Qid.vers wire
value in a 64-bit unsigned long. Complementing 0xffffffff therefore
rejects even a length-only update as a qid change. Preserve the native
C width in the responder. To check the 32-bit branch separately, use
a temporary copy of srv.c with the two swstat casts from ulong to
uint. This simulates the comparison width on the same host. In that
fixture, the length 12 update succeeds despite an incorrect inner
size word and stat returns 19. Both fixtures reject trailing bytes.

### lib9p tree connection and attach hooks

Serve an ann/staff tree on private pipes using the pinned C Srv.
Create x followed by a private directory with mode 0700. Have start
and end log msize. In attach, reject aname private unless an existing
afid belongs to ann. On success use walkfile to replace the root fid's
file and copy its qid to the fid and reply. The 11 requests in the
tree lifecycle test invoke attach four times and report sizes 8216
then 256. Unknown afids and duplicate fids fail before the callback.
The rejected attach releases fid 2. Both bob and ann can subsequently
attach to private using afid 1, but only ann can open the directory.

### lib9p flush callbacks

Run a C Srv with read and flush callbacks over private pipes. Hold
reads on tag 7. Acknowledge flushes 8, 9 and 15 from the callback,
which queues them behind tags 7, 8 and 11 respectively. Unknown tag
99 causes an immediate reply to flush 10. Tag 11 flushes itself and
stays pending. For flush 12, complete the held read with cancelled
before acknowledging the flush. For flush 14, return finished on the
held read and defer the flush reply. Accept a new read on tag 7.
Read 20 completes flush 14, replies reused on tag 7, then returns EOF.
The Zig wire test checks all five callback calls and the twelve reply
tags. Neither tag 11 nor tag 15 gets a reply. Connection teardown
releases both without retaining a self-reference.

### lib9p walkandclone callbacks

Serve the C mntgen Srv over private pipes. After attaching fid 1,
walk a then .. with newfid 1 and check the lib9p diagnostic for an
unimplemented feature. The source remains at root. Walk a then b on
newfid 2. Only one qid comes back, fid 2 is absent and the root read
is empty. Repeat with a then .. and read a from the root directory.
Walking to a again on fid 3 and clunking that fid removes the entry.
A single component containing a/b yields a stat with that name.

With the C fontsrv xattach and xwalk1 callbacks and no available fonts,
walk .. twice on the same fid to get the same lib9p error. Walking .
on a different fid reports file not found. Walking .. then missing
returns one qid and allows reuse of the new fid number for a clone.

### lib9p tree auth callbacks

Use a private C Srv with a synthetic auth callback, read and write
callbacks, and a destroyfid counter. Initialize auth state before
rejecting bob. For ann use ORDWR and QTAUTH with path 99. Read from
hello with readstr and record a boolean when write is called. The
attach test hook checks that boolean and matching usernames. These
synthetic events check callback order only.

Replay the 17 requests from the auth fid test at msize 128. Rejected
auth releases the number. A duplicate skips the hook. The rejected
attach leaves the auth fid live for read, write and the next attach.
The 105-byte write reports 104. Reject reopening or cloning the open
auth fid. After clunk, attach reports unknown fid. Reuse the number
for another auth and check that remove reports remove prohibited.
The destroy callback observes three auth states in total.

### lib9p tree cleanup hooks

Use the pinned C Srv on private pipes with root ann/staff mode 0755
and file x mode 0600. Mark the fid and request auxiliary pointers
separately during attach and open. Log destroyfid, destroyreq and the
tree destroy callback while replaying the ten requests in the tree
cleanup test. Duplicate attach destroys a blank fid. Clunk releases
the opened fid with file x still visible. Successful removal destroys
x before the fid, and the fid no longer points to a file. Failed
removal of the root also clears its file pointer. Each request is
released after its fid, including the immediate flush response.

### lib9p integer map and pools

Call allocmap with a logging retain hook. Insert a at key 129 with
caninsertkey and check a second attempt fails. Insert c, d and e at
keys 1, 128 and 257. Replace 129 by f and check the returned value
is a. Look up 129, delete 1 and look up 1 again. Insert g under the
maximum unsigned long. Only the successful lookup retains f. Freemap
calls the destroy hook on d, e, f and g in that order. The Zig pool
test also injects allocation failures when adding colliding entries.

### lib9p server request decoding

Use a private C Srv with attach, walk1, read and write callbacks at
msize 128. Insert NUL before a suffix in the user, attach name and
walk component. The callbacks only see the string prefixes. Send
three bytes with an interior NUL, a 105-byte payload and an empty
write. Their callback counts are 3, 104 and 0. The byte after each
payload is zero. Return empty followed by NUL and a suffix as the
last error. A 900-byte read request reaches the callback with count
104 and returns all three bytes of an x, NUL, y binary reply.

### fontsrv local dump through lib9p read callbacks

Include the pinned C fontsrv main.c in a private fixture with the main
entry point renamed and stub font discovery. Set pflag to 2 and call
dump on "." with no faces, then with Face0 through Face99. The first
dump emits nothing. The second emits 791 bytes, including a single
leading byte 1 followed by all 100 names and directory suffixes.
Calling dump on Face0/not-a-size/font reports Face0/not-a-size as the
failed path and emits no marker. The Zig test also compares a packed
subfont larger than 4096 bytes against the concatenated local reads.

### fontsrv size and subfont walks

Use the same C fixture with a single face named Face and range[2] set.
Call xwalk1 from Qfontdir for the decimal spellings in the Zig test.
Compare qid.path, QSIZE and QANTIALIAS, including 009, 257, 513 and -1.
From Qsizedir at size 12, compare subfont names with a sign, whitespace,
a 0x prefix and extra leading zeroes. The private 9P test also compares
Fixed/+015/x0x0040.bit with the canonical Fixed/15/x000040.bit.

### lib9pclient formatted writes

Link the pinned src/lib9pclient/print.c against lib9 with a stub fswrite
that records each buffer and returns its length. An empty format returns
zero without calling fswrite. With format `%s%s %d`, 255 copies of x, λ
and 42, fsprint returns 260 and sends two buffers of 255 and 5 bytes.
Returning one less than the requested length for abc makes fsprint
return -1. The Zig fixture simulates the short flush with a two-byte
Rwrite followed by Rerror and verifies that the cursor advances by two.

### lib9pclient authentication and attach

Drive the C lib9pclient over a private socket pair. Run fsinit, then
fsauth twice and fsattach twice with user ann and attach name vol,
returning Rerror for the first call of each pair. Both Tauth requests
use afid 0 and both Tattach requests use fid 1 with afid 0. Close
the authentication fid, then fswalk the attached fid with a nil path.
The resulting Twalk clones 1 to 0 with zero names. Close the clone
and attached fid, then attach without authentication or an attach name.
The last request reuses fid 1 and carries NOFID and an empty name.

### lib9pclient root ownership

Use a C fsinit session with no root and a private socket pair. Authenticate
on fid 0, attach fid 1, close the authentication fid, then install fid 1
with fssetroot. Walk dir to fid 0 and replace the root with that fid.
The C client issues no clunk for the replaced root and immediately reuses
fid 1 to walk sub. Closing sub and unmounting clunk 1 then 0. A separate
loopback test verifies that a borrowed session root survives mux cleanup.

### lib9pclient version negotiation

Run C fsinit against a private socket pair and return 9P2000.u at msize
8192. Call fsversion with msize 4096 and an eight-byte buffer containing
9Pext. Reply with 9P-extension at msize 2048. C returns 2048 and leaves
9P-exte followed by a NUL in the buffer. Reuse the buffer at msize 1024
and return Rerror. The buffer remains unchanged. Each version request
uses NOTAG, then fsattach and fsclose both use tag zero.

### lib9pclient final walk qid

Mount the C client on a private socket pair. Reply to Tattach with path
42, Twalk with paths starting at 10, and Topen with path 99. Opening
a/b reports path 11 through fsqid. A walk of 16 components followed by
a slash and dot sends a second Twalk with no names and reports 42.
Ending with just the slash sends one Twalk and reports 25.

### Upas filterkit deliver

Run `NINE=zig-out/bin/9 python3 tests/upasdeliver.py` for isolated local
delivery. Set REF_DELIVER to the absolute path of the C command for a
second run over the same cases in another temporary directory. Each
fixture provides its own PLAN9, log/mail, address file and mailbox.
The C source uses main with a threaded exit macro. For a standalone
fixture link deliver.c, readaddrs.c, common/appendfiletombox.c and
common/libsys.c with libString, libbio and lib9. Supply wrappers mapping
threadexitsall and do_not_call_exits_in_threaded_programs to exits.
Supply L.mbox for the C test on hosts that reject creation with DMEXCL.
The port uses an advisory lock on this file and tests its creation.
