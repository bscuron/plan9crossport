# Acme layout comparisons

These measurements use the installed plan9port at `5eb5c9fa` and the Zig port
in separate private 24-bit Xvfb sessions. Both editors used temporary home
directories, private namespaces and `-f /lib/font/bit/lucsans/unicode.8.font`.
Positions are client pixels counted from zero. XTest supplied the clicks.
Run `python3 tests/acme-layout.py PREFIX` with either installation root
to repeat the pixel and layout tests on private Xvfb displays.

| Finding | Reproduction and observation |
| --- | --- |
| VIS-01, VIS-02, VIS-20 | Confirmed. At 800×600, the reference had two black rows at y=15–16 and 32–33. A single file had a 16-pixel square starting at y=34 and blue rule (8888cc) at y=49. Zig had single black rows, a 15-pixel square and black rule. Rechecked both column cases and one-file pixels after patching. |
| VIS-03 | Confirmed. Start with `-W 800x600 -c2`, then middle-click Newcol. The reference column squares began at 0 and 480, then 0, 480 and 672. Zig began at 0 and 400 and redistributed to 0, 266 and 533. |
| VIS-04 | Confirmed. At 800×600 with one file containing Zerox, another filename and 50 lines, execute Zerox twice from the original body. The reference file tags began at y=34, 322 and 460. Right-clicking the filename inserted a tag at y=172, leaving the others in place. Zig formerly rebalanced all panes. Rechecked all four positions on the updated Zig build. Two successive New commands instead leave an empty file as just a tag above its successor. |
| VIS-06 | Confirmed. Open a directory of 13 names including .hidden, a.o, a subdirectory and y z with `-W 420x500 -c1`. The reference 9P body had four columns on four rows at width 404 with 27-pixel tabs. After Newcol it had two columns on seven rows, and acme/index included an unnamed window. Zig previously used one name per line and omitted the unnamed file. The updated Zig 9P bodies match both reference byte strings. |
| VIS-08, VIS-09 | Confirmed. Start with one file at `800x600 -c1`. The reference showed initial carets at x=216 and x=284, after the row and column commands. Zig showed both at the left edge. Click after the row commands and type 140 letters. The reference column remained at y=17. Zig moved the column from y=16 to y=31. |
| VIS-10 | Confirmed. With no file arguments, pixel (315,210) in the empty first column was white in the reference and pale yellow in Zig. |
| VIS-24 | Confirmed. On a line starting with spaces the reference caret occupied x=15–17, with a stem at x=16. Zig placed that stem at x=17. |
| VIS-25 | Confirmed. Selecting x=40–70 with button 1 and sweeping x=100–140 with buttons 2 and 3 left the reference primary selection visible in the body and all three tag kinds. Zig hid it during sweeps and had no button 3 sweep in the row and column. The regression checks both highlights together, then cancels the temporary one by chording. |
| VIS-26 | Confirmed. Compare A followed by CRLF with A followed by LF. The reference drew a glyph for CR on the first line. Zig hid it. Only Acme rendering and hit testing changed, leaving keyboard handling of CRLF and file bytes intact. |
| VIS-23 | Confirmed with a 379-rune body containing mixed ASCII and Greek text, 199 runes in view and a 550-pixel scrollbar. The reference thumb occupied 289 pixels, Zig 356. The regression checks both ends, scrolling backward and a same-byte-length edit. |
| VIS-19 | Confirmed on X11. On a 1280×800 desktop the reference opened at 900×600 and Zig at 800×600. Both honored `-W 622x453`. Rechecked both sizes with both binaries. Win32 uses the same screen fraction and aspect cap, verified with GetClientRect under Wine. No native macOS display was available to verify the different AppKit calculation in mac-screen.m, so Cocoa remains unchanged. |
| VIS-17 | Confirmed. With `-W 390x300 -c3 one` the reference showed columns at 0, 234 and 327. Zig showed only one. The reference splits the last column if it is at least 100 pixels wide. The reported 160-pixel minimum did not reproduce. The Zig cutoff was 200. |
| VIS-16 | Confirmed crowded growth. Open four 50-line files with `-W 800x134 -c1`. Middle-click the first file square, then left-click the second twice. The reference showed one, two, then one body. The first window kept its tag after donating its last line. The Zig test exercises this sequence and a later 9P show on a collapsed pane. |

A second VIS-17 check opened 20 files at 800×600 in one column.
Both 9P indexes contained 20 files, but the reference showed 20 tags
while Zig stopped at 16. The layout workspace now grows with the window
list. A test checks every tag pixel, position and mouse target. Columns
have a ten-column limit and a short display still needs room
for the requested tags and one body line.

For VIS-21 and VIS-22 the reference split a 50-line file into three
panes with Zerox twice. Resizing 800×600 to 1024×712, then 700×360,
then 800×600 put the second column at x=613, 419 and 478. The previous
Zig layout put it at x=617, 418 and 480 and started the resized file
tags at y=34, 380 and 545 instead of 34, 367 and 520 on the first
resize. Both builds now pass the same three resize checks in
`acme-layout.py`. The test includes the final partial line of slack.

VIS-18 reproduced on private X11 displays using xrdb and Xft.dpi.
With a single file and no -W, the original Zig port always used
17-pixel headers, a 12-pixel layout button and a 16-pixel gutter.
The reference at 192 DPI gave 18, 17 and 23 respectively, with a
36-pixel tab. At 266 DPI it gave 34, 24 and 32, with a 72-pixel tab.
Both implementations now pass these checks in `acme-layout.py`,
including the reference's unscaled behavior with -W. The test requires
xrdb for this section. Native macOS Retina metrics remain unverified
because the reference runs on Linux here. The X11 parser handles the
Xft.dpi and Xft*dpi keys directly, without general Xrm pattern matching.

VIS-13 reproduced with a two-column Acme, one file and three writes
to acme/cons (8 bytes, 50 lines of 7 bytes each, then 5 bytes).
The reference's right-column +Errors thumb started at y=50, 503 and
496, the old Zig thumb at y=50, 62 and 592. The reference's index
showed a modified scratch window with "Del Snarf | Look" after the
name. A separate test writing acme/1/errors before and after inserting
"manual " into the resulting directory +Errors showed that subsequent
writes still used the same window. These checks now match. Warnings
select the newly inserted text, while console writes follow the end.

VIS-14 did not reproduce on the current branch. In a 201-line file
with "needle" every 100 lines, three successive right clicks on the
word put the pointer at (20,196), (20,196) and (20,61) and the thumb
at y=298, 571 and 50 on both builds. Added this regression check and
the VIS-13 console sequence to `acme-layout.py`.

VIS-05 and VIS-07 already matched for a two-column drag from (485,22)
to (577,22), followed by middle-clicking Del in the only file's body.
Both retained the old divider until release, then warped to (585,24).
Both showed white in the empty column and returned an empty 9P index.
A separate VIS-07 regression surfaced with ten columns from a dump.
Dragging the last square to (65,22) crashed Zig because its remapping
table had eight slots. The reference placed it in the second position
with the pointer at (71,24). Both builds now pass these checks.

VIS-15 reproduced with XFixes during that same column drag. The reference
had 220 visible pixels in a 16×16 box relative to a (7,7) hotspot. Zig
had 880 pixels and a (15,15) hotspot. The X11 test checks every visible
pixel during the drag. VIS-11 and VIS-12 are labeled ADDED and no
port-specific action or prompt was removed in these layout fixes.
