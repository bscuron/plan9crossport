#!/bin/sh
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
d=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -f "$d/hello" "$d/sample.c" "$d/sample" "$d/pe.c" "$d/pe.exe" "$d/pe.pdb" "$d/types.c" "$d/types.o"; rmdir "$d"' EXIT
printf '#!/bin/sh\necho hello\n' >"$d/hello"
chmod +x "$d/hello"
test "$("$bin/src" -n "$d/hello")" = "$d/hello"
test "$(PATH="$d:$PATH" "$bin/9" src -n hello)" = "$d/hello"
# Generate a small ELF fixture with two distinct line locations.
cat >"$d/sample.c" <<'C'
int sample(void) { return 0; }
int main(void) { return sample(); }
C
case $(uname -s) in
Linux|OpenBSD|NetBSD|FreeBSD)
    cc -g -O0 "$d/sample.c" -o "$d/sample"
    test "$("$bin/src" -n "$d/sample")" = "$d/sample.c:2"
    test "$("$bin/9" src -n -s sample "$d/sample")" = "$d/sample.c:1"
    test "$("$bin/src" -n -s missing "$d/sample")" = "$d/sample.c:2"
    ;;
esac
# A PE executable with embedded DWARF needs no Windows runtime to inspect.
cat >"$d/pe.c" <<'C'
typedef struct Node { struct Node *next; int value; } Node;
Node root;
void __main(void) {}
int main(void) { return root.value; }
C
zig cc -Wno-unused-command-line-argument -target x86_64-windows-gnu -gdwarf-4 -fno-sanitize=all -O0 -nostdlib -Wl,--entry=main -o "$d/pe.exe" "$d/pe.c"
test "$("$bin/src" -n "$d/pe.exe")" = "$d/pe.c:4"
"$bin/acidtypes" "$d/pe.exe" | grep -q '^sizeofNode = 16;$'
# Thin Mach-O with type records in __DWARF, built without an Apple SDK.
cat >"$d/types.c" <<'C'
typedef struct Pair { int a, b; } Pair;
Pair value;
C
zig cc -target aarch64-macos -gdwarf-4 -c "$d/types.c" -o "$d/types.o"
"$bin/acidtypes" "$d/types.o" | grep -q '^sizeofPair = 8;$'
# 32 and 64-bit universal headers with section offsets relative to the slice.
python3 - "$d/types.o" "$bin/acidtypes" <<'PY'
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

thin = Path(sys.argv[1]).read_bytes()
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / 'universal'
    for endian in ['>', '<']:
        for wide in [False, True]:
            header = struct.pack(endian + 'II', 0xcafebabe + wide, 1)
            entry = struct.pack(endian + ('IIQQI' if wide else 'IIIII'),
                                0x100000c, 0, 4096, len(thin), 12)
            path.write_bytes((header + entry).ljust(4096, bytes(1)) + thin)
            output = subprocess.check_output([sys.argv[2], str(path)])
            assert b'sizeofPair = 8;' in output, output
PY
