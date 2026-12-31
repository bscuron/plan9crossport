#!/bin/sh
# Native Unix development build. Use a private output prefix per worktree.
set -eu
prefix=${1:-zig-out}
if [ "$#" -gt 0 ]; then shift; fi
zig build -Dcopies=false -p "$prefix" "$@"
test -x "$prefix/bin/9"
while IFS= read -r name; do
    alias_path=$prefix/bin/$name
    if [ -L "$alias_path" ] && [ "$(readlink "$alias_path")" = 9 ]; then continue; fi
    ln -sf 9 "$alias_path"
done < "$prefix/commands"
