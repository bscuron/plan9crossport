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

Run the regression tests with `zig test src/acmefs.zig -j1`.
The Put tests also change the disk file again after the first warning
and check that two views of one document cannot confirm a warning in
a single Putall.
