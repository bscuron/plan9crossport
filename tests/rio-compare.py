"""Compare paired, lossless captures from rio-reference.py and rio-visual.py."""
import argparse
import base64
import html
from pathlib import Path
import struct
import zlib

STAGES = """01-desktop 02-menu 02-sweep-first 03-first 03-desktops 03-two 03-end 03-back 03-start 02-sweep-second
04-pair 04-menu-over-terminals 05-moving 05-moved 06-resizing 06-resized
06-menu-moving 06-menu-moved 06-middle-resizing 06-middle-resized
07-reshaping 07-reshaped 07-terminal-button-three 08-nested-sweep 08-nested
09-hidden 09-restore-menu 09-visible""".split()


def capture(path):
    # The shared Screen.snapshot encoder emits one RGB IDAT, filter zero.
    png = path.read_bytes()
    width, height = struct.unpack_from(">II", png, 16)
    size = struct.unpack_from(">I", png, 33)[0]
    if (png[24:29] != bytes((8, 2, 0, 0, 0)) or png[37:41] != b"IDAT"
            or not 0 < width * height <= 4096 * 2160):
        raise ValueError(f"Unexpected capture format in {path}")
    stride = 3 * width + 1
    pixels = zlib.decompress(png[41:41 + size])
    if len(pixels) != stride * height or any(pixels[::stride]):
        raise ValueError(f"Invalid RGB rows in {path}")
    return width, height, pixels, base64.b64encode(png).decode()


def compare(a, b):
    w, h = a[:2]
    if b[:2] != (w, h):
        raise ValueError("Different screen resolutions")
    left, top, right, bottom, count = w, h, -1, -1, 0
    for y in range(h):
        start = y * (3 * w + 1) + 1
        rows = [im[2][start:start + 3*w] for im in (a, b)]
        if rows[0] == rows[1]:
            continue
        top, bottom = min(y, top), y
        for x, (p, q) in enumerate(zip(*(struct.iter_unpack("BBB", r) for r in rows))):
            if p != q:
                count += 1
                left, right = min(x, left), max(x, right)
    return count, f"{left},{top} – {right},{bottom}" if count else "Identical"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("x11", type=Path)
    parser.add_argument("wine", type=Path)
    parser.add_argument("report", type=Path)
    parser.add_argument("--exact", action="store_true", help="fail for any mismatched pixel")
    parser.add_argument("--x11-port", action="store_true", help="label the second set as Zig X11 rio")
    args = parser.parse_args()
    candidate = "Zig X11 rio" if args.x11_port else "Windows rio under Wine"
    blocks = []
    pointer_differences = []
    gestures = []
    pointers = [("desktop", "Desktop"), ("first", "First terminal"),
                ("second", "Second terminal"), ("inactive", "Inactive terminal"),
                ("held", "Hold"), ("released", "Resume"),
                ("aim", "New"), ("box", "Drawing"), ("target", "Select window")]
    pointers.extend([("menu-target", "Move over client"), ("menu-press", "Move press"),
                     ("nested-aim", "New over client"), ("08-nested-sweep", "Sweep over client"),
                     ("05-moving", "Border Move"), ("06-resizing", "Edge resize"),
                     ("06-menu-moving", "Menu Move"), ("06-middle-resizing", "Button 2 resize")])
    pointers.extend(("border-" + side, "Border " + side.upper())
                    for side in ("n", "ne", "e", "se", "s", "sw", "w", "nw"))
    stages = list(STAGES)
    # Keep older captures readable. A new reference requires all seven
    # matching snapshots and hotspot-relative cursor samples.
    if (args.x11 / "reshape-pick-abort.png").is_file():
        index = stages.index("07-reshaping")
        stages[index:index] = ["reshape-" + name for name in (
            "pick-abort", "cancelling", "cancelled", "reverse", "reversed",
            "restoring", "restored")]
        pointers.extend(("reshape-" + name, "Reshape " + name) for name in (
            "target", "pick-abort", "aim", "abort-box", "sweep-abort", "box",
            "reverse", "released"))
    for key, name in pointers:
        filename = f"cursor-{key}.txt"
        reference = args.x11 / filename
        if not reference.exists():  # Historical captures only stored desktop pixels.
            continue
        result = args.wine / filename
        match = result.is_file() and reference.read_bytes() == result.read_bytes()
        status = "identical" if match else "different or missing"
        if not match:
            pointer_differences.append(name)
        print(f"{name} cursor {status}")
        for side, folder in (("Original", args.x11), ("Zig", args.wine)):
            png = folder / f"cursor-{key}.png"
            if png.is_file():
                data = base64.b64encode(png.read_bytes()).decode()
                gestures.append(f'<figure><img alt="{name}" src="data:image/png;base64,{data}">'
                                f'<figcaption>{side} {name}</figcaption></figure>')
        gestures.append(f"<span>{status}</span>")
    if gestures:
        blocks.append("<h2>Gesture cursors</h2><aside>" + "".join(gestures) + "</aside>")
    cursors = []
    for label in ("desktop", "first", "second", "inactive"):
        path = args.wine / f"cursor-{label}.png"
        if path.exists():
            data = base64.b64encode(path.read_bytes()).decode()
            cursors.append(f'<figure><img alt="{label}" src="data:image/png;base64,{data}">'
                           f'<figcaption>{label}</figcaption></figure>')
    if cursors:
        blocks.append('<h2>Windows hover cursors under Wine</h2><aside>' + "".join(cursors) + '</aside>')
    total = changed = 0
    for stage in stages:
        a, b = (capture(folder / (stage + ".png")) for folder in (args.x11, args.wine))
        n, bounds = compare(a, b)
        total += n
        changed += int(n != 0)
        print(f"{stage:25} {n:7} changed   {bounds}")
        summary = f"{n:,} different pixels ({100*n/(a[0]*a[1]):.3f}%) · {bounds}"
        blocks.append(f"""<section class="{'different' if n else 'same'}"><h2>{html.escape(stage)}</h2><p>{summary}</p>
        <div><img alt="Installed X11 rio" src="data:image/png;base64,{a[3]}">
        <img alt="{candidate}" src="data:image/png;base64,{b[3]}"></div></section>""")
    overview = (f"{len(stages)-changed} of {len(stages)} stages match exactly. "
                f"{total:,} differing pixels across {changed} stages.")
    print(overview)
    args.report.write_text("""<!doctype html><meta charset=utf-8><title>rio desktop comparison</title>
    <style>body{background:#172126;color:#eef4f1;font:16px system-ui;margin:2%}
    header{position:sticky;top:0;background:#172126;padding:12px 0;z-index:2}
    h2{font-size:18px;margin-bottom:0}section{margin-bottom:3em}div{display:flex;position:relative}
    img{width:50%;height:auto}button{padding:.5em;margin-right:1em}
    .only-changes .same{display:none}button[aria-pressed=true]{background:#b8ebdc}
    .different h2{color:#ffd384}p{max-width:80ch}
    .diff img{width:100%}.diff img+img{position:absolute;left:0;mix-blend-mode:difference}
    aside{display:flex;flex-wrap:wrap}figure{margin:1em;text-align:center}
    .diff aside img,aside img{width:auto;height:48px;image-rendering:pixelated;background:#777;padding:8px}
    .diff div{isolation:isolate}</style>
    <h1>rio desktop comparison</h1>
    <strong>""" + overview + """</strong>
    <p>Each row counts exact RGB differences and gives their inclusive bounding box in screen pixels.
    In difference view, black means identical. Screenshots exclude the hardware pointer.</p>
    <header><button aria-pressed="false" onclick="this.setAttribute('aria-pressed',document.body.classList.toggle('diff'))">Difference view</button>
    <button aria-pressed="false" onclick="this.setAttribute('aria-pressed',document.body.classList.toggle('only-changes'))">Only changed stages</button>
    Installed X11 rio on the left · """ + candidate + """ on the right</header>
    """ + "".join(blocks), encoding="utf-8")
    if args.exact and pointer_differences:
        raise SystemExit("Different cursor pixels or hotspot for " + ", ".join(pointer_differences))
    if args.exact and total:
        raise SystemExit(f"{total} differing pixels across {len(stages)} stages")


if __name__ == "__main__":
    main()
