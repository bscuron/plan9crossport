#!/bin/sh
# Native Unix development build. Use a private output prefix per worktree.
set -eu
prefix=${1:-zig-out}
if [ "$#" -gt 0 ]; then shift; fi
zig build -Dcopies=false -p "$prefix" "$@"
test -x "$prefix/bin/9"
while IFS= read -r name; do
    alias_path=$prefix/bin/$name
    target=9
    case "$name" in
        */*) mkdir -p "${alias_path%/*}"; target=../9 ;;
    esac
    if [ -L "$alias_path" ] && [ "$(readlink "$alias_path")" = "$target" ]; then continue; fi
    ln -sf "$target" "$alias_path"
done < "$prefix/commands"
