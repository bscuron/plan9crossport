"""Compare B2 commands and B2-B1 arguments on a private Acme display."""
from pathlib import Path
import runpy
import sys
import time

acme = runpy.run_path(str(Path(__file__).with_name("acme-layout.py")))["acme"]
prefix = Path(sys.argv[1]).resolve()
options = ["-c1", "-W", "800x600"]


def select(ninep, lines, i):
    start = sum(len(line) + 1 for line in lines[:i])
    ninep("1/addr", f"#{start},#{start + len(lines[i])}".encode())
    ninep("1/ctl", b"dot=addr")


def expect(ninep, path, expected, field=None):
    for _ in range(30):
        time.sleep(.08)
        value = ninep(path)
        if field is not None:
            value = value.split()[field]
        if value == expected:
            return
    raise AssertionError((path, value, expected))


lines = ["Tab 6extra", "Tab 010", "Tab 5 junk", "Tab 0x7", "Tab 4", "Tab +7"]
with acme(prefix, options, ["one"], "\n".join(lines) + "\n") as (screen, _, ninep):
    for i, columns in enumerate([6, 8, 5, 7, 4, 4]):
        select(ninep, lines, i)
        screen.click(2, 25, 58 + 16*i)
        expect(ninep, "1/ctl", str(columns*9).encode(), 7)
    expect(ninep, "2/body", ninep("1/tag").split()[0] + b": Tab 4\n")

lines = ["6", "Tab 3", "Indent ON extra", "Incl . ..", "Incl", "Look target", "target"]
with acme(prefix, options, ["one"], "\n".join(lines) + "\n") as (screen, _, ninep):
    # Sweep Tab 3 with B2 and press B1 to supply the previous selection, 6.
    screen.move(16, 58)
    screen.button(1, True)
    screen.move(26, 58)
    screen.button(1, False)
    expect(ninep, "1/rdsel", b"6")
    screen.move(16, 74)
    screen.button(2, True)
    screen.move(55, 74)
    screen.button(1, True)
    screen.button(1, False)
    screen.button(2, False)
    expect(ninep, "1/ctl", b"54", 7)

    # Look instead prefers its inline argument over the chord.
    select(ninep, lines, 5)
    screen.move(25, 58 + 16*5)
    screen.button(2, True)
    screen.button(1, True)
    screen.button(1, False)
    screen.button(2, False)
    expect(ninep, "1/rdsel", b"target")
    for i in [3, 4, 2]:
        select(ninep, lines, i)
        screen.click(2, 25, 58 + 16*i)
        time.sleep(.2)
    expect(ninep, "2/body", b". .. \nIndent ON\n")

def chord(screen, ninep, argument, command):
    screen.move(16, 58)
    screen.button(1, True)
    screen.move(16 + 9*len(argument), 58)
    screen.button(1, False)
    expect(ninep, "1/rdsel", argument.encode())
    screen.move(16, 74)
    screen.button(2, True)
    screen.move(16 + 9*len(command), 74)
    screen.button(1, True)
    screen.button(1, False)
    screen.button(2, False)


# fontx takes a chord as one name. New and Kill act on it first.
for argument, command in [("missing face", "Font fix"), ("two", "Kill abc"), ("two", "New abc")]:
    body = f"{argument}\n{command}\n"
    with acme(prefix, options, ["one"], body) as (screen, _, ninep):
        chord(screen, ninep, argument, command)
        if command == "Font fix":
            expect(ninep, "2/body", b"can't open font file missing face: No such file or directory\n")
        elif command == "Kill abc":
            expect(ninep, "2/body", b"Kill: no process two\nKill: no process abc\n")
        else:
            directory = ninep("1/tag").split()[0].rsplit(b"/", 1)[0]
            expect(ninep, "2/tag", directory + b"/two", 0)
            expect(ninep, "3/tag", directory + b"/abc", 0)
            expect(ninep, "4/body", b"can't open " + directory + b"/abc: No such file or directory\n")
print("Acme command arguments, tab widths and warnings passed")
