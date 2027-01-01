# Acme mouse comparisons

The reference was the local plan9port at `5eb5c9fa`. Each XTest run used a
private Xvfb display, home, namespace and temporary files. Use
`python3 tests/acme-mouse.py zig-out` for the port, or pass
`zig-out/windows --wine` for the Windows build. The script records frames
during the gesture and checks the effects after release.

* MOUSE-01 and MOUSE-02. Open a file ending in `word def`, select `wor`
  with button 1 held, tap 2 twice and 3 once, then release 1. Compare
  body, tag and rdsel over 9P. The reference retained the original body,
  offered Redo and selected `wor`. The old port left the file dirty.
  Holding button 1 at the start and tapping 3 twice inserted one copy in
  the reference and two in the old port. Cutting the first three characters
  of the file tag with 1-2 also worked only in the reference. The port now
  matches these three probes.
* MOUSE-06 and CMD-38. With an event reader open, click inside `word`
  at rune 17, hold 2 on Undo and tap 1. The reference sent `word`
  and a location ending in `:#16,#20`. The old port sent an empty
  argument and `:#17`. A selection in the file tag supplied the selected
  text and an empty location in the reference. Both cases now produce
  the corresponding argument and location records.
  For a second comparison, enter `Undo`, `./two`, `./two:10`,
  `missing/file`, `word`, `./two.txt` and `./thing.o` on separate lines
  in `one`, with `two` and `two.txt` present. Repeat the gesture with
  the insertion point at x=42 on each line. The reference returned
  the absolute names for both forms of `two` and for `two.txt`, where
  the port returned `two` each time. The new events match, including
  the source ranges `one:#5,#10`, `one:#11,#19` and `one:#38,#47`.
  Selecting the full `./two:10` first gave the same result. Both editors
  returned the individual words `missing`, `word` and `thing` for the
  other lines.
* MOUSE-07, MOUSE-10 and MOUSE-26. The desktop script sweeps an rc
  command and checks that the redirected file appears only after release.
  It also exercises Newcol, checks the divider while dragging and after
  release, and deletes the selected column. The scrollbar checks cover
  held buttons 1 and 3 and absolute dragging with button 2. Repeating a
  button 3 lookup tests pointer placement and wraparound.

The X11 and Wine checks do not establish native macOS touchpad behavior.

For MOUSE-17 and MOUSE-18, send two button 1 clicks 100 ms apart. Inside
`<a>hey <b>yo</b></a>`, immediately after the first opening tag, the
old port returned only `hey` in rdsel. Both editors now return
`hey <b>yo</b>`. Immediately after the opening guillemet in `«abc def»`
both return `abc def`. Double-clicking the rio segment of a file tag
and typing k replaces that word in both editors. The old port inserted
k into the middle of the word.

MOUSE-05. Compiled the installed devdraw/mouseswap.c with lib9 and
compared all eight combinations for 123, 321, 002 and 1a1. The old
Cocoa backend had no mapping. Compiled the four Objective-C touch
handlers from mac-screen.m with simulated counts, timestamps and a
recording sendmouse method. Three and four stationary fingers for 249 ms
gave 2,0 and 2,1,0 respectively. Motion or 250 ms gave no events.
The new view registers these handlers through the Objective-C runtime.
The Zig tests cover the mapping and timing logic. Real device delivery
and macOS gesture conflicts have not been verified.

For the drag in MOUSE-18, hold the second click in
`abc watermelon xyz` at (72,55). Moving one pixel left the word
selected. Moving through x=114 to x=145 selected `ermelon x` upstream.
Dragging through 42 to 18 selected `abc wat`. The port previously kept
the whole word on either drag. These selections now match. In a tag
named `abc-watermelon-xyz`, dragging from (72,40) through 114 to 145
and typing k resulted in `abc-wakxyz` in both editors.

### Sweep and chord checks

The pinned Acme text selection routines sample a secondary sweep when
the button combination first changes. A button 2 sweep followed by 1
and then 3 still executes with an argument. The highlight clears before
the last release. The short-click check requires both elapsed time below
2 ms and movement below four pixels on each axis. A short sweep can
cross a character boundary even with this small displacement.

For upward body drags, libframe keeps the pointer column within one row
above the frame. Regression tests also cover dragging back toward the end
of a file when the selection started there. The selection and chord tests
live in `src/acmefs.zig`.
