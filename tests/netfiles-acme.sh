#!/bin/sh
# Keep all traffic inside a new namespace.
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
NAMESPACE=$(mktemp -d)
export NAMESPACE PLAN9_DISPLAY=offscreen
pids=
cleanup(){
    for p in $pids; do kill "$p" 2>/dev/null || :; done
    for p in $pids; do wait "$p" 2>/dev/null || :; done
    rm -rf "$NAMESPACE"
}
trap cleanup EXIT
printf 'type is text\nplumb to netfileedit\n' >"$NAMESPACE/rules"
"$bin/ramfs" -S local &
pids="$!"
"$bin/plumber" -f -p "$NAMESPACE/rules" &
pids="$! $pids"
if test -n "${2:-}"; then
    export PLAN9_DISPLAY=x11
    "$bin/acme" -c1 -W 800x600 -f /mnt/font/Fixed/15/font "$NAMESPACE/rules" &
else
    "$bin/acme" &
fi
pids="$! $pids"
retry(){
    n=0
    until "$@"; do
        n=$((n+1))
        test "$n" -lt 100 || return 1
        sleep .05
    done
}
for svc in local plumb acme; do retry test -S "$NAMESPACE/$svc"; done
"$bin/9p" create local/message
printf 'αβγ\n' | "$bin/netfileput" local message
# A batch-only service alongside the posted 9P server. Keep the editor
# isolated from the host's real SSH configuration.
printf 'remote body' >"$NAMESPACE/message"
cat >"$NAMESPACE/sftp" <<'SFTP'
#!/bin/sh
test "$3" = fixture || exit 1
while read -r action src dst; do
    case "$action" in
    -cd) echo 'is not a directory' >&2 ;;
    -get)
        case "$src" in
        /message) /bin/cat "$NAMESPACE/message" >"$dst" || exit 1 ;;
        /reloaded+tail) echo expanded >"$dst" ;;
        *) exit 1 ;;
        esac ;;
    -put)
        test "$dst" = /message || exit 1
        if test -f "$NAMESPACE/deny"; then
            echo "Permission denied" >&2
        else
            /bin/cat "$src" >"$NAMESPACE/message" || exit 1
        fi ;;
    *) exit 1 ;;
    esac
done
SFTP
chmod 700 "$NAMESPACE/sftp"
PATH="$NAMESPACE" "$bin/Netfiles" -D >"$NAMESPACE/netfiles.log" 2>"$NAMESPACE/netfiles.err" &
pids="$! $pids"
retry "$bin/plumb" -d netfileedit -a 'addr=#1,#2' /n/local/message 2>"$NAMESPACE/startup.log" || { cat "$NAMESPACE/startup.log" >&2; exit 1; }
locate(){
    id=$("$bin/9p" read acme/index | awk -v name="$1" '$6 == name {print $1}')
    test -n "$id"
}
retry locate /n/local/message
read_equals(){
    test "$("$bin/9p" read "acme/$id/$1")" = "$2"
}
retry read_equals rdsel β
read_equals body αβγ
"$bin/9p" read "acme/$id/tag" | grep -qF "| Get Put Look "
printf edited | "$bin/9p" write "acme/$id/body"
"$bin/plumb" -d netfileedit -a 'addr=#0,#1' /n/local/message
retry read_equals rdsel α
read_equals body "$(printf 'αβγ\nedited')"
if test -n "${2:-}"; then
    # The two-line rules file gives its unused space to the new client.
    # The second tag starts at y=82 with the 15-pixel font.
    tag_y=90
    grep -q '^netfiles starting$' "$NAMESPACE/netfiles.log"
    grep -q '^9 netfileget local /message$' "$NAMESPACE/netfiles.log"
    printf ' Debug ' | "$bin/9p" write "acme/$id/tag"
    tag=$("$bin/9p" read "acme/$id/tag")
    debug=${tag%%Debug*}
    for level in chatty off minimal; do
        "$2" acme "$((18+9*${#debug}))" "$tag_y"
        retry grep -q "^Netfiles debug $level$" "$NAMESPACE/netfiles.log"
    done
    grep -q '^acme Mx .* Debug$' "$NAMESPACE/netfiles.log"
    put=${tag%%Put*}
    "$2" acme "$((18+9*${#put}))" "$tag_y"
    saved(){ test "$("$bin/9p" read local/message)" = "$(printf 'αβγ\nedited')"; }
    retry saved
    grep -q '^9 netfileput local /message$' "$NAMESPACE/netfiles.log"
    printf reloaded | "$bin/netfileput" local message
    tag=$("$bin/9p" read "acme/$id/tag")
    get=${tag%%Get*}
    "$2" acme "$((18+9*${#get}))" "$tag_y"
    retry read_equals body reloaded
    # A body click extends past the word Acme supplied to the entire
    # non-whitespace filename, including punctuation.
    # Resolve relative paths using the edited tag before the next Put.
    printf 'name /n/fixture/message\n' | "$bin/9p" write "acme/$id/ctl"
    printf '+tail' | "$bin/9p" write "acme/$id/body"
    original=$id
    "$2" plumb 36 106
    retry locate /n/fixture/reloaded+tail
    retry read_equals body expanded
    printf 'delete\n' | "$bin/9p" write "acme/$id/ctl"
    id=$original
    printf 'name /n/local/message\n' | "$bin/9p" write "acme/$id/ctl"
    # An explicit selection inside the same token stays exact.
    "$bin/9p" create local/reloaded
    printf selected | "$bin/netfileput" local reloaded
    printf '#0,#8' | "$bin/9p" write "acme/$id/addr"
    printf 'dot=addr\n' | "$bin/9p" write "acme/$id/ctl"
    "$2" plumb 36 106
    retry locate /n/local/reloaded
    retry read_equals body selected
    printf 'delete\n' | "$bin/9p" write "acme/$id/ctl"
    id=$original
    # Replace the second window with a new, as yet unsaved document.
    printf 'delete\n' | "$bin/9p" write "acme/$id/ctl"
    "$bin/plumb" -d netfileedit /n/local/draft
    retry locate /n/local/draft
    test "$("$bin/netfilestat" local draft)" = nonexistent
    printf 'created α' | "$bin/9p" write "acme/$id/body"
    tag=$("$bin/9p" read "acme/$id/tag")
    put=${tag%%Put*}
    "$2" acme "$((18+9*${#put}))" "$tag_y"
    created(){ test "$("$bin/9p" read local/draft 2>/dev/null)" = 'created α'; }
    retry created
    printf 'name /n/local/a Del b\n' | "$bin/9p" write "acme/$id/ctl"
    printf ' copy' | "$bin/9p" write "acme/$id/body"
    tag=$("$bin/9p" read "acme/$id/tag")
    put=${tag%%Put*}
    "$2" acme "$((18+9*${#put}))" "$tag_y"
    copied(){ test "$("$bin/9p" read 'local/a Del b' 2>/dev/null)" = 'created α copy'; }
    retry copied
    created
    "$bin/plumb" -d netfileedit -a 'addr=#1,#2' '/n/local/a Del b'
    retry read_equals rdsel r
    test "$("$bin/9p" read acme/index | grep -c '/n/local/a Del b ')" -eq 1
    printf 'delete\n' | "$bin/9p" write "acme/$id/ctl"
    "$bin/plumb" -d netfileedit /n/fixture/message
    retry locate /n/fixture/message
    retry read_equals body 'remote body'
    # The fake service rejects the first Put. The dirty flag and
    # spelling of the edited tag must survive until a successful retry.
    printf 'name /n/fixture/./message\n' | "$bin/9p" write "acme/$id/ctl"
    printf ' edited α' | "$bin/9p" write "acme/$id/body"
    tag=$("$bin/9p" read "acme/$id/tag")
    put=${tag%%Put*}
    touch "$NAMESPACE/deny"
    "$2" acme "$((18+9*${#put}))" "$tag_y"
    retry grep -q 'PutFailed' "$NAMESPACE/netfiles.err"
    read_equals body 'remote body edited α'
    test "$(cat "$NAMESPACE/message")" = 'remote body'
    dirty(){ test "$("$bin/9p" read "acme/$id/ctl" | awk '{print $5}')" = "$1"; }
    dirty 1
    read_equals tag "$tag"
    rm "$NAMESPACE/deny"
    "$2" acme "$((18+9*${#put}))" "$tag_y"
    retry dirty 0
    "$bin/9p" read "acme/$id/tag" | grep -q '^/n/fixture/message '
    test "$(cat "$NAMESPACE/message")" = 'remote body edited α'
    printf 'remote update' >"$NAMESPACE/message"
    printf 'name /n/fixture/./message\n' | "$bin/9p" write "acme/$id/ctl"
    tag=$("$bin/9p" read "acme/$id/tag")
    get=${tag%%Get*}
    "$2" acme "$((18+9*${#get}))" "$tag_y"
    retry read_equals body 'remote update'
    retry dirty 0
    "$bin/9p" read "acme/$id/tag" | grep -q '^/n/fixture/message '
fi
"$bin/plumb" -d netfileedit /n/local
retry locate /n/local/
"$bin/9p" read "acme/$id/body" | grep -q message
if test -z "${2:-}"; then
    test "$("$bin/9p" read acme/index | grep -c '/n/local/message ')" -eq 1
    "$bin/plumb" -d netfileedit /n/fixture/message
    retry locate /n/fixture/message
    retry read_equals body 'remote body'
fi

retry locate /n/fixture/message
# The live tag controls window reuse before Get or Put has run.
printf 'name /n/fixture/draft\n' | "$bin/9p" write "acme/$id/ctl"
"$bin/plumb" -d netfileedit -a 'addr=#1,#3' /n/fixture/draft
retry read_equals rdsel em
test "$("$bin/9p" read acme/index | grep -c '/n/fixture/draft ')" -eq 1
# An invalid address should not discard a successfully opened file.
printf "remote body" >"$NAMESPACE/message"
"$bin/plumb" -d netfileedit -a 'addr=#999' /n/fixture/message
retry locate /n/fixture/message
retry read_equals body 'remote body'
opened=$id
"$bin/plumb" -d netfileedit -a 'addr=#0,#6' /n/fixture/message
retry read_equals rdsel remote
retry locate /n/fixture/message
test "$id" = "$opened"
