#!/bin/sh
# Run both desktop fixtures, then compare only snapshots from this run.
set -eu
if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "usage: $0 windows-prefix output-directory [x11-menu.pcf.gz]" >&2
    exit 2
fi
prefix=$1
output=$2
dir=$(dirname "$0")
mkdir -p "$output"
shots=$(mktemp -d "$output/run.XXXXXXXX")
echo "Recording isolated sessions in $shots"
python3 "$dir/rio-reference.py" "$shots/x11"
python3 "$dir/rio-visual.py" "$prefix" "$shots/windows"
python3 "$dir/rio-compare.py" "$shots/x11" "$shots/windows" "$shots/default.html"
echo "Default comparison in $shots/default.html"
if [ "$#" -eq 3 ]; then
    python3 "$dir/rio-visual.py" "$prefix" "$shots/windows-font" --font "$3"
    echo "Checking exact match in $shots/same-font.html"
    python3 "$dir/rio-compare.py" "$shots/x11" "$shots/windows-font" "$shots/same-font.html" --exact
fi
if [ -n "${RIO_X11_MANAGER:-}" ]; then
    python3 "$dir/rio-reference.py" "$shots/zig-x11" --manager "$RIO_X11_MANAGER"
    python3 "$dir/rio-compare.py" "$shots/x11" "$shots/zig-x11" "$shots/zig-x11.html" --x11-port --exact
    if [ "${RIO_X11_CLIENTS:-}" = 1 ]; then
        python3 "$dir/rio-reference.py" "$shots/zig-clients" --manager "$RIO_X11_MANAGER" --clients
        python3 "$dir/rio-compare.py" "$shots/x11" "$shots/zig-clients" "$shots/zig-clients.html" --x11-port --exact
    fi
fi
