#!/bin/sh
# Test clipboard ownership on an isolated, authenticated X server only.
set -eu
export PLAN9_TEST_PRIVATE_PASTEBOARD=1
tmp=$(mktemp -d)
server=
manager=
cleanup() {
    for pid in "$manager" "$server"; do
        if test -n "$pid"; then kill "$pid" 2>/dev/null || :; wait "$pid" || :; fi
    done
    rm -f "$tmp/owner" "$tmp/auth" "$tmp/log" "$tmp/sent" "$tmp/received"
    rmdir "$tmp"
}
trap cleanup EXIT
export DISPLAY=:$((8100 + $$ % 1500)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
sleep 1
kill -0 "$server"
nine="${NINE:-zig-out/bin/9}"
cc -I/usr/X11R6/include "$(dirname "$0")/snarf-owner.c" -L/usr/X11R6/lib -lX11 -o "$tmp/owner"
# Two independent graphical clients own and consume text, even while idle.
PLAN9_DISPLAY=x11 timeout 30 python3 - "$nine" "$tmp/owner" <<'PY'
import struct,sys,subprocess,time
def string(s):
    return struct.pack(">I",len(s))+s
def call(proc,kind,data=b""):
    proc.stdin.write(struct.pack(">IBB",len(data)+6,7,kind)+data)
    proc.stdin.flush()
    length,tag,code=struct.unpack(">IBB",proc.stdout.read(6))
    reply=proc.stdout.read(length-6)
    assert (tag,code)==(7,kind+1),(code,reply)
    return reply
clients=[]
try:
    for name in (b"one",b"two"):
        p=subprocess.Popen([sys.argv[1],"devdraw"],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
        clients.append(p)
        call(p,14,string(b"240x120")+string(name))
    for i,text in enumerate(("one ☀","two\nβ","updated","")):
        producer=clients[i%2]
        consumer=clients[1-i%2]
        data=text.encode()
        call(producer,18,string(data))
        assert call(consumer,16)==string(data)
        assert call(producer,16)==string(data)
        assert subprocess.check_output(["xclip","-selection","clipboard","-out"],timeout=3)==data
    # Xlib uses a 24-byte ChangeProperty header and an extra length
    # word when BIG-REQUESTS is needed. Above that limit the owner still
    # reads its text, while other clients receive an empty property.
    info=subprocess.check_output(["xdpyinfo"],text=True,timeout=3)
    limit=int(next(line for line in info.splitlines() if line.startswith("maximum request size:")).split()[-2])
    core=65535*4-24
    largest=limit-(28 if limit>65535*4 else 24)
    for size in (core,core+1,largest,largest+1):
        if size>32*1024*1024-10: continue
        data=b"x"*(size-1)+b"!"
        call(clients[0],18,string(data))
        assert call(clients[0],16)==string(data),("local snarf",size)
        expected=data if size<=largest else b""
        assert call(clients[1],16)==string(expected),("remote snarf",size)
    # The byte count includes the suffix, but drawfcall exposes a C string.
    call(clients[0],18,string(b"visible\0suffix"))
    assert call(clients[0],16)==string(b"visible")
    for selection in ("primary", "clipboard"):
        for target in ("UTF8_STRING","text/plain;charset=UTF-8","text/plain;charset=utf-8","TARGETS"):
            data=subprocess.check_output(["xclip","-selection",selection,"-out","-target",target],timeout=3)
            expected=b"UTF8_STRING\nSTRING\nTEXT\nCOMPOUND_TEXT\n" if target=="TARGETS" else b"visible"
            assert data==expected,(selection,target,data)

    # PRIMARY still wins over the nonempty clipboard even if both
    # conversion attempts are empty. STRING replies preserve legacy bytes.
    for mode,expected in (("legacy",b"caf\xe9"),("empty-utf8",b"caf\xe9"),
                          ("text",b"caf\xe9"),("empty",b""),
                          ("mislabeled",b"unicode"),("silent",b"unicode")):
        owner=subprocess.Popen([sys.argv[2],mode],stdout=subprocess.PIPE)
        try:
            assert owner.stdout.readline()==b"ready\n"
            actual=call(clients[1],16)
            assert actual==string(expected),(mode,actual)
        finally:
            owner.terminate()
            owner.wait(timeout=3)
            owner.stdout.close()
    def own(selection, text):
        proc=subprocess.Popen(["xclip","-quiet","-selection",selection,"-in"],stdin=subprocess.PIPE)
        proc.stdin.write(text)
        proc.stdin.close()
        time.sleep(.2)
        return proc
    primary=own("primary",b"first")
    try:
        assert call(clients[0],16)==string(b"first")
    finally:
        primary.terminate()
        primary.wait(timeout=3)
    assert call(clients[1],16)==string(b"visible")
    call(clients[0],18,string(b"visible"))
    # Replacing CLIPBOARD leaves PRIMARY available. Only fall back to
    # CLIPBOARD when there is no primary owner.
    other=own("clipboard",b"external\0suffix")
    try:
        assert call(clients[1],16)==string(b"visible")
        primary=own("primary",b"selected")
        try:
            assert call(clients[0],16)==string(b"selected")
        finally:
            primary.terminate()
            primary.wait(timeout=3)
        assert call(clients[0],16)==string(b"external")
        call(clients[1],18,string(b"replacement"))
        assert other.wait(timeout=3)==0
    finally:
        if other.poll() is None: other.kill()
        other.wait()
finally:
    for p in clients:
        p.stdin.close()
        try:
            assert p.wait(timeout=3)==0
        finally:
            if p.poll() is None: p.kill()
            p.wait()
PY
"${NINE:-zig-out/bin/9}" snarfer -v >"$tmp/log" &
manager=$!
sleep 1
kill -0 "$manager"
for data in "café" "two lines
第二"; do
    printf %s "$data" >"$tmp/sent"
    # The producer terminates after the selection manager claims ownership.
    timeout 5 xclip -quiet -selection clipboard -in <"$tmp/sent"
    kill -0 "$manager"
    timeout 5 xclip -selection clipboard -out >"$tmp/received"
    cmp "$tmp/sent" "$tmp/received"
done
grep -q '^snarf{café}$' "$tmp/log"
