# Acme keyboard comparisons

These checks used plan9port `5eb5c9fa` on a private Xvfb display, temporary
home, files and namespace. The driver in `tests/rio-reference.py` supplied
the display and XTest events. Each Acme ran with one column in an 800×600
window. Read `acme/1/body`, `tag` and `rdsel` with 9p to inspect results.

- **KEY-01** Click the body at the start of `word abc`, type `y`, move to
  the file tag without clicking and type `tag`. Move back over the body and
  type `abc`. Both editors produced `yabcword abc` with `tag` appended to
  the file tag. Running with `-b` gave `ytagabcword abc` and an unchanged
  tag. The Zig tests also exercise different columns, header text and the
  tag box where typing has no effect.
- **KEY-04** In both editors typing `abcd` and pressing Escape made
  `rdsel` return exactly `abcd`. Typing `y` replaced that selection.
- **KEY-06, KEY-17** Start with `Undo`, `Redo`, and `word def` on separate
  lines. Insert `abcd` before `word`. In upstream Acme, middle-clicking
  Undo removed all four letters. Redo restored and selected `abcd`.
  Typing `k` and invoking Undo restored the selected `abcd`. Inserting
  `abcd`, Enter and `xyz` before `word` instead, Undo removed only
  `xyz`. The Zig tests check the same undo boundary, event delivery,
  UTF-8 selections and undo past 1024 independent edits. Upstream's
  history capacity was not measured.
- **KEY-09, KEY-16** With `Paste` on its own line, type `xyz`, select
  the run with Undo then Redo, type `k` over it and middle-click Paste.
  Both editors produced `kxyz` with `rdsel` equal to `xyz`. This checks
  the replacement snarf and paste selection independently of the desktop
  clipboard implementation.
- **KEY-04, KEY-09** After `abcd`, type `xyz` as a new run and press
  Escape twice. In both editors the body returned to `abcd`. Type `abc`,
  press Escape, then Ctrl-H. The resulting prefix was `abc`, confirming
  that Backspace also erased the preceding `d`.
- **KEY-02, KEY-07, KEY-08, KEY-10** Start with several hundred lines and
  select a newly typed `abc` with Escape. In the reference editor End,
  Home, Down and Up all left `rdsel` equal to `abc`. From the first line
  `abcword abc`, Ctrl-E Ctrl-W left `abcword `. Ctrl-A followed by `yes`
  prepended `yes`. Moving the insertion point to the start of the next
  line and typing Ctrl-U removed the preceding newline.
- **KEY-13** At the end of the file tag, type `file`, Tab, `cmd`,
  Enter, `abc`. Both editors preserved the tab and newline in the tag
  and left the body unchanged. Ctrl-W removed `abc`, Ctrl-U removed the
  newline, then typing `xyz`, Left, `k` appended `xykz`. A separate
  button 1+2 cut across two body lines followed by 1+3 in the tag pasted
  both lines. The selected endpoint differed by one letter with the
  different fonts. Command prompts stay single-line, and keyboard paste
  still refuses to introduce a newline within the native filename.
- **KEY-05** Tap and release Alt before each of `'e`, `ab` and `X03bb`.
  Both editors returned the UTF-8 prefix `é↔λ` in the body. The arrow
  also exposed a generated-font allocator lifetime bug, verified fixed
  by repeating this same run. `src/keyboard.tbl` is plan9port's
  `lib/keyboard` from the reference revision.
- **KEY-20, MOUSE-04** In both X11 editors, select across two lines with
  button 1 down and tap Control. The selection was cut immediately.
  Release, hold button 1 at the end of the tag, and tap Alt. The cut
  lines appeared in the tag. Releasing button 1 ran no command.
- **KEY-18** Compiling the command modifier conversion from
  mac-screen.m with z and Command gave 0xf17a and adding Shift gave
  0xf15a. The Cocoa queue previously dropped both. A unit test now
  checks both values. Physical AppKit dispatch still needs a Mac.
- **KEY-19** Set the private Xvfb keymap before launching each editor.
  With `setxkbmap -layout ru`, the physical Q key with and without Shift
  produced `йЙ`. With `-layout de`, Q, Shift-Q and AltGr-Q produced
  `qQ@`. After toggling Num Lock, keypad 1, plus and 2 appended `1+2`.
  The port originally returned no Russian or keypad characters and a
  plain `q` for AltGr-Q. Both layouts now match the reference editor.
- **MOUSE-13, KEY-23, KEY-24** In both editors, button 3 on `buf` in
  `buf->len,` selected the next `buf`. With local files present, clicking
  `foo.c,` opened `foo.c` and `other:12:5: warning` selected line 12
  including the newline. The column number was not part of the address.
- **KEY-25, KEY-27** Files with lines named `line1 text` through
  `line24 text` gave matching selections for `other:/line[35]/` and
  `other:?line[56]/`, namely `line3` and `line6`. Plan9port closes
  a backward pattern with a slash. The port also accepts sam's paired
  question marks. With the caret between `abc3` and `abc2`, Shift and
  button 3 on the earlier expression `:/abc[23]/` selected `abc3`.
- **KEY-28, KEY-29** With a 15-pixel font, 800×600 frame, first body
  row at y=50 and `word` on lines 1 and 101, right-clicking the first
  match landed at (20,196) upstream and (20,331) before the change.
  Both editors now land at (20,196) and wrap to (20,61).
- **KEY-31** Executing `Incl include-a include-b` and looking up
  `<abc.h>` present in both directories opened `include-b/abc.h`
  in each editor. A second comparison with duplicate `ar.h` in the
  installation and /usr/include confirmed the reference selected
  /usr/include/ar.h. Pointing objtype to a temporary architecture
  directory resolved a unique `mytest.h` there. With no system
  `9p.h`, clicking the 9 in `<9p.h>` expanded just `9p`. All three
  event traces now match. Windows retains the
  installation's include directory.
- **KEY-32** With a regular file named `notdir`, clicking the word
  component of `notdir/word` selected `word` in both editors after the
  filename and literal lookup fix.
- **KEY-14** In both editors Ctrl-W twice at the end of a clean file
  tag restored `Del Snarf | Look `. With an unsaved edit the result
  was `Del Snarf Undo Put |`. The next body keystroke preserved the
  restored menu. An additional unit test checks `nomenu` and a custom
  suffix following the bar.
- **FS-09** With a 9P reader holding `1/event`, button 3 on `buf->len,`
  gave flag 2 followed by flag 0 and `buf`. The same click on `foo.c,`
  and `foo.c:2:5:` gave flags 7 then 5, and the full temporary path with
  either no suffix or `:2`. An address alone (`:2`) gave flags 3 then 1.
  Both editors now produce these flags and expansions. The rune
  coordinates still refer to the shorter original text.
- **FS-10, FS-11** No change needed for genuine event replies. On the
  installed binaries, sweeping `Tab 3` gave flag 1. Replying with the
  original gesture set the tab width to 27 pixels. A reply for
  `echo harmless` produced `harmless` in the directory's `+Errors`.
  Selecting `buf` via `addr` and `dot=addr` and returning the event
  for `Send` appended `buf` and a newline. All three matched plan9port.
  The port's protections for unobserved or stale gestures remain.
- **KEY-26** Preselecting line 1 through 9P and clicking button 3 on
  `:2oops` and `:2.` selected line 2 upstream. The port rejected both
  selections until the look parser accepted an address prefix. For
  `:2,99` and `://`, both now leave the selection intact and print
  `address out of range` and `no previous regular expression` in
  `+Errors`. Clicking `:3,1` upstream printed `addresses out of order`,
  now covered by a reversed-range unit case. Direct writes to `addr`
  still reject trailing junk and, for safe slicing, reversed ranges.
  Upstream accepted a direct write of `3,1`.
- **MOUSE-14, KEY-21, KEY-22, FS-14** Used private Xvfb sessions and a
  temporary namespace with two explicit rules. Messages from Acme went
  to a capture reader, other text went to `edit`. No programs were
  launched by the rules. Upstream, clicking the second rune in
  `αb!c, xx` sent the six bytes of `αb!c,` with `click=1` and the file's
  directory. A selected `b!c` had no click attribute. Sending a file
  with `addr=2` selected its second line. Two `plumb -i` messages gave
  clean windows named `show` (via `filename`) and `Untitled-1`. `B bee`
  opened the local file. Before this change the port sent no message
  and the plumber reported no reader. Both the upstream and Zig
  plumbers now give the matching results with graphical Zig Acme.
  Exiting the port with the reader still subscribed returned status 0.
  Offscreen 9P-only Acme remains unsubscribed. Synthetic 9P look
  replies stay local so they cannot invoke programs via plumbing.
- **MOUSE-12** Append `word` to a file tag, hold its event file open,
  and click after the tag at x=485, 515 and 725. Upstream emitted
  `Mx48 48` or `Ml48 48` and the corresponding expansion `44 48` for
  `word`. The port previously emitted nothing. All six now match.
- **MOUSE-15** Covered by the visible and distant lookups for KEY-27
  through KEY-29 and failed lookup checks for KEY-26 and KEY-32.
- **MOUSE-21** With 1,000 lines of ten runes each and a body starting
  at y=50, button 2 at x=6 and y=285, 400 and 579 yielded first lines
  425, 635 and 962 in both editors. No rounding change was necessary.
  Buttons 2 and 3 at x=12 and x=15 generated the same second-line
  text events as x=16 in both. The wheel differed. Down at x=6, 12,
  15, 16 and 11 showed lines 0, 1, 2, 3 and 3 upstream and 0, 0, 0,
  1 and 1 in the port. Including the four-pixel gap in the text target
  now gives the upstream sequence.
- **FS-22** With an event reader attached, type `xyz`, cut it with
  a 1–2 chord and paste it with a 1–3 chord. Both editors now report
  three `KI` records, then `MD` and `MI`. Returning a genuine button 2
  `Undo` event gave `MD`. Returning `|echo done` over a four-rune
  selection gave `ED0 4` then `FI0 5`. The port previously reported
  all of those edits with keyboard origin.
- **FS-23** With the same reader, `name renamed` reported `Fd0 26` and
  `Fi0 7`. Writing ` More` to tag gave `Ei`, then `cleartag` gave
  `Fd19 34`. `menu` and `nomenu` replaced only the changed text
  through the bar, giving `Fd18 19` then `Fi18 28` and the inverse.
  Opening event on a dirty file removed the file commands with
  `Ed37 47` and `Ei37 38`. The port now matches these records. In
  a separate trace, typing xyz with menu enabled gave Kd and Ki
  before the three KI events. Then clean emitted nothing until the
  next click, which gave Md and Mi. Replacing the keyboard input with
  a body write, ending the typing with a newline, or reading body
  before clean instead produced Fd and Fi immediately on clean.
  Both editors now match these four private X11 traces. The port
  previously emitted KI before the menu and removed Undo Put at once
  using the previous edit's origin.
- **FS-06** Held a single read/write 9P fid on `1/addr` throughout
  the comparison. After setting `#6,#9`, typing `xyz` before
  `word abc` kept the address at 6,9 upstream. The port previously
  changed it to 9,12. Both now select `d a` on `dot=addr`, advance to
  7,7 on a data write of λ and keep 26,26 when appending three bytes at
  EOF. A later shrink clamps a past-end address to 28,28.
- **KEY-11, KEY-12, KEY-41** Confirmed the existing additions using a
  CRLF file. At the start of the body, Ctrl-C, Delete and Enter inserted
  bytes 03, 7f and 0a upstream. The port used the clipboard shortcut,
  deleted the first letter and inserted CRLF. The default now inserts these three bytes.
- **KEY-38** In a directory containing `file01` through `file24` both
  editors returned the same three rows of eight tab-separated names
  in a single 800-pixel column using `lucm/unicode.9.font`. Earlier
  probes with different fonts predictably gave different row counts.
- **KEY-15** The trailing-space comparison is under CMD-20 in
  [the file checks](parity-files.md), along with the file and command
  findings for KEY-30 and KEY-33 through KEY-42.
- **FS-27** See KEY-01 for `-b`. With a valid temporary dump and an
  extra file argument, the installed reference loaded only the dump
  containing `abc`. With an invalid dump, it opened the file and a
  warning. The port previously returned Usage for both. Both paths
  now work. The parse warning is shorter in Zig.
  Using `-m` with private helper scripts showed that Acme asks
  `mount9p - <mountpoint>` to mount a connected descriptor and
  refuses to open the absolute mount point itself. The installed
  test checks the connected Unix socket without mounting anything.
  The Zig fallback passes the explicit service address to 9pfuse.
  Actual kernel mounts and Windows mount support were not exercised.
  The reference's `-D` enables libthread tracing to /tmp/acme.tlog.
  The Zig port logs service and worker lifetimes to a new
  `acme.tlog` in the private namespace, leaving stderr intact.
- **FS-37, FS-38** Read the root directory with a private 9P client
  and then walk to 1 and stat it. The reference listed 1 with mode
  0700, while the stat named it `.` with mode 0500. The port used 1
  and 0500 in both places. Both records now match the reference.
  When the environment supplied a synthetic USER, upstream still
  expected the local Unix account on attach. The port previously
  accepted every name. It now accepts the configured username and
  the native local account for interoperation, and rejects unrelated
  names before allocating a fid. This protocol check relies on namespace
  permissions to control access.
  The tests cover the native and Zig 9P clients and a private namespace.
- **MOUSE-16** Swept from (16,200) to (16,635) on a 1,000-line file
  with 10 runes per line, 800×600 window and 15-pixel font. Three
  consecutive holds of about 140, 440 and 730 ms selected 280, 310
  and 330 runes upstream. Zig previously selected 260 each time.
  Both now give the upstream sequence, with a possible one-step
  timing variation on a busy machine. A subsequent sweep up from
  (16,300) to (16,30) selected 240 runes. B2 and B3 sweeps both
  remained at 260 runes as in the reference. A Zig test uses exact
  synthetic timestamps for the 100 ms repeat, reversal and release.
- **MOUSE-03, MOUSE-27, MOUSE-28** See KEY-16, KEY-01, KEY-28
  and [the layout comparisons](parity-layout.md) for selection, focus
  and pointer movement.
- **MOUSE-08, MOUSE-09, MOUSE-11, FS-12, FS-13** See CMD-01, CMD-06,
  CMD-07, CMD-10, CMD-11 and CMD-18 in [the command checks](parity-files.md)
  and FS-10 here. Ordinary command output streams immediately. Direct
  filter output streams into the selection with one undo step.
- **MOUSE-19, MOUSE-20, MOUSE-29** See the held scroll buttons and
  button 2 drag in [the mouse checks](parity-mouse.md) and the box
  cursor comparison under VIS-15 in [the layout checks](parity-layout.md).
- **FS-26** Kept the port's protection against overwriting concurrent
  edits in wrsel. The selection pipe and wrsel unit tests exercise this.

### Layout box checks

- **MOUSE-23, MOUSE-24, MOUSE-25** Ran the same Xvfb gestures with
  plan9port and the port using the Lucida Sans 8 font at 800×600.
  Before the change three long files began at y=34,222,411 in the port
  and y=34,322,460 in plan9port. Opening them in sequence now splits
  the previous last body. Two button 1 clicks on the middle box move
  its neighbours to the same boundaries in both builds, first
  34,307,524 and then 34,247,554. Button 2 leaves the last tag at
  y=585, flush with the bottom. Button 3 keeps the pane maximized
  through a body click. The next button 1 box click restores all tags.
  [The shared layout test](acme-layout.py) also checks the initial pointer,
  9P index order, reorder in both directions, a button 3 flick, dropping
  at a chosen height, the column limits at x=94 and 580 and moving a
  populated column with buttons 2 and 3. The column gestures already
  agreed in the original comparison.
- **MOUSE-28** Repeated the window creation and closing sequence from
  `cols.c` with button 2 on `Zerox` at (28,55). The port previously kept
  the pointer over that command and then at (28,358) after clicking
  `Del` in the copy. Both editors now move to (15,340) in the copy and
  back to (28,55) on closing it. Closing the middle of three initial
  files moves the last file up to y=322, previously y=416. Pressing
  and releasing button 2 again without moving now executes `Del` in
  that file. The test uses the real tag layout since the temporary
  directory name affects the x coordinate.
- **KEY-03** In both builds, with an empty line and neighbouring file
  `pumpkin` and directory `zebra`, typing `pum` Ctrl-F produced
  `pumpkin `. Typing `zeb` Insert next yielded `pumpkin zebra/`.
  This used XTest and the actual X11 Insert keysym.
- **MOUSE-05** Skipped native touchpad testing. A private macOS AppKit
  desktop was unavailable. See [the mouse checks](parity-mouse.md)
  for the simulated Objective-C events.

### Mouse and command behavior

- **MOUSE-22** Button 1 held from (17,55) to (17,85) selected the first
  two lines. Scrolling down one notch while holding the button, moving
  to (17,115), then releasing kept those two lines selected upstream.
  The port previously selected five. It now ends the sweep on the
  wheel event.
- **MOUSE-30** Tested an empty second column at 800×600. A click or
  sweep entirely inside it with button 1, 2 or 3 opened no windows
  upstream. Holding button 2 there, moving into the first column over
  `Open` and releasing ran the local fixture program. Sweeping from
  the beginning of `Name` into the blank column and releasing also
  ran that word. The equivalent button 1 sweep selected the text up to
  the end of the line. The port now matches all these cases.
- **MOUSE-31, CMD-37** The private fixture supplied four harmless shell
  scripts in PATH named `Open`, `Name`, `Next` and `Run`. Each appended
  its own name to a temporary file. Both editors ran them in order
  using button 2. Clicking `Edit` alone then typing `xyz` inserted
  those letters into the body. Holding Shift during a button 1 sweep
  or button 2 click neither selected text nor ran the program. Shift
  with button 3 still searches backwards.

### CMD-24 graphical close

On a private Xvfb instance the reference editor advertised WM_TAKE_FOCUS
and _9WM_LOSE_FOCUS. It ignored two WM_DELETE_WINDOW messages.
Destroying its X window or disconnecting its own X client as rio Delete
does each caused exit status 1 and a fresh acme.dump, including the
unsaved text. The old port exited 0 on destruction and 1 on disconnection
without saving in either case. [The recovery test](acme-recovery.py)
now verifies both cases alongside SIGHUP on both installations. It
reloads each session and checks the original file was never modified.
The ordinary Exit command and Windows close request still use the dirty
window checks while the UI is available.

### MOUSE-28 tag resizing

Verified with `-b -W 800x600 -c1` on both editors. Click at (600,40) in
the file tag, move to (120,55) in the body and type a newline and abc.
The pointer now moves to (120,67), below the expanded tag. A wheel-up
at (130,55) collapses the tag and moves to (130,46). The old port left
the pointer at y=55 in both cases. A separate 9P probe found that
appending two lines to tag or using ctl cleartag preserves the old
frame height upstream. The port now keeps the old frame until relayout
and changes its height on an up/down wheel cycle. [The joint layout
suite](acme-layout.py) checks these cases.

### VIS-11, VIS-12 and VIS-13 command feedback

At 800×600 running sleep moved the rightmost row text pixel from x=211
to 251 on both builds. The command name disappeared when sleep exited.
Running false or clicking Edit left this row unchanged. Neither a
Running label nor a prompt appeared during the test.

Using /bin/sh for acmeshell on both builds, sweep the commands
`echo hello`, `false`, `echo problem >&2; exit 3` and `|false` on
successive lines. In the reference, the hello output marked +Errors
dirty and left an empty selection. Each failure cleared the dirty flag
and selected just its exit message. The old port left an empty selection
and a dirty +Errors after every command. The 9P index, body and rdsel
now agree after every step, including stderr before the status line.

### VIS-11, VIS-18 and VIS-24 caret pixels

On the private X11 display the port showed three extra black pixels
from the initial s of sleep at x=17, y=6–8. The reference copies an
opaque caret image. After changing the frame renderer, all black pixels
in the top row matched during startup, sleep, completion, false and Edit.
At 266 dpi the reference caret used a two-pixel stem and six-pixel
caps. Zig previously used a one-pixel stem and three-pixel caps at all
resolutions. The layout test checks a leading s at 192 and 266 dpi,
including explicit geometry where devdraw ignores the Xft resource.

### VIS-04, VIS-16, VIS-17 and VIS-21 crowded columns

Opened 4, 5, 6, 8 and 20 long files in reverse name order at
800×600 with one column, then executed Sort from the first file.
Five files initially started at y=34,322,460,523,540 in the old port
and y=34,322,445,493,556 in the reference. A short landing pane needs
to grow before the next split. The initial and sorted positions and
the pointer now match for all five counts. The layout suite checks all
20 tag positions and the 9P index order. With two Zerox operations
followed by opening another file and executing New twice, the final
six tags now start at y=34,172,310,448,511,528 in both editors.

### VIS-04, FS-15 and FS-20 client windows

In a two-column 800×600 editor with a long file on the left, walking
`acme/new/ctl` put the pointer at (495,52). After a button 1 click in the
left body the next two client tags started at y=322 and y=400, with index
order 1,3,4,2. Closing 3 via ctl moved 4 up to 322 with the pointer at
y=333. The port previously stacked clients uniformly on the left.
`tests/acme-layout.py` now reproduces these measurements on both editors.
Both follow appended body output when its old EOF is visible. With `-b`,
creating a client gives it keyboard focus. After a fresh button 1 click in
the original file, another client's show does not take that focus. The
Netfiles fixture now clicks its tag below the two-line starter file at
y=90, within the tag starting at y=82 on both editors.

### Layout and focus of +Errors

At 800×600 with two short files, writes to `cons` and `1/errors` opened
two windows at y=130 and 163 upstream. The port put them at 431 and 516.
Both now reuse the blank lines after each file, leave the pointer alone
on a subsequent `cons` write, and put the pointer just below the tag on
creation. On a two-column display the second tag wraps and the pointer
ends at (495,100). With `-b` in either editor, typing x after the first
`cons` write appends x to +Errors. The X11 filter fixture now selects
the intended client again before running its next command.

### KEY-03 selection and diagnostics

With neighbouring files `water` and `walk`, selecting `bad` in `wabad`
and pressing Insert left `wa` and listed both choices in the global
`+Errors` window. The port used to leave the selection and write to
the source directory's error window. The same selection in
`wabadother` now leaves `waother` without opening a new window.
Selecting `bad` in `watbad` completed to `water ` and one Undo restored
and selected `bad`. A nonexistent directory now reports
`error attempting completion: No such file or directory` in both.
For an empty directory plan9port printed OpenBSD's
`Undefined error: 0`. The port reports `empty directory` for that
case because there is no system error to translate.

### KEY-01, KEY-02, KEY-06 recheck at 47188aa4

The broad reports, including MOUSE-27 and CMD-27, no longer reproduced.
Skipped replacing the existing pointer routing, flag parser, control bindings
and unbounded history. In both editors the KEY-01 gesture above gave
`yabcword abc` by default and `ytagabcword abc` with `-b`. Ctrl-E,
Ctrl-W, Ctrl-A and typing `xyz` removed the last word and prefixed the
line. One Undo removed all of `xyz`. The existing Zig test undoes 1025
independent edits. The C source has no corresponding fixed limit.

A private Xvfb comparison with plan9port found narrower differences. Use
`abc`, a nonbreaking space and `def` on the first line, followed by
`Undo` and `Redo` on separate lines. Check the body and selection with
9P after each gesture. The patched port matched these reference results.

- Ctrl-E and Ctrl-W leave `abc` and its nonbreaking space. After restoring
  the line, type `xyz` at its end and press Ctrl-W. Undo restores `def`
  without the discarded `xyz`.
- Type `xy`, read the body through 9P, type `z` and Undo. Only `z`
  disappears. The same holds when typing and erasing an extra character
  between the read and `z`. Escape still selects across the read.
- Type `ij`, move to the tag and back without clicking, then type `k`.
  Undo removes just `k`.
- Insert `uvw` at byte zero and press Escape, then Left. Reading
  `rdsel` still returns `uvw`.

### Overtyping a selection after a mouse chord

In a private Xvfb display, open a temporary file containing `Undo`,
`Redo`, `Putall` and `word abc` on separate lines. Cut `wor` with
buttons 1 and 2, then paste it at the same position with buttons 1 and
3. Read `rdsel` to confirm that `wor` is selected. Type `ab`, then
execute `Putall`. In both plan9port and the patched port, the last line
moves through these states, verified by reading `body` and `rdsel`.

| Action | Last line | Selection |
| --- | --- | --- |
| Putall | `abd abc` | empty |
| Undo | `d abc` | empty |
| Undo | `word abc` | `wor` |
| Redo | `d abc` | empty |
| Redo | `abd abc` | `ab` |

For a separate check, type `xyz` at the start of the last line and press
Escape to select it. Type just `a` and execute Undo. This restores and
selects `xyz` in one step. If Escape follows `a` before Undo, restoring
`xyz` takes two steps. In plan9port's `texttype`, Escape marks the file
before committing the pending insertion.

### Escape and keyboard scrolling

The original KEY-07 and KEY-08 reports did not reproduce. In a single
480×400 column with `start`, a newline and 5000 copies of `W`, the
unmodified port and reference gave the same sequence of top rune offsets
for Down, Page Down, Up, Page Up, End and Home. Those offsets were 216,
741, 0, 0, 4366 and 0. To measure each offset, click at (18, 55), type a
unique marker, read the body and erase the marker with Backspace.

The narrower cases below did reproduce on the same private Xvfb display
with the Lucida Sans Unicode 8 font.

- At 350×400, End puts rune 4623 at the top. The old port used 4686.
  In `textshow`, if the frame still misses the target, Acme advances a
  rune and searches up to 256 more for the next newline.
- At 480×400, start with `start` and 200 lines of `ab`. Insert `xy`
  after `sta`, move Left then Right, and press Escape. The reference
  selects `xy`. Moving three times to the left from the end of the
  insertion instead selects `a`. Down or End before Escape leaves
  `xy` selected, and Enter before Escape selects `xy` plus the newline.
- Put `Undo` on its own line above `start`. Insert `x` before `start`,
  press Down and type `y`. The first visible line is again `Undo`.
  Middle-clicking it removes only `y`. Up at the top leaves the origin
  unchanged, so the same test with Up removes both letters.

### File, row and column tag selection

Repeat these KEY-04 and KEY-13 checks in an 800×600 one-column Acme.
The reference and patched port produced the same tag contents.

- Click the end of each tag, type `abc`, press Left then Escape and
  type `X`. The suffix becomes `Xc`. The old port produced `abXc`.
- In the row and column, continue with Right, `Q`, Enter and `b`.
  Sweep the header with button 1, cut with button 2 and paste into the
  body with buttons 1 and 3 to inspect it via `rdsel`. Both suffixes
  are `XcQb`. Acme ignores Enter in these headers.
- In a file tag, type `xyz`, Enter and `next`. Ctrl-A, Escape and `X`
  replace the first line and newline with `X`, leaving `Xnext`.
  Without clicking, press Ctrl-E, type ` p_q-zip!?` and press Ctrl-W.
  Reading `1/tag` gives the suffix `Xnext p_q-`. Press Down, Escape
  and `Y` to replace that entire suffix with `Y`.
- Ctrl-W by itself already matched on punctuation and underscores.
  The mismatch was in retaining the selection anchor through motion
  and multiline edits. Word classification is unchanged.

### Physical controls, Paste and autoindent

Using XTest on a private Xvfb display, open a temporary file with
`Paste` and `start` on separate lines. Type `xy` before `start`, press
Escape and then type Ctrl-C, Ctrl-X, Ctrl-V, Ctrl-Z, Ctrl-Y, Ctrl-S,
Ctrl-N, Ctrl-O, Ctrl-R, Ctrl-M and Ctrl-J. Both plan9port and the patched
port insert bytes `03 18 16 1a 19 13 0e 0f 12 0d 0a`. Executing Paste
inserts and selects `xy`. The clipboard already preserved that selection.
Ctrl-M previously disappeared in the body and inserted LF in the file
tag. It now inserts CR in both. The X11 driver ignores Ctrl-Space, so
typing `x`, Ctrl-Space, `y` and Escape selects `xy`.

Run Acme with `-a` on a file containing `Undo`, `Redo` and `  base` on
separate lines. Append `xy`, Enter and `z` to the third line. In both
editors a single Undo removes all of the insertion and Redo selects
`xy\n  z`. The same grouping holds on a nonempty line without indentation.
On an empty line, Enter commits the newline and Undo removes just `z`.
Without `-a`, Undo removes only `z` in both cases.

At the end of the named file tag, type Enter, three spaces, `one`,
Enter and `second`. With autoindent enabled the second line of new
text also starts with three spaces. With it disabled, `second` starts
in column one.

### Ctrl-F and Insert completion

In a private Xvfb session, open a temporary file with `Undo`, `Redo`
and several empty lines. Place `alpha βeta`, `café`, `cafè` and the
empty directory `empty` alongside it. Check `body`, `rdsel`, `tag` and
the new `+Errors` body through 9P. Both editors produced these results.

- Type `al` and Ctrl-F. Escape selects `alpha βeta `, including the
  trailing space. In a file tag, typing ` al`, Ctrl-F, Escape and `X`
  replaces the entire new suffix with `X`.
- On a fresh line, type `al`, Ctrl-F and immediately execute Undo.
  It removes the whole insertion. Redo selects just `pha βeta `.
  Typing `al`, Insert and `z` before Undo leaves `al`. Redo selects
  `pha βeta z`. In the reference, completion commits the prefix and
  caches the suffix under the same undo mark until another typing key.
- Insert after `c` advances to `caf`. Completing `caf` lists `cafè`
  and `café` in order. The port already matched those strings.
  After opening `+Errors`, move back to the body and press Escape.
  The selection is empty. Repeat with a fresh `caf` on another line.
  Appending to the existing error window keeps `caf` selectable.
- Completing `empty/` reports `error attempting completion: Undefined
  error: 0` on OpenBSD. The reference prints the system message for a
  successful directory read that returned no entries.

### Paging in file tags and short bodies

Use a single 800×600 column and append `A`, `B`, `C`, `D`, `E` and
`F` on separate lines at the end of the file tag. After each key
below, click near the right edge of the first visible tag line and
type `X`. Read `1/tag` through 9P to locate the insertion.

| Key | Line receiving the insertion |
| --- | --- |
| Page Down | E |
| Page Up | D |
| Page Down | F |
| Home | F |
| End | F |

The reference and patched port give this sequence. The tag shrinks to
two lines after the first Page Down, so Page Up moves back by one line.
After paging down from the original six lines, click at the start of
`E`. Backspace, Ctrl-W and Ctrl-U leave the hidden lines intact.
Starting over, press Up to collapse the tag and End to show the line
containing the last insertion. The first visible line is now `F`.
If the last insertion was on line `A`, Page Down followed by Home
restores `A`.

For a body containing `start`, a newline and 5000 copies of `W`,
Page Down in a 480×75 window with one body row leaves the origin at
zero. The old port advanced six runes. At 480×400 both editors
already advanced 496 runes.

Appending 350 copies of `W` through `1/tag` leaves the current tag
height unchanged. Move the pointer over it and press Down, then Page
Down. Clicking at (17, 40) and typing `X` now inserts inside the run
of `W` characters in both editors. The exact wrap depends on the
width of the temporary filename. Previously this changed the filename.

### Resizing and changing the body font

Use the private Xvfb display with one 800×600 column and a temporary
file containing `Undo`, `Redo`, `start` and a long wrapped line.

- Insert `xy` before `start`, resize to 520×320, type `z`, then
  middle-click Undo. Repeat when resizing back to 800×600. In each
  case the reference keeps `xy` and removes `z`. The old port removed
  all three letters. Use enough width to keep the tag and Undo on
  separate, predictable rows.
- Write `font fix` to `1/ctl` instead of resizing. Repeat with the
  same command and then `font var`. Each successful command starts a
  new Undo group even when the font name stays the same. Escape after
  `ij`, a font change and `k` selects `ijk`.
- Append ` first\nsecond\nthird` to the file tag through 9P, then
  write `font fix` to `1/ctl`. Click (430, 56) and type `X`. The
  tag now contains `secondX`. Previously the port edited the body.
- With 4000 copies of `W` followed by a newline, click at (80, 355),
  move the pointer to (30, 80), shrink to 400×170 and type `z`.
  The wrapped insertion point already agreed at offset 1204. Typing
  `ab`, expanding the window and typing `c` also kept `abc` selectable
  with Escape in both editors.

### 9P addresses, selection and typing

On a private 800×600 Xvfb display with one column, use a temporary
file beginning with lines `Undo`, `Redo`, `abcλ` and several `row` lines.
Compare the reference and port on a fresh line for each sequence.

- Type `xy`, write `#1` to `1/addr`, type `z` and middle-click Undo.
  The reference leaves `xy`. Writing `limit=addr` to `1/ctl` or reading
  `1/body` has the same effect. Writing `addr=dot` or reading `1/ctl`
  or `1/rdsel` leaves all three letters in one Undo group.
- Type `xy` at the end of `abcλ`, set `1/addr` to `#11`, write
  `dot=addr` to `1/ctl` and press Escape. Read `bcλ` from `1/rdsel`.
  On a `row` line, append `xy`, then insert `ξ` via `1/data` after
  the `r`. Escape selects `wxy`. Replacing `ow` with `ξ` instead
  selects `y`. Making `ro` the selection with `dot=addr` and pressing
  Escape cuts it and leaves `wxy` with an empty selection.
- Type `xy`, write `clean` to `1/ctl`, then type `z`. Escape selects
  only `z`. Repeating with Undo instead of Escape removes all three
  letters. Reading `1/body` immediately after `clean` keeps `xy` on Undo.

### Appending to the tag and body through 9P

Open one file at 800×600 with a single column on private Xvfb. Use
`start\n`, 150 copies of `row\n` and a final `abcλ` without a newline.

- Click (600, 40) at the tag end. Type `xy`, append `Ωtail` to `1/tag`,
  then type `z`, Escape and `q`. The reference tag ends in `qΩtail`.
  The previous port left `xyqΩtail`.
- Write `#606,#610` to `1/addr` and `dot=addr` to `1/ctl` without
  requesting `show`. Read `1/rdsel` before and after appending `tail`
  to `1/body`. Both reads return `abcλ` in the reference. The previous
  port extended the second selection to `abcλtail`.
