# Acme keyboard comparisons

These checks used plan9port `5eb5c9fa` on a private Xvfb display, temporary
home, files and namespace. The driver in `tests/rio-reference.py` supplied
the display and XTest events. Each Acme ran with one column in an 800×600
window. Read `acme/1/body`, `tag` and `rdsel` with 9p to inspect results.

- **KEY-01** Click the body at the start of `word abc`, type `y`, move to
  the file tag without clicking and type `tag`. Move back over the body and
  type `abc`. Both editors produced `yabcword abc` with `tag` appended to
  the file tag. Running with `-b` gave `ytagabcword abc` and an unchanged
  tag. The Zig tests also exercise different columns, header text and the
  tag box where typing has no effect.
- **KEY-04** In both editors typing `abcd` and pressing Escape made
  `rdsel` return exactly `abcd`. Typing `y` replaced that selection.
- **KEY-06, KEY-17** Start with `Undo`, `Redo`, and `word def` on separate
  lines. Insert `abcd` before `word`. In upstream Acme, middle-clicking
  Undo removed all four letters. Redo restored and selected `abcd`.
  Typing `k` and invoking Undo restored the selected `abcd`. Inserting
  `abcd`, Enter and `xyz` before `word` instead, Undo removed only
  `xyz`. The Zig tests check the same undo boundary, event delivery,
  UTF-8 selections and undo past 1024 independent edits. Upstream's
  history capacity was not measured.
