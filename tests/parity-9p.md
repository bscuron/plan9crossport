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
