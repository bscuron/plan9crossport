#!/bin/sh
# Exercise stack's debugger protocol with an argument recorder only.
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp/bin/9" "$tmp/bin/db" "$tmp/bin/psu" "$tmp/ref" "$tmp/got"; rmdir "$tmp/bin" "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/db" <<'DB'
#!/bin/sh
for arg do printf '<%s>' "$arg"; done
/bin/cat
DB
cat >"$tmp/bin/9" <<'NINE'
#!/bin/sh
test "$1" = db || exit 2
shift
exec db "$@"
NINE
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/psu"
chmod +x "$tmp/bin/"*
check_stack() {
    PATH="$tmp/bin:/bin:/usr/bin" "$PLAN9/bin/stack" "$@" </dev/null >"$tmp/ref"
    PLAN9=$tmp "$bin/9" stack "$@" </dev/null >"$tmp/got"
    cmp "$tmp/ref" "$tmp/got"
    PLAN9=$tmp "$bin/stack" "$@" </dev/null >"$tmp/got"
    cmp "$tmp/ref" "$tmp/got"
}
check_stack
check_stack 7
check_stack 1arg2 'two words'
check_stack 'build dir/core' 'a.out'
check_stack dir/core.7 foo
check_stack x.core 'one' 'two'
if PLAN9=$tmp "$bin/stack" no-such-test-command-p9 >"$tmp/got"; then exit 1; fi
test "$(cat "$tmp/got")" = 'stack: no process no-such-test-command-p9'
