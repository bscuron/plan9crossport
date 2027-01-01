# Rio client comparisons

Run `python3 tests/rio-clients.py "$PLAN9/bin/rio"` and
`python3 tests/rio-clients.py zig-out/bin/rio` on X11. The harness compiles
throwaway Xlib clients and uses isolated Xvfb displays. The installed
reference was plan9port at `5eb5c9fa`.

* RIO-01, 05 and 18. The reference consumed the first button 1 or 2
  click on an inactive client. Button 3 opened the manager menu.
  The port used to pass clicks through. The focus probe checks the
  target and received input, including Alt-Tab and Shift-Alt-Tab.
* RIO-02 through 04. Hide requires a release on the chosen client.
  Delete asks a cooperating client to close. Shift-Delete and Delete
  on a client without WM_DELETE_WINDOW disconnect it. The previous
  DestroyWindow implementation left the X connection alive.
* RIO-01, 02 and 08 recheck with the `focus` and `clicks` probes on
  private Xvfb displays. Both managers already consumed the first
  inactive button 1–3 click, canceled Reshape, Delete and Hide on a
  release over another client, and left the geometry unchanged for
  stationary border clicks with buttons 1–5. We skipped changes to
  those paths. Only Zig delivered wheel ticks to an inactive client.
  Both managers now deliver them only to the active client.
* RIO-08. Press the left border at (98,280) and move to (98,282) or
  (99,280) before releasing. The reference retained width 300 while
  Zig shrank it to 298 or 297. Both now retain width 300 until the
  pointer leaves the strip. A pull to (150,280) and back to (98,280)
  ends at width 298 on both managers.
* RIO-09 and 16. Hide one of two clients and issue restart. It should
  remain hidden. Repeat with SIGTERM and SIGKILL. Both clients should
  be visible after the manager exits. Both managers passed after the
  port added shutdown handling and X save sets.
* RIO-03, 04 and 09 recheck at `47188aa4`. Both managers passed
  `tests/rio-clients.py` actions `delete term kill restart`. The reported
  DestroyWindow fallback, missing Shift handling and stranded hidden
  clients no longer reproduced, so those paths needed no replacement.
  Run `python3 tests/rio-lifecycle.py /path/to/rio` against each manager
  for additional private Xvfb checks. SIGINT and SIGHUP restored hidden
  windows. SIGKILL restored a remapped and hidden client and left a
  withdrawn client unmapped. These checks use visibility because the
  reference reassigns its WM_STATE atom to _NET_WM_STATE in main.c.
  The port keeps its existing WM_STATE and EWMH support.
  The `startup-iconic` case in `tests/rio-grab-focus.py` creates three
  windows with IconicState before startup. Only B is mapped. C rio managed B on
  startup and waited for A's first map request to hide it. Zig showed
  A one request too soon and exposed never-mapped C on exit. Both now
  restore A on its second request, restore B on its first request after
  restart, and leave C unmapped. X remaps hidden save-set clients when
  the old manager disconnects so the replacement can adopt them.
* The additional Delete probes found two differences. In the reference,
  Delete sent the release timestamp and used the first 20 WM_PROTOCOLS
  atoms read when managing a window. Zig sent CurrentTime and reread
  the property on release. Both now honor a previously advertised
  WM_DELETE_WINDOW after property removal. Advertising it only later,
  placing it in slot 21 or using the wrong property type leads to
  XKillClient. The Shift probes change modifiers while button 3 is
  down and verify that release determines whether to force a close.
* RIO-17. The original probe selected neither key presses nor exposures.
  With either event mask, `rio-focus-protocol.py` observes WM_TAKE_FOCUS
  and _9WM_LOSE_FOCUS through WM_PROTOCOLS. The reference sends two
  loss messages when reverting to a previous client. The probe checks
  their shared server timestamp and the absence of messages on a
  button-only client. Remapping an iconified client restores focus.
  Remapping a withdrawn client leaves focus with the previous client
  and uses the reference's one-pixel inset adjustment. The probe also
  checks invalid WM_CHANGE_STATE requests and numeric _NET_WM_STATE
  values. Zig retains WM_STATE and preserves existing EWMH atom lists.
* RIO-17, 22 and 28. Run `python3 tests/rio-focus-protocol.py /path/to/rio`
  on both managers. The reference refuses an XMapWindow request from
  an iconic client on another desktop unless the user explicitly hid
  the client. Zig used to move it to the current desktop and focus it.
  The probe checks the diagnostic after a label change, a withdrawn
  client's desktop on remap, and focus messages when switching between
  desktops. Add `--ewmh` after the port's path to verify that winwatch
  can still bring a client to the current desktop with _NET_ACTIVE_WINDOW.
* RIO-17. The same probe withdraws desktop two's saved client B
  while desktop one is visible. Returning before B remaps restores
  the logical current without sending WM_TAKE_FOCUS. When B remaps
  first, A receives two loss messages during the switch. Zig lost
  B from the revert chain in this order. Both managers now send B
  exactly one WM_TAKE_FOCUS when a new current client D is destroyed.
* RIO-17. The focus probe changes WM_HINTS input to false and
  replaces WM_PROTOCOLS on an existing client and on a terminal
  waiting for the New sweep. C rio keeps the original protocols
  in both cases. Zig reread them when the sweep ended and skipped
  WM_TAKE_FOCUS. Both managers now deliver the original message
  and set X input focus despite the changed input flag.
* Windows desktop ownership. Wine initially let an off-desktop client
  show itself on the current desktop. The controller now checks that
  rio hides it again, while a client explicitly hidden through Hide
  can reopen on the current desktop and regain focus. A native hide
  followed immediately by a wheel switch also used to reveal the
  client on return. It now stays withdrawn until it shows itself and
  retains its original desktop across remaps. Windows reports native
  visibility on refresh, so a show may be briefly visible and changes
  that cancel each other between refreshes can go undetected.
* RIO-W1. The Windows controller moves a client and restarts the manager.
  Wine originally reported a 630×790 tiled client in place of the
  202×132 moved rectangle. The controller now checks the entire moved
  rectangle before requesting Tile. It also moves a client to desktop 2,
  runs `rio restart`, checks both rectangles, and restarts again while
  that client is hidden. Returning to desktop 1 must reveal only the
  independent client until Restore. This passed under Wine on a private
  1280×800 Xvfb display. The test restricts adoption of independent
  clients to its own helper process. X11 rio re-executes after returning
  clients to their root coordinates. Windows rio keeps the process
  alive so its job and virtual desktop assignments survive.
* RIO-W2. A border drag from (330,92) to (230,112) on the private
  X11 display moved the left edge of the 9term client from 44 to -56
  in both implementations. The equivalent Windows Move test expected
  -36 and measured 4 under Wine. The adjusted Windows test now passes
  with the left edge at -36, including after restart. Fully invisible
  frames still fall back to the nearest work area.
  Pulling the left frame 154 pixels past the right outer edge left a
  56-pixel client on the original side under Wine. As in the X11 pull
  test, the controller now expects a 146-pixel client on the far side.
  It crosses back with the other edge to recover the original rectangle.

* RIO-06, 14 and 15. Run `python3 tests/rio-hints.py /path/to/rio`.
  Two new Xlib clients at (0,0) had content origins (4,4) and (24,24)
  in the reference. Both appeared at (1,1) in Zig. An explicitly
  positioned client left focus on the second window and an iconic
  client stayed hidden only in the reference. A transient of the
  active window took focus and a transient of the other window did
  not. Both managers now pass this six-client sequence.
* RIO-14 and 15. Run `python3 tests/rio-transients.py /path/to/rio`
  against each manager. On two X screens, the reference focused a
  fixed-size dialog whose owner was current on the other screen. Zig
  checked only the local screen. Zig also accepted invalid property
  types for WM_TRANSIENT_FOR, WM_NORMAL_HINTS and WM_HINTS, and a
  three-word WM_HINTS could hide a dialog. Both managers now accept
  the eight- and nine-word layouts. Both already let a dialog change
  owners while withdrawn, and let owners, dialogs and window group
  members hide independently. Those paths needed no change.
  When hiding D returned focus to A, the reference skipped D's hidden
  owner B. Withdrawing B and remapping it as an inactive dialog left
  no client focused after A was hidden. Zig incorrectly returned focus
  to B. The probe repeats the sequence with A and B exchanging roles.
  In the `hidden-owner` case in `tests/rio-grab-focus.py`, owner A
  and dialog B share an unmapped group leader. After A is hidden,
  withdrawn and remapped, hiding B returns focus to A. Repeating
  the sequence with a desktop round trip while A was hidden or
  withdrawn still focused A in Zig. The reference retained only B.
  The `hidden-owner-switch` and `withdrawn-owner-switch` probes now
  leave neither client focused after hiding B in both managers.
  In `change-hidden` and `change-withdrawn`, dialog D switches its
  owner from B to A and its group leader from A to B while mapped.
  Raising A while it is unmapped makes it current in C rio but X
  rejects the focus request with BadMatch. Zig previously took focus
  from D on unhide or ignored the withdrawn owner's raise. Both now
  leave X focus on D when A returns and restore focus to A after
  withdrawing, remapping and hiding D.
  When the probe queued two XMapWindow requests for a dialog of an
  inactive owner, Zig gave the dialog focus on the second request.
  The reference raised the dialog and kept the current client focused.
  Both managers now do this even after the owner disappears and the
  client withdraws and remaps the dialog.
  When the client changed WM_TRANSIENT_FOR just after a remap request,
  Zig read the new owner too soon and focused the wrong window. Both
  managers now use the last processed owner for the remap, including
  when a menu defers both events. The probe sends a title change before
  the owner change because C's timestamp() can consume the first queued
  PropertyNotify during activation. Without that extra event C missed
  an owner deletion in this sequence. Zig uses a separate connection
  for timestamps and still receives the deletion.
* RIO-14, 15 and 17. Run `python3 tests/rio-registration.py /path/to/rio`
  on both managers. The reference registered clients on their creation
  desktop and deferred initial hints on unmapped windows until their
  first map. Zig originally placed them on the desktop where they
  mapped, applied iconic hints too soon and diagnosed a valid iconify
  request on a newly created client. When E was created on desktop 1
  and first mapped on desktop 2, switching back with C active left E
  visible. The reference reverted to E as C went iconic. Zig discarded
  E's focus history too early. Both now focus E, then C, then neither
  client over three switches. The probe also changes hold mode
  during withdrawal and reparents a withdrawn client into a container
  and back to the root. Both managers now read the hold change and
  register the returning client at its new coordinates.
* RIO-09 and 16. Run `python3 tests/rio-ownership.py /path/to/rio` on
  both managers. Reparenting a live client to another window caused
  the reference to withdraw it at its old root position. Zig left it
  embedded. Transferring an iconic client kept it inside the new
  parent until shutdown, when the reference returned it to the root.
  The probe also checks direct transfers to the root, selection event
  diagnostics and a CirculateRequest. Both managers already left a
  replacement _9WM_RUNNING selection owner intact on exit.
* RIO-07 and 13. The hints test also pulls the bottom right corner of
  a 240×150 client with minimum size 100×60, increments 20×15 and
  maximum size 330×240. The reference produced 280×195, 330×240 and
  100×60. The previous port gave 288×203, 418×271 and 106×64. The
  updated port follows the reference for all three gestures.
* The `LineTerm` case sweeps across both axes during New. C hid the
  outline until both dimensions exceeded two pixels. Zig drew even
  one-pixel strips. At three pixels both now draw overlapping four-pixel
  borders covering five pixels. The probe also checks all four edges
  of a reversed 310×190 sweep and its 302×182 client at (244,214).
* The `aspect`, `ChordTerm` and `AbortTerm` cases in `tests/rio-hints.py`
  exercise sweep cancellation. Both managers already ignored a fixed
  4:3 aspect hint and applied the resize grid and limits, producing
  300×105 and 100×240. A second button cancels Reshape. Zig previously
  let a wheel tick change desktops before the remaining button came up.
  Both now consume input until the last release. For New, button 1
  before a sweep discards the terminal, but pressing it during a valid
  sweep keeps the rectangle reached at that press. C placed the
  terminal at (254,154) with a 300×105 body. Zig previously discarded it.
* The `fullscreen` case alternates a borderless client between
  1280×800 and 1320×825 before sweeping it to its 1280×800 minimum.
  Zig previously restored the frame on every sweep. Both managers
  now keep the same-size client at (310,190) and send (314,194) in
  ConfigureNotify. A size change restores the four-pixel frame, and
  pulling its northwest corner gives 1358×863 at (236,131).
* The `corner-cursor` case compares the cursor before and after a
  northwest pull, remap and menu cancellation. An active frame now
  returns to the arrow on release, while an inactive frame retains
  the resize cursor when pulled under the pointer. Remapping moves
  the child one pixel but leaves the frame's corner at pixel 25.
  Zig previously pulled only the top edge at that pixel. Both now
  resize to 351×241 at (109,79).
* The `menu-wheel` case cancels a menu opened on an inactive,
  borderless client while crossing another client's border. Both
  managers already ignored the wheel during the grab in either
  release order. Zig opened the menu four pixels down and right and
  showed a resize cursor on release. Both now open at (213,228) and
  keep the arrow until motion. A later wheel tick switches desktops.
* The `border-menu` and `blit-border-menu` cases request zero- and
  seven-pixel borders. C adds a one-pixel parent border in both cases.
  Zig placed the inactive client's menu one pixel down and right,
  so the first pixel of Move selected Reshape. Both now pick Move,
  report the logical origin in ConfigureNotify and use the correct
  frame thickness for the next Reshape, including under `-nostalgia`.
* The `multiclip` case moves a borderless 800×600 client past each
  edge of screen 1. C drew the outline four pixels outside the client
  and Zig drew one pixel inside. Both now clip the four-pixel strips
  to that screen and restore its background. After the first Move the
  visible client starts at (-44,-54), while ConfigureNotify reports
  (-40,-50). A second Move keeps the same four-pixel offset.
* The `multipull` case cancels a border pull on screen 1 with a second
  button and tests both release orders. Both managers already kept
  focus on screen 0 and discarded the resize. Zig changed the active
  border color too soon. Both now process hold changes after the last
  release. The probe also checks that removing the red outline reveals
  screen 1's custom root color. C runs xsetroot on the default screen,
  while Zig had replaced the background on every screen.
* The `menu-unmap` and `menu-destroy` cases in `tests/rio-hints.py`
  open the button 3 menu on an inactive client that disappears before
  release. When another client selected ButtonRelease, Zig lost the
  grab and left the menu stuck. Both managers now keep the menu open
  until the outside release, then dismiss it and accept a new client.
* The `multihover` case opens the menu at the bottom right, then
  moves across clients and both screens. The highlighted row already
  matched C, including the partially visible last row. Zig inherited
  an application's crosshair when moving off the menu or opening it
  over an inactive client. Both managers now use the desktop arrow
  throughout the gesture and restore the crosshair on release.
* The `multigrab` case in `tests/rio-hints.py` selects Reshape on
  screen 1. Both managers already canceled a press and release on
  different clients and kept a valid pick on that screen through
  the sweep. Zig allowed warps to screen 0 during New and border
  pulls. Both now keep those gestures on screen 1, allow the warp
  after release and agree on the final client rectangles.
* The `hide-chord` and `delete-chord` cases in `tests/rio-lifecycle.py`
  cancel a target pick with button 1 on a two-screen Xvfb display.
  Both managers already left the client visible without sending
  WM_DELETE_WINDOW. Zig allowed a pointer warp to screen 1 with a
  button still held. Both now confine the pick to screen 0 until the
  final release and allow the warp afterward.
* The `reshape-cancel` case in `tests/rio-hints.py` cancels Reshape
  with button 1 after picking a client. C clears the logical size at
  the start of the sweep, so a subsequent Move leaves the window and
  focus unchanged. Zig previously moved and raised the client. Both
  managers accept the move after the client requests a resize.
* The `move-chord` probe presses button 1 during Move, releases button
  3 first and scrolls before releasing button 1. A menu or border drag
  already canceled without moving the client or changing focus. When
  Move targeted empty desktop space, Zig processed another client's
  resize request early. Both managers now defer it until the last
  button comes up.
* The `move` and `Term` cases in `tests/rio-hints.py` record synthetic
  ConfigureNotify events. C sends one after Move, a same-size Reshape
  or a New sweep, including a stationary Move and a drag to (-80,292).
  Zig previously sent none. Both leave focus unchanged on cancellation
  and skip synthetic events for canceled drags and actual resizes.
  After a border request, a pull to x=642 produced width 258 in C and
  257 in Zig. Both now use the logical client origin at x=380 even
  though xwininfo reports 381. Native window moves in Zig can still
  produce a separate server ConfigureNotify.
* The `grid-preview` case measures the live Reshape outline. C shows
  size through the red rectangle and draws no numeric label. Zig
  waited for motion before drawing. Both now show a 108×68 outline
  on press, replace it with 288×188 after movement using the updated
  30×20 increments and leave a 280×180 client on release.
* The `dynamic-grid` case updates the maximum and increments on a
  mapped client. A horizontal pull initially clips the height to
  136 pixels. C rounds it to 120 on motion, while Zig kept 136.
  Both now carry the previous outline size into the next calculation,
  round the width on vertical pulls and drop the limits and increments
  when the application deletes WM_NORMAL_HINTS.
* The `remap-hints` case changes WM_NORMAL_HINTS while a window is
  withdrawn. On remap, C retained the original minimum and used the
  new increments and maximum. Corner pulls produced 100×60, 220×132
  and 315×198 at (220,170). Zig had used the new minimum of 150×90
  and kept the remap offset of one pixel after resizing. Both managers
  now agree. The `PlacedTerm` case also checks that remapping keeps
  the terminal minimum and does not repeat the initial notification.
* The `reshape` probe in `tests/rio-hints.py` picks a client by
  pressing on one child control, crossing another window and releasing
  on a second control of the original client. Both managers already
  waited for a separate sweep before changing focus or geometry.
  Changing WM_NORMAL_HINTS after the pick gave a 330×240 reverse
  sweep in C and 260×160 in Zig. Both now apply the updated limits
  on the next gesture. Canceling a pick also releases the queued
  updates. A three-by-five reverse sweep snaps to the minimum 100×60.
* The `corners` case in `tests/rio-hints.py` checks overlapping corner
  regions. Pulling the bottom of a 240×16 client gave a height of 74
  in C and 50 in Zig because Zig had selected the top edge. Both now
  keep the top fixed. On a 16×150 client, C gives the left corners
  priority even on the right edge and ignores a pull in the middle
  of that edge. Zig had resized the width to 45. Both now leave it at 16.
* The `edges` probe in `tests/rio-hints.py` sweeps backward from
  (1279,799) to (929,558) after a client requests a screen-sized
  rectangle. Zig kept the client borderless at 350×241. Both managers
  now restore the frame, place 342×233 of client content at (933,562)
  and allow the next corner pull to resize it to 490×306. A pull to
  the last pixel from a window starting at (-60,-35) already produced
  1335×830 on both managers and needed no changes.
* Windows screen-sized clients. For a client at (200,0), C rio made
  the parent 1280×800 at full screen size and 1288×807 when the
  client requested one pixel less height. Wine originally kept four
  visible strips at both sizes. The controller now checks for zero,
  four and zero strips as the height changes from 800 to 799 and back.
  It repeats the X11 reverse sweep and corner pull above. Screen size
  uses the monitor rectangle. Native maximization keeps the existing
  work-area layout with all four handles available.
* The `legacy-grid` case in `tests/rio-hints.py` checks Reshape with
  15, 17 and 18 words of WM_NORMAL_HINTS. Xlib requires the full
  18 words to expose PBaseSize. Zig used it at 17 words. Both now
  apply the 100×60 minimum and round the larger sweep to 240×180
  for short properties. The full property gives 75×47 and 255×182.
* RIO-07 and 08. The `offgrid` probe checks an exception to the
  stationary border click rule. The C manager applies size hints even
  when the pointer has stayed put. A left-edge click on a 240×150
  client with a 74×45 base and 12×8 increments produced 230×149
  and held the right edge fixed. Zig previously retained 240×150.
  Both managers now also refuse to move a 240×150 client with a
  260×170 minimum until a corner click expands it to that size.
* RIO-07. Run `tests/rio-hints.py` with the manager path followed by
  `gravity GridTerm` for two more comparisons. With SouthEastGravity
  the northwest pull and button 3 move already agreed, so we skipped
  gravity changes. A new WM_NORMAL_HINTS property changed increments
  and limits in C but retained the original grid origin. The same
  southeast pull gave 274×188 in C and 281×189 in Zig before the fix.
  A terminal with a 74×45 base, 12×8 increments and 399×251 maximum
  now sweeps to 398×251 on both managers and stays there after a
  below-base pull. Zig previously swept to 407×267 and shrank to 74×45.
* RIO-19. Focusing a child of an inactive top-level client produced a
  NotifyNonlinearVirtual FocusIn. The reference promoted its owner
  and repainted the frame from 9eeeee to 55aaaa. The old port left
  the child focused and its owner inactive.
* The `grabs` action in `tests/rio-clients.py` also checks RIO-19.
  The reference promoted the owner when its child grabbed the pointer
  or keyboard. Zig missed the pointer case. Direct grabs on the
  top-level window and ordinary pointer entry already left the previous
  client focused on both managers.
* The `revert` action in `tests/rio-clients.py` covers withdrawal and
  remapping. C retained a remapped client's position in the focus
  history. After Delete on a third client, C returned to the second
  client and Zig selected the first. Both now restore the second
  client. Hiding the current client before withdrawal removes it from
  the history. Withdrawing the only focused client clears the history.
* RIO-20. XFixes reported an arrow of 201 visible pixels with hotspot
  (0,0) over the reference desktop and the default X cursor with 176
  visible pixels and hotspot (7,7) in the old port.
* RIO-21. Moving a client to (0,0) and resizing it to 1280×800 on the
  1280×800 display left a four-pixel native border in the port. The
  reference had no border and restored its frame when the client
  returned to 360×230 at (159,233). The hints test covers these three
  findings on both managers.
* The `large` case in `tests/rio-hints.py` compares first map with a
  later ConfigureRequest. C initially framed both 1280×800 and 1340×840
  clients on a 1280×800 screen. Zig previously omitted the frame and
  skipped cascade placement. Both now position successive origin
  windows at (4,4) and (24,24), preserve an explicit (210,110) and
  remove the frame after a client requests the same size while mapped.

Running `tests/rio-reference.py` with original 9term clients found
that a right click in the active terminal opened the Zig manager's
desktop menu. The trace showed an actual button 3 followed by a
synthetic root button 3 from devdraw with CurrentTime. The reference
kept the text visible. The manager now ignores the bounced press over
the active client. The full comparison including nested creation and
hidden-window restoration passed on both managers.
* The `blit-focus` and `frame-focus` probes in `tests/rio-hints.py`
  overlap two clients and check focus and border pixels in nostalgia
  and ordinary mode. Both managers already drew three- and four-pixel
  frames respectively. Shift-Alt-Tab in C rotated the client list
  without lowering the frame. Zig used to expose the window behind it.
  Both now keep the top frame visible and raise the next client on
  Alt-Tab. Only an inactive client allows a border pull to begin on
  its first interior row or column. At x=200, a 50-pixel pull left
  places the content at x=153 in nostalgia mode and x=154 otherwise.
  Zig previously left both at x=200.
* The `grey` case in `tests/rio-hints.py` checks the 4×2 desktop tile,
  menu colors, red resize outline and focus borders under `-grey`.
  The tile and menu colors already matched. Only terminals launched
  with New inherited a preexisting _9WM_HOLD_MODE in C. Zig also
  honored it on ordinary clients and immediately repainted inactive
  borders on changes. Both managers now wait for focus on inactive
  windows, ignore CARDINAL properties and use the first INTEGER.
  The active hold border is 000099 and the inactive one is 005dbb.
* X11 small-screen menus. On a 160×96 private display, the `small`
  probe in `tests/rio-hints.py` opens a menu at each opposite corner.
  Both managers already placed the top-left menu at (0,0). The bottom
  right menu appeared at (89,12) in Zig and (93,16) in C. C fits only
  the contents inside the screen and moves the pointer to (126,24).
  Both now keep all eight desktop rows starting at y=-32 and position
  the 643-pixel version string at x=-483, with the pointer on screen.
  The desktop menu's initial warp to y=0 selected two visible pixels
  of the second row in Zig. Both managers now ignore the warp until
  Expose and highlight the third row at y=2 through 17 when the
  pointer moves to y=3.
* RIO-10, 26 and 27. With the right menu opened at (850,300), the
  reference kept the first row selected at y=311 on the way down and
  the second at y=308 on the way back. One pixel beyond the rightmost
  painted column stayed active. Pressing and releasing button 1 while
  holding 3 left the menu visible. After switching to desktop two
  with the wheel, button 2 preselected the current desktop. The old
  port missed all four checks. Both managers pass the new hints probe.
* The `chord` probe in `tests/rio-clients.py` releases button 2 on the
  second desktop row while holding button 1. C waited for the remaining
  buttons and remembered that row without switching desktops. Zig hid
  the menu immediately and reopened it at y=292 instead of y=276 for
  a press at y=300. Both now keep the same menu visible through the
  chord and remember the row. Both also process Alt-Tab after the menu
  closes or a Hide target selection ends. Zig previously moved focus
  with the desktop menu still open. The Windows controller reproduced
  that early activation under Wine. It now checks that the switch waits
  for the desktop menu to close. It also queues Alt-Tab in the actions
  menu and Shift-Alt-Tab while Hide is awaiting a target. After cancellation
  the next Alt-Tab raises the newly lowered client, confirming key order.
* RIO-05, 12 and 14. Run `python3 tests/rio-grab-focus.py /path/to/rio`
  on each manager. While a menu or sweep held the pointer, the
  reference left focus on the previous client and deferred new maps
  on both X screens. Zig mapped clients immediately. Alt-Tab followed
  by a new map activated the new window in C and the oldest window
  in Zig. Both now process maps and key presses in order on release.
  The probe also checks iconification and desktop switching during
  menus. A terminal waiting for New can start a sweep while events
  are queued. A later application then waits for the sweep to finish.
* The `menu-unmap`, `menu-withdraw`, `sweep-unmap` and `sweep-withdraw`
  cases in `tests/rio-grab-focus.py` unmap the active client while rio
  holds the pointer. Both managers already reverted focus on release
  and kept the old position after canceling a menu. After a completed
  Reshape, C withdrew the client at (114,379) and remapped it at
  (113,378). Zig used the old origin (390,100) until it began saving
  the new position before processing the queued UnmapNotify.
* RIO-11 did not reproduce. Pressing button 2 during a button 1
  right-edge pull and releasing it first canceled the resize in both
  builds, leaving the original 360×230 client unchanged.

* RIO-12 and 13. The hints probe launches disposable clients with
  `-term`. In the reference, New started each command before a sweep.
  The App client mapped at its requested position without a sweep.
  The Term client stayed unmapped until a 415×275 sweep gave it a
  407×267 body. A terminal sweep only 70 pixels wide was canceled.
  Previously Zig launched no program before the gesture and accepted
  the undersized rectangle. Both managers now pass these cases.
  Adding an iconic WM_HINTS while New waited for the sweep hid
  `Term` in Zig. Removing the hint made `HiddenTerm` visible. C read
  initial_state before waiting. Both managers now keep the initial
  visibility and give each client the same 407×267 body. Both already
  ignored iconic hints set after mapping or during withdrawal.
  The `HiddenTerm` case also changes WM_CLASS during placement and
  again while hidden. Deleting WM_NAME produced a 220-pixel menu
  in Zig. Both managers now retain the original instance, show the
  67-pixel menu and restore focus when the hidden row is selected.
  The `DialogTerm` probe adds PSize and changes WM_NORMAL_HINTS on a
  transient while New waits for placement. Zig left the dialog inactive
  and a corner pull produced 217×125. Both managers now focus the
  407×267 dialog, snap the next pull to 200×120 using the original
  minimum and new increments, and cap a larger pull at 350×190.
  The `PlacedTerm` and `IconTerm` cases skip the sweep with USPosition
  and an iconic PPosition respectively. Both managers now report the
  initial 240×150 geometry at (245,150) with a synthetic ConfigureNotify
  even for the hidden terminal. Zig previously accepted a 59×25 pull
  on the positioned terminal. Both now reject it and accept 100×50.
  Like upstream, rio associates New with the next window carrying
  WM_CLASS. An unrelated mapping can race a slow launch.
  The `two-terminals` case in `rio-grab-focus.py` puts a 401-byte
  instance before the terminal class. Zig read only 400 bytes and
  activated the first terminal immediately. XGetClassHint on the
  reference system read through byte 4096. Both managers now keep
  the previous client focused until placement, activate the queued
  transient terminal and revert to its owner on withdrawal. The
  `instance-only` and `empty-class` cases check that a present
  XA_STRING consumes New even when there is no class name.
* RIO-23 to 25 and 29. Click the inactive left border of overlapping
  Xlib clients. The reference raised it, drew the red outline while
  held still and left the size unchanged. Pulling it from x=298 to
  698 crossed its opposite edge and yielded a 146×150 client at
  (548,100). Zig had returned early on clicks, omitted the outline
  until motion and canceled pulls across the far edge. A separate
  XLowerWindow request lowered the client in Zig while the reference
  ignored it. Both builds passed after the gesture and stacking fixes.
* RIO-21 and 29. Run `python3 tests/rio-configure.py /path/to/rio` on
  each manager. Both accepted Above without honoring the sibling and
  already ignored the other four stack modes. Partial moves preserved
  the unspecified axis. The reference gave a frame a one-pixel border
  on CWBorderWidth, including a request of zero. It also raised a
  remapped client without taking focus and reset its inset on the next
  configure request. The port now tracks these offsets through
  withdrawal, fullscreen changes and shutdown. The probe checks client
  origins and the restored border even after a move before first map.
* RIO-28 and 32. A 50-character hidden client name made the reference
  menu 458 pixels wide. Zig truncated at 30 bytes and 278 pixels.
  Shift-Control and button 2 displayed a 647×20 version popup in the
  reference and a 35×36 desktop menu in the port. The probes now agree.
  The `multirestore` case restores the middle of three hidden clients,
  hides it again and renames the client that took its place. Reopening
  the menu on the other X screen started on New in Zig. Both managers
  now remember the same row across screens and restore the renamed
  client, then the oldest one as the list shrinks.
  On a 320×160 display, the `scroll` probe shows that wheel clicks
  with button 3 held leave the 128-entry hidden list fixed. After a
  wheel chord on the other screen, Zig reopened the menu at pointer
  y=120. Both managers now use the menu-relative origin reported by
  X11 and reopen with the pointer at y=0.
  A separate overflow experiment with 129 initially iconic clients
  found that C destroyed the extra window when removing its withdrawn
  frame. Zig still maps the extra window. The probe stops at 128.
  The `duplicates` case fills the hidden list with 128 titles whose
  suffixes differ after the first colon. C showed all 133 rows including
  the five commands. Zig previously omitted the five oldest clients.
  Both now restore the oldest window on the last row and the next
  oldest when the same row is selected after the menu shrinks.
  The `renames` probe changes WM_NAME and WM_ICON_NAME while the
  client is hidden. Both managers already followed icon precedence
  and title updates. C chose the fallback before splitting at a colon,
  ignored a UTF8_STRING icon and kept the original WM_CLASS instance.
  Zig now matches all three. A 450-byte title produced a menu body
  3604 pixels wide in C and 2299 in Zig. Both now read 400 bytes,
  and the probe checks visible glyphs after 255 leading spaces.
  The Zig renderer uses PolyText8 runs like XDrawString.
  Removing the title exposes a 450-byte WM_CLASS instance. C displayed
  a 4054-pixel menu and Zig clipped the instance to the 400-byte title
  limit. Both now show the full instance and retain its visible tail
  after 430 leading spaces, even after WM_CLASS changes while hidden.
  The `menu-rename` case renames a hidden client while its row is
  highlighted and forces an Expose. Zig left the cleared menu blank.
  Both managers now repaint the original label and highlight, show
  the new 184-pixel menu on reopening and restore the correct client.

* Run `python3 tests/rio-fonts.py /path/to/rio` to compare menu bounds
  and pixels with `$PLAN9/bin/rio` before and after highlighting an icon
  label. Four missing glyphs left the Zig menu 24 pixels narrower with
  fixed and 48 pixels narrower with variable. The C manager measured the
  default glyph in both cases. Both now agree for fixed, variable,
  9x15bold and lucidasans-14. The cursor font already matched. Separate
  runs with olcursor, 5x7, 12x24 and nil2 also matched.

* RIO-30 and 33. `tests/rio.sh` checks separate New commands on both
  Xvfb screens, shared desktop changes, and restart requested through
  the second screen. New no longer needs an artificial sweep for
  xmessage. The reference exposed a one-pixel shift on restart in the
  port. A client with a one-pixel native border at (100,60) had content
  at (101,61) before management, (100,60) while managed, (100,60)
  after restart and (101,61) after exit. Both now match these positions.
  Replacing the private test launcher while the manager runs confirms
  that both execute the replacement on restart. The old Zig event loop
  continued running the old binary and never created the marker file.
* RIO-34 to 37. Run `python3 tests/rio-tools.py PREFIX` to repeat the
  restart, xshove and winwatch checks. The reference on a 1280×800
  display opened winwatch at 900×600 in eaffff. It added a newly
  launched xmessage during continuous motion, while Zig had waited
  for a full second of inactivity and opened at 240×320 in dfffff.
  xshove geometry used base-zero conversion in the reference, including
  octal 0200 and hexadecimal 0x80 for width 128. Zig had parsed 0200
  as decimal and rejected 0x80. Both pass the updated checks.
* RIO-W3 and RIO-W4. On a private Wine desktop, post Delete and a
  button 3 selection over a disposable child, holding Shift at release.
  The old manager sent a normal close (exit 0) and plain Q then exited
  rio. The updated controller checks exit 1, a surviving independent
  client and a surviving manager. The forced path verifies membership
  in rio's Windows job. Adopted applications still get WM_CLOSE.
  Plain H, Q and F2 on the Windows desktop now leave rio and the
  surviving client visible. Use `rio exit` to quit.
* RIO-W5. Drag the right edge from (608,300) to (700,300), press
  Escape, then release button 1. Original xshove reported the right
  edge at 696, up from 606. Windows now keeps tracking through Escape.
  Another mouse button cancels the drag, including with `-live`.
  Default behavior uses a red outline and commits on release.
* RIO-W6. Windows now follows the X11 row threshold and button chord
  rules described under RIO-10, 26 and 27. The Windows controller
  reproduced premature dismissal under Wine when releasing button
  3 before button 1. It now checks both action and desktop menus
  stay mapped through the last release, remember the cancelled row,
  ignore the wheel while grabbed and dismiss on an outside release.
  Hidden entries now hold 400 Unicode code points. The controller
  checks fallback to the window class for an empty title, a blank
  label for a leading colon and a surrogate pair at character 400.
  On a 4096-pixel Wine desktop the 450-character probe measures
  3608 pixels including the border. On a 1280-pixel desktop Wine
  painted only part of the oversized popup at a negative origin.
  The popup now fits the monitor and clips long titles on the left.
  The controller checks for ink after 255 leading spaces on both
  display sizes. Native icon labels and X11 WM_ICON_NAME differ.
* RIO-W7. Like the App fixture on X11, a nonterminal Windows test
  client launched with a shell redirection should appear immediately
  after choosing New. The old controller timed out waiting for it.
  Windows now runs commands with shell operators through COMSPEC and
  checks child membership in rio's job before attaching their windows.
  The Windows controller exercises tiling, movement and Shift-Delete
  on that child. Windows uses the command name to identify terminal
  programs because its shared window class does not expose WM_CLASS.
  Wrappers with arbitrary names may not trigger the terminal sweep.
* RIO-31. A reference launch with -nostalgia -debug -virtuals -1
  logged events and defaulted to four desktops. Its arrow had a
  (1,1) hotspot and 149 visible pixels and its first window's origin
  was (3,3). Zig rejected the flags. The hints test now checks both
  managers. Debug traces use Zig's own X11 event diagnostics.
* Windows RIO-31 and 32. Wine reproduced the rejected flags in the
  old Windows build. The Windows manager now uses the X11 cursor
  masks and hotspots, including the Blit set in -nostalgia mode.
  The isolated Wine run of rio-test.exe confirmed three-pixel frames
  and a single wide Shift-Control button 2 popup even with one desktop.
  Releasing button 2 closed the popup. The -debug output identified
  the Win32 press, release and exit messages. Cursor image comparisons
  were made on X11 only.

### Additional comparisons

* Diagnostics. In the installed reference, missing arguments and
  conflicting actions printed one rio usage line. Zig had printed
  every command name. The reference accepted repeated exit requests,
  warned on a missing font and kept running, reported a second
  manager, and exited with status 1 after SIGTERM. The port now
  matches those messages and statuses in tests/rio-tools.py. The
  system message after "can't open display" depends on the OS.
* Focus history. In tests/rio-clients.py, focus A, B, C, press
  Shift-Alt-Tab twice and hide C. The reference restored B
  and Zig restored A. Hiding the only previously focused window
  activated an untouched client only in Zig. Both X11 probes now
  agree. In Wine the Windows manager also restored A after hiding
  C. The three-client test now checks B after both Hide and Delete
  and verifies that a missing menu font still permits startup.
  In `tests/rio-grab-focus.py`, the `owner-destroy` case destroys C,
  the current owner of dialog D, while the desktop menu is open.
  Both managers restored focus to B on release. Subsequent Alt-Tab
  presses visited A, B, D in the reference and A, D, B in Zig.
  Restoring focus now preserves the existing client order.
  The `owner-remap-0` through `owner-remap-3` cases withdraw C while
  D remains visible. Each Shift-Alt-Tab rotates one entry, starting
  with withdrawn C. After two rotations and a remap, six Alt-Tab
  presses gave ABCABC in C and BDACBD in Zig. Both now produce ABCABC.
  With three rotations the first Alt-Tab raises the current dialog D
  and the sequence is DACDAC.
  In the `startup-0` through `startup-3` cases, A, B and C are already
  mapped when rio starts. Forward Alt-Tab skipped A in C and visited
  it first in Zig. Both managers now produce BCBC, then BCDBCD after
  D opens. One or two reverse rotations bring A into the cycle because
  the reference includes its unmapped sweep and menu windows. The
  `startup-dual` case puts C on another X screen and checks that the
  same forward cycle crosses roots.
  In `startup-late`, A and D exist but only B and C are mapped.
  The reference alternated between B and C. Zig kept selecting C.
  Both now reserve list positions for the unmapped windows and retain
  them when D maps before A. The `late-map` case repeats the sequence
  with windows created after startup. In `startup-forget`, destroying
  A before its first map moves B to the excluded tail.
  The `startup-raise` and `startup-lower` cases reparent A into
  unmapped D, return A to the root and destroy D. A request to raise
  A before its first map kept focus on E. The next four Alt-Tab
  presses after mapping A gave CEAC in C and CAEC in Zig. Both now
  give CEAC for Above and CAEC for Below.
* Windows menu selection. With two tiled clients, choose Delete and
  press and release over different clients. Neither closes. Hiding
  the inactive client keeps the other focused. Restoring from the
  first hidden row focuses that client. Deleting the inactive client
  now leaves focus on the restored client. The pinned C manager and
  Wine both passed this sequence. The controller posts both mouse
  transitions to the same queue before opening the next menu.
* Desktop focus. On one private Xvfb screen, focus A then B, switch
  to an empty desktop and return. Closing B leaves focus on rio's
  input window in the C reference. Closing B while away also leaves
  A visible and inactive on return. Wine originally focused A after
  closing B. The Windows controller now checks both sequences against
  the manager's own input window, including after intervening Hide,
  Restore and Delete operations.
* X11 multiple screens. The dual test alternates clicks between A and
  B on separate Xvfb roots, then closes B. The reference tracked A,
  B, A, B, A. The port tracked A, B, B, B and no client. All roots
  now share the same keyboard focus and activation order. In the
  dual-switch test, visiting an empty desktop and returning restores
  B but closing B leaves focus on the sink. Both managers match this
  sequence too. The fixture uses XWarpPointer because XTest motion
  alone failed to switch roots on this Xvfb build.
* X11 New on multiple screens. Run `tests/rio-hints.py` with the
  manager path and `multinew`. New on roots 1, 0, 1 placed unpositioned
  clients at (4,4), (24,24), (44,44) in C. Zig previously restarted
  the sequence on each root. Both managers now also wait for a sweep
  on root 0 when a command launched on root 1 opens its terminal on
  root 0. Both already set DISPLAY for the selected screen and treated
  an 800×600 client as borderless only on the smaller 800×600 screen.
* Windows multiple monitors. Run `sh tests/rio-wine-monitors.sh PREFIX`
  after installing windows-tests. The fixture runs Xephyr inside a
  private Xvfb. It verifies the actual Win32 rectangles of three test
  windows tiled independently in two supplied work areas. That passed
  on Wine 11.23. The installed controller also checks xshove -s1 and
  independent tiling on systems exposing two usable monitors. Here
  Xinerama reported 800×600 and 640×480 heads, but GetMonitorInfoW
  returned the primary rectangle twice and a zero-width secondary
  work area. The controller therefore skipped secondary discovery.
  A physical two-monitor Windows system remains unverified.

### Windows Reshape across applications

In plan9port, `menu.c` calls `selectwin(1, 0, s)` before starting the
button 3 sweep. Press and release button 3 over the same window to pick
it. The next button 3 drag sets the outer rectangle, even if it starts
inside a different client. Releasing the pick over a different client
cancels the operation.

On Windows, foreground applications can receive the pick while rio has
background capture. The 16 ms timer can also miss a complete click.
While picking a target for Reshape, Move, Hide or Delete, rio takes
button transitions directly. During Reshape it tracks the desktop
pointer through the separate sweep. A wheel event or another button
cancels Reshape and rio waits for held buttons to be released.
The timer keeps updating the red outline even without native capture.

* `tests/rio-visual.py` checks every edge of a cross-window sweep,
  restores the selected window and verifies the other frame is unchanged.
  Run with and without `RIO_TEST_LIVE=1` on private Xvfb and Wine.
* On a disposable Windows desktop, run `rio-test.exe --reshape rio.exe`
  with the installed manager path. The helper puts a foreign application
  in the foreground and uses real mouse input over two child buttons.
  It checks for leaked clicks, red edges before release and both final
  rectangles. Before the fix the first child received the pick. Capturing
  just the clicks still left the outline at the last desktop position.
