# plan9crossport

A partial Zig port of plan9port. The executable uses Zig's standard library
and native OS facilities. Building it requires no checkout of plan9port or
third-party packages. Tested with Zig 0.17.1+be248cc1f on x86-64 OpenBSD.

```sh
zig build
zig build test
zig-out/bin/9 echo hello
zig-out/bin/9 cleanname -d /usr/local ../bin
zig-out/bin/9 wc -lwrbc README.md
```

The build installs the reference manuals in `man/`. The `lib/` directory
includes the spell dictionaries, keyboard and Unicode tables, MIME types,
Acme rc helpers, hyphenation data, and lex and yacc templates. The word
list, units database and fortunes are also built into the executable.
Set `PLAN9` to use data from another installation.

The original book indexing examples are in `lib/index/`. The historical
`ix.macro` and `ix.test` use an older record format. For `make.index`,
supply a page number, a tab, then `IX ` and the term. Run it in a working
directory where it can replace its intermediate files.

Set `PLAN9_DISPLAY=x11` for local 24-bit X11 windows,
`PLAN9_DISPLAY=cocoa` for native macOS AppKit windows, or
`PLAN9_DISPLAY=win32` for native Win32 windows. This enables interactive
`devdraw`, `sam`, `acme`, `faces` and document viewers. `paint` launches a
window directly. The Windows backend displays top-down 32-bit memory images
through GDI and uses the Win32 message queue for input. Client sizes are
fixed except in `9term`, `acme`, `paint` and image and document viewers.
Graphical devdraw exchanges Unicode text with the
X11, macOS and Windows clipboards.
On Windows, run `zig-out\bin\acme.exe` after a normal build. Acme opens a
window by default. Middle-click `win` in Acme to open a shell. Acme
publishes its local 9P service through a named pipe for the current
Windows user. No `NAMESPACE` setting is needed. A second Acme desktop
uses a separate namespace for commands launched from its windows.
If the service cannot start, Acme still edits local files.
Use `PLAN9_DISPLAY=offscreen` to start only the 9P service. Windows terminal
snapshots use a Unix-domain socket in `NAMESPACE` or `%LOCALAPPDATA%\Temp`. `9term` uses
a Unix PTY or Windows ConPTY. Resizing `9term` updates the PTY rows and columns.
`9term` and `win` use ConPTY on Windows and Wine when the necessary APIs
are available. They use redirected pipes on older hosts and when running
`9.exe rc -i` so 9term can handle interactive line editing. Line-oriented commands work in this mode. Programs that need a console,
interactive Ctrl-C signals or terminal resize notifications require ConPTY.
On macOS, `9term` and `paint` default to AppKit.
The macOS backend loads system frameworks at runtime and uses fixed-size
windows except in `9term`, `paint` and image and document viewers.
Command-W and Command-Q close the window. Desktop behavior remains
untested on macOS. Run `zig test src/cocoa_smoke.zig` on a logged-in Mac
to exercise AppKit presentation and window closure.

A macOS build installs `mac/9term.app` and `mac/Plumb.app`. Keep them in
the installation tree or set `PLAN9` explicitly. The terminal starts a
login shell in the home directory. Plumb forwards files and `plumb:` URLs
to the local editor via `macedit`. Finder integration still needs native
testing. Validate the bundle files with `sh tests/macapp.sh zig-out`.

```powershell
$env:PLAN9_DISPLAY = "win32"
.\zig-out\bin\9.exe sam README.md
```

The build installs command names as hard links to one executable. It falls
back to copies on filesystems without hard links. Use `zig build -Dcopies=true`
for independent executables when packaging. These can take several GB.
Run `zig-out/bin/wc` directly or use `zig-out/bin/9 wc`. Windows builds
use the `.exe` suffix.

For native Unix development, `sh tests/dev-build.sh` installs one executable
and relative symlinks for all command names. Use a private build directory
because the script replaces command files there. To choose a prefix and
limit parallel jobs, run `sh tests/dev-build.sh zig-out -j1`. The underlying
`zig build -Dcopies=false` emits the command list in `zig-out/commands`.

With no arguments, `9` exits successfully. Built-in commands take priority.
Both built-in and external commands inherit `PLAN9/bin` first on `PATH`.
The launcher uses its installation root when `PLAN9` is unset. External programs
are separate processes and require an installation of their own.

| Command | Behavior |
| --- | --- |
| `rc [-iIlp] [-c command] [script] [arg ...]` | Run interactive or batch commands with login profiles, synchronized `path` and `PATH`, filename expansion, lists, functions, conditionals, loops, pipelines and file redirection. Use `paint &` to start Paint in the background and `wait $apid` to wait for it. Bare `wait` waits for all background jobs |
| `p [-lines] [file ...]` | Page text on the controlling terminal, with q and !command |
| `getflags [arg ...]` | Parse options using `flagfmt` and emit rc assignments |
| `usage [program]` | Print usage from `0`, `flagfmt` and `args` to standard error |
| `man [-hnpPtw] [section ...] name ...` | Format manual pages for the terminal, preview in the browser, proof or page, emit troff device output with `-t`, or list source paths with `-w` |
| `soelim [file ...]` | Expand troff .so and .nx requests |
| `doctype [-n] [file ...]` | Detect troff preprocessors and print a pipeline |
| `lookman key ...` | Search manual keywords by prefix, intersecting results. Retains upstream status 1 |
| `sig` | Print function signatures from Plan 9 and host manuals |
| `9.rc command [arg ...]` | Run with the same precedence as `9` |
| `u command [arg ...]`, `u.rc command [arg ...]` | Search for host commands before Plan 9 commands |
| `echo [-n] [text ...]` | Join arguments with spaces |
| `basename [-d] path [suffix]` | Extract a filename or directory |
| `cleanname [-d pwd] name ...` | Simplify slash-separated paths lexically |
| `cat [file ...]` | Copy bytes in order |
| `read [-m] [-n nlines] [file ...]` | Read one line by default, with status 1 on an empty read |
| `uniq [-cdu] [-fields] [+bytes] [file]` | Filter adjacent matching newline-terminated records |
| `tr [-cds] set1 [set2]` | Translate, delete or squeeze runes with ranges and octal or hex escapes |
| `zerotrunc` | Copy standard input up to the first zero byte |
| `cmp [-lsL] file1 file2 [offset1 [offset2]]` | Compare bytes with optional start offsets |
| `comm [-123] file1 file2` | Merge sorted lines, suppressing selected columns. Use `-` for stdin |
| `look [-dfinx] [-t c] [string] [file]` | Find matching keys in sorted lines or the embedded Plan 9 word list |
| `fortune [file]` | Select a random newline-terminated record |
| `join [options] file1 file2` | Join sorted records on matching fields |
| `fmt [-j] [-i indent] [-l length] [files ...]` | Wrap paragraphs using rune counts and indentation |
| `col [-bfx]` | Resolve reverse feeds, half lines, and overstrikes |
| `sort [options] [files ...]` | Sort or check lines with numeric, text, month and field keys |
| `pr [options] [files ...]` | Paginate files in columns with headers and line numbering |
| `diff [-acefmnbwr] file1 ... file2` | Compare files or directory trees and emit changes or editing scripts |
| `sed [-gln] [-e script] [-f scriptfile] [files ...]` | Apply editing commands, addresses, and substitutions |
| `awk [-F fs] [-v name=value] [-f scriptfile] [program] [files ...]` | Execute pattern-action programs and process records |
| `ed [-] [-o] [file]` | Edit lines with addresses, marks, substitutions and global commands |
| `deroff [-wi_] [-m mode] [files ...]` | Strip troff requests and produce plain text or words |
| `delatex [files ...]` | Extract words from TeX and LaTeX files |
| `cb [-sj] [-l width] [files ...]` | Indent C source and optionally normalize spacing |
| `tcs [-clsv] [-f from] [-t to] [files ...]` | Convert character sets with Plan 9 mapping tables |
| `htmlfmt [-a] [-u url] [-c charset] [-l width] [files ...]` | Render HTML as wrapped text with optional URLs |
| `spell [-abcvx] [-f dictionary] [files ...]` and `sprog [-abcCvx] [-f dictionary]` | Check roff text or one word per line with embedded American and British spelling tables. |
| `dict [-Dk] [-d dict] [-c command] [word]` and `mkindex [-D] [-d dict]` | Search user-supplied dictionaries under `$dictpath` or `$PLAN9/dict`. An unknown `-d` name prints the dictionary catalog and exits with status 1. `mkindex` generates headword offsets without an index and defaults to OED. It checks `$dictpath` if set, otherwise the current directory followed by `$PLAN9/dict`. Formatting remains partial. |
| `doclean`, `deroman`, `range.prep`, `rotate`, `range.sort`, `range.collapse`, `reroman`, `num.collapse`, `gen.key`, `see.prep`, `final.sort`, `hierarchy`, `format` | Run individual book index stages on files or standard input using the bundled awk and sort |
| `make.index [files ...]` | Format troff IX records and merge cross-references from `see.terms`. Like the original, writes or replaces `foo1` through `foo9`, `foo.see`, `foo.regular`, `foo.hier` and `foo.all` in the working directory. |
| `tbl [files ...]` | Translate troff tables with column widths, numeric alignment, fonts, centering, rules, boxes and custom separators. |
| `eqn [-e] [-dxy] [files ...]` | Generate troff requests for display and inline equations with character spacing, definitions, fractions, radicals and scripts. |
| `troff [-Na] [-Tutf] [-rname] [-mpackage] [files ...]` and `nroff` | Set paragraphs using UTF device metrics, ASCII or terminal output, simple macros, strings and numeric registers. |
| `troff2html [-t title] [files ...]` | Read UTF troff device output and generate HTML with font changes, indentation, symbols and manual links. |
| `htmlroff [-iu] [-m package] [-r register] [files ...]` | Render roff paragraphs, spacing, fonts and character escapes directly to HTML. |
| `tpic [files ...]` | Translate pic diagrams to TeX graph boxes and drawing specials, sharing pic layout and macros. |
| `lex [-tvn9] [files ...]` | Generate C scanners with ordered longest matches, named patterns, start conditions and C actions. |
| `yacc [-advSl] [-o file] [-s stem] [-D level] grammar` | Build LALR parsing tables and C parser source with typed actions, precedence, error recovery, headers and state reports. |
| `upas/unvf` | Decode one attachment from stdin using its transfer encoding and stop at a boundary for encoded parts. |
| `upas/unesc` | Decode hexadecimal escapes inside encoded mail header words. |
| `wmail [address]` | Open a mailto URL or invoke the configured MAILER in 9term. |
| `upas/list check\|add patternfile addr [addr ...]` | Check address files against ordered patterns or append rules for unmatched addresses. |
| `upas/token key [file]` | Print a daily token or check a file for a token from the last 14 days. |
| `upas/deliver recipient fromaddr-file mbox` | Append stdin to a local mailbox under an advisory lock and log delivery. |
| `upas/fs [-bdlnp] [-f mbox] [-m mount] [-s \| -S name]` | Serve local mboxes and numbered MIME parts over 9P. Support refresh, archiving, checked deletion and local notifications. |
| `upas/msgcat message` | Display a local message or mailfs rawunix file with decoded headers and MIME text. |
| `upas/nedmail [-rn] [-S service] [-f mbox \| -s message]` | Browse local and 9P messages, inspect MIME parts and save decoded bodies or mailbox records. With -S, -f selects a named server mailbox. |
| `9 Mail [-sS] [-n service] [-o outgoing] [mailbox [alias]]` | Browse a local upas/fs service in Acme. Read messages, compose replies, save copies and mark messages for deletion. |
| `mail [-rn] [-f mbox]` | Read a mailbox with nedmail. Outbound delivery is pending. |
| `upas/isspam`, `upas/spam`, `upas/unspam`, `upas/spambox`, `upas/unspambox` | Classify or update existing mail profiles for a message or numbered mailbox. |
| `upas/msgtok [-D] [-n length] [-r classify.re] [file]` | Tokenize mail using the pinned Upas classifier tables. |
| `upas/addhash [-o file] profile scale ...` | Merge weighted Upas profiles and expire stale tokens. |
| `upas/bayes [-Dk] [-m limit] profiles ... ~ messages ...` | Rank message hashes against mail profiles and report significant keywords. |
| `dblook name domain` | Resolve face dictionaries and domain aliases in user and distribution face directories. |
| `faces [-hi] [-m mbox] [-W widthxheight]` | Render a mailbox contact sheet as a Plan 9 image on stdout. With the graphical backend enabled, scroll with the wheel or j/k, right-click for sender and subject, left-click to clear history in -h mode, and press q to quit. |
| `upas/aliasmail [-df] [-n namefiles] names ...` | Resolve system aliases and local self references. |
| `upas/filter [-hb] recipient mailbox [regexp mailbox ...]` | Route to a local mailbox by sender, header or message pattern. **Messages above 128 MiB lose their bodies**, matching the C filter. |
| `upas/marshal -o draft [-8n] [-s subject] [-C cc] [-t type] [-a file] [-A inline] [recipients ...]` | Compose an offline MIME draft. Use -o - for stdout. Delivery is unavailable. |
| `auxpm [-mpercent] [files ...]` | Single-column troff page composition with margins, spacing and page titles. |
| `troff2png [troff options] [files ...]` | Render a cropped manuscript page with embedded Times bitmap fonts at 144 dpi. |
| `hget [-dhv] [-o file] [-p body] url` | HTTP downloads, form posts, redirects, proxy and file resumption |
| `fontsrv [-s name] [-p path]` | Serve scaled bitmap and antialiased Plan 9, X11 PCF, TrueType and OpenType CFF fonts over 9P or print a file or directory |
| `grep [options] pattern [files ...]` | Select matching lines with Plan 9 expressions |
| `g [options] pattern [files ...]` | Search source files with filename and line number tags |
| `wc [-lwrbc] [file ...]` | Count lines, words, runes, malformed runes and bytes |
| `md5sum [file ...]` | Print an MD5 checksum per input |
| `sha1sum [file ...]` | Print a SHA-1 checksum per input |
| `sum [-r5] [file ...]` | Print Plan 9 CRC, Research or System V checksums |
| `freq [-dxocr] [file ...]` | Count byte or rune occurrences in each input |
| `split [-n lines] [-f stem] [-e exp] [-s suffix] [-ix] [file]` | Split by line count or pattern, naming pieces from captures |
| `xd [-r] [-s] [-S] [-u] [-a{odx}] [formats] [file ...]` | Dump words, bytes, characters or runes with offsets |
| `dd [-if file] [-of file] [-bs size] [-count n] [-conv list] ...` | Copy, reblock and convert records |
| `du [-asfntuq] [-b blocksize] [file ...]` | Report disk use, byte counts, timestamps or qid paths |
| `ls [-dlmnpqrstuFQ] [file ...]` | List files with Plan 9 quoting, ordering and metadata |
| `lc [ls options] [file ...]` | List names in columns |
| `mc [-] [-width] [-t] [file ...]` | Arrange lines in columns, defaulting to 80 characters |
| `crop [-i n] [-x n] [-y n] [-r x0 y0 x1 y1] [-b r g b] [-c r g b] [-t x y] [file]` | Crop, pad or translate a Plan 9 image |
| `img [-W winsize] [file]` | Display a Plan 9 image at native size from a file or standard input. Press q or Delete to quit. |
| `iconv [-u] [-c chanstr] [file]` | Convert Plan 9 image channels and write compressed or raw pixels. |
| `clock` | Display an analog clock in local time. Use the right-button menu to exit. |
| `colors [-rx]`, `tcolors [-Drx]` | Inspect palette entries or grayscale values with the left button. Use the right-button menu to exit. The tcolors -D flag traces draw messages. |
| `cmapcube [-nbw]` | Rotate a three-dimensional view of the Plan 9 color map. |
| `gview [-m] [-l log] [-W winsize] [infile]` | Display polygonal graphs and select or move paths. |
| `stats [-LYO] [-F font] [-S scale] [-W winsize] [-8bcCeEfiIlmnsw] [machine...]` | Plot system measurements from auxstats and choose graphs with the right button. |
| `tweak [-W winsize] file...` | Edit bitmap images, subfont glyphs, faces and cursors. |
| `statusbar [-kt] [-W winsize] title` | Read progress pairs from stdin and show a window or a text bar. Like plan9port, exits with status 1 at EOF. |
| `resample [-x size] [-y size] [-a size] [file]` | Resize Plan 9 images using dimensions or percentages |
| `nobs [file ...]` | Remove overstruck characters |
| `file [-m] [file ...]` | Identify file formats, text and MIME types |
| `pemencode section [file]`, `pemdecode section [file]` | Write or read a labeled PEM section. The reference encoder drops inputs of one or two bytes and encodes only the first three bytes of a four-byte input. The port preserves this behavior. |
| `gzip [-vcD] [-1-9] [file ...]` | Compress inputs as gzip members, keeping originals |
| `gunzip [-ctvTD] [file ...]` | Extract or list gzip members with CRC checks |
| `tar {crtx}[PRTfgkmpuvz] [archive] [file ...]` | Create, append, list or extract tar archives with gzip, compress and bzip2 support. Reads Plan 9 and GNU binary member sizes |
| `compress [-cfnvC] [-b bits] [file ...]` | Encode Unix .Z streams using adaptive LZW. Prompt before replacing files in an interactive terminal. Use `-f` to force replacement |
| `uncompress [-cfnv] [file ...]` | Decode Unix .Z streams |
| `zcat [file ...]` | Decode Unix .Z streams to standard output |
| `bunzip2 [-cvD] [file ...]` | Decompress bzip2 blocks, including older randomized blocks, and verify checksums |
| `bzip2 [-vcD] [-1-9] [file ...]` | Compress bzip2 blocks with adaptive Huffman tables, retaining inputs |
| `zip [-vD] [-1-9] [-f archive] file ...` | Create a ZIP archive on stdout or in a file, using ZIP64 for large members, offsets and entry counts |
| `unzip [-cistTvD] [-f archive] [file ...]` | List or extract ZIP members from files or streams |
| `32vfs`, `v6fs`, `v10fs` | Serve old Unix disk images with the archive server options. `32vfs -b` selects 512 or 1024 bytes per block |
| `tarfs`, `zipfs`, `cpiofs`, `tapfs`, `tpfs` | Serve a read-only archive using `-i` for standard I/O or `-s name` for a foreground 9P service. Accepts `-p passwd`, `-g group`, `-n` and `-v` |
| `9660srv [-s9Jrv] [-f image] [service]` | Serve ISO 9660 or High Sierra over 9P on standard I/O (-s) or a named socket. Without -f, clients name local regular image files at attach time |
| `mkfs [-prvUx] [-s source] [-z blocksize] (-a or -d dest) proto ...` | Write a Plan 9 archive or update a destination tree |
| `mkext [-huvT] [-d dest] [file ...]` | List or unpack a Plan 9 archive under the destination, defaulting to the current directory |
| `mk9660 [-:9cjr] [-b bootfile] [-p proto] [-s src] [-v volume] image` | Write ISO 9660 with optional El Torito, Plan 9, Joliet or Rock Ridge extensions |
| `dump9660 [-:9cjr] [-m bytes] [-n seconds] [-p proto] [-s src] [-v volume] image` | Add a dated snapshot to a Plan 9 ISO dump or use `-M` for one image |
| `tail [-n N] [-c N] [-f] [-r] [file]` | Select bytes or lines, reverse lines or follow a growing file |
| `tee [-ai] [file ...]` | Copy stdin to stdout and files, optionally appending or ignoring interrupts |
| `mkdir [-p] [-m mode] dir ...` | Create directories, optionally including parents |
| `rm [-fr] [file ...]` | Remove files or empty directories. Refuse roots, `.` and `..` |
| `test expression` | Evaluate string, numeric, file and time predicates. Plan 9 mode bits and console tests return false |
| `touch [-c] [-t time] files ...` | Set modification time in seconds since the Unix epoch |
| `mtime file ...` | Print modification times and names |
| `fsize file ...` | Print file lengths, reporting zero for directories |
| `cal [month] [year]` | Print a month or year with the 1752 calendar change |
| `date [-un] [seconds]` | Print a local time, GMT time, or Unix timestamp. With no explicit `timezone` file, Windows uses the system time zone and daylight rules for the requested year |
| `calendar [-yd] [-p days] [file ...]` | Select reminders for today, tomorrow, and the next working day over weekends |
| `units [-v] [file]` | Convert dimensional expressions with the embedded units database or a custom file |
| `plot [options] [files ...]` | Render plot(7) with Unicode labels. Enter resumes a paused graphical plot. Headless output streams a compressed image at each pause and at EOF. Use -s to read one local plot stream from the namespace socket named plot |
| `graph [options]` | Generate plot instructions from data, including overlays and logarithmic scales |
| `hoc [file ...] [-e expression]` | Evaluate floating point expressions, functions and control flow |
| `dc [file]` | Run a reverse Polish desk calculator with decimal scales, registers and macros |
| `bc [-cls] [file ...]` | Compile arithmetic expressions, loops and functions to dc or execute them with the math library |
| `map projection [parameters] [-f features ...] [options]` | Select map feature files using MAPDIR and optionally send the selected arguments to MAPPROG |
| `mapdemo` | Show 40 labeled projections for five seconds each, or emit the sequence as compressed Plan 9 images offscreen. Uses `world` and `world.x` in `MAPDIR` when available, otherwise displays projection grids |
| `mapd projection [parameters] [options]` | Generate plot instructions from map files or tracks |
| `route [-it] lat lon lat lon` | Suggest map orientation or emit a great-circle track |
| `lpsend address` and `lpdsend [options] host [file]` | Submit jobs to Plan 9 and BSD line-printer services |
| `lpdaemon` | Receive a single Plan 9 or BSD line-printer connection on standard input and output for a local generic queue |
| `LOCK lockfile host pid` and `UNLOCK directory` | Reserve and release an lp queue with an exclusive owner record |
| `lp [-d printer] [-p processor] [-Qqk] [files ...]` | Submit, inspect and cancel local print jobs, or print to a configured output file |
| Image viewing | Enable the graphical backend for page, psv, proof, plot and ico. Use n/p for next/previous, +/- for zoom, drag to pan, f to fit and q then Enter to exit. Image decoders display by default when no conversion flags are supplied. |
| `page [-r] [-p ppi] [files ...]` and `psv` | Render native, PNM, PNG, GIF, BMP, JPEG, ICO, troff, tr2post, text2post, DVI v2 with optional VF virtual fonts, TFM widths and resolution-specific PK bitmaps (e.g. cmr10.300pk) from TEXFONTS and simple unencrypted PDF inputs as an ordered stream of Plan 9 images. In a graphical window use button 2 for image operations, button 3 for pages or a number and Enter to jump. After selecting zoom in, drag with button 2. Zerox opens a copy in another window |
| `proof [-dt] [-F fontdir] [-M map] [-m mag] [-/ views] [-x offset] [-y offset] [file]` | Render troff pages with vector graphics and Plan 9 bitmap fonts. Use -F for the font directory and -M for a different map filename. Input can remain open during preview. The pinned implementation accepts -t with its timer disabled. In a window, type a page number, m.7, x1, y1 or /2 and press Enter. Button 1 pans and button 3 opens the menu |
| `postreverse [-r] [-o pages] [-n forms] [file]` | Select and reverse PostScript sheets while preserving logical form order |
| `hardcopy`, `printfont` and `psencoding` | Generate PostScript hardcopy programs or font specimens and select the default encoding |
| `laserbar [options] code` | Generate Code 39 barcode PostScript |
| `ibmfont`, `macfont` | Convert IBM and Macintosh Type 1 font blocks to ASCII PostScript |
| `text2post [options] [files ...]` | Format UTF-8 text as PostScript, with Unicode font switching, tabs and page ranges |
| `tr2post [options] [files ...]` | Convert UTF device troff output into PostScript |
| `psdownload [options] [files ...]` and `psfonts` | Embed fonts named in PostScript document comments |
| `grap [-l] [files ...]` | Convert .G1 graphs into pic diagrams with named coordinate systems and independent series |
| `pic [files ...]` and `svgpic [files ...]` | Render .PS diagrams for troff or SVG |
| `scat [directory]` | Look up planets, query optional .scat catalogs, and display sky charts or write them as Plan 9 images |
| `astro [-adjklmopst] [-c n] [-C period] [-e object object]` | Calculate positions, distances, and daily astronomical events |
| `src [-n] [-s symbol] executable ...` | Find script paths or source lines from embedded ELF DWARF. Print with -n or open through B |
| `core [directory or file ...]` | List ELF core file summaries in descending time order. Defaults to COREDIR or the current directory |
| `primes starting [ending]` | Print the next prime or all primes in an inclusive interval |
| `seq [-w] [-f format] [first [incr]] last` | Print a sequence of floating point values |
| `ascii [-8] [-xod or -b base] [-nct] [text ...]` | Print character tables or convert byte values and text |
| `unicode [-nt] arg ...` | Convert characters, hexadecimal rune values and ranges |
| `unutf` | Print one hexadecimal value per rune on standard input |
| `strings [file ...]` | Extract printable runs of at least six runes with byte offsets |
| `namespace` | Print the service directory, creating a private display namespace when needed |
| `plumb` | Send framed messages to the plumber over 9P |
| `plumber -f` | Route messages over 9P to open ports using the installed rules or a file selected by `-p` |
| `news` | Read or list bulletins and track the last visit in `$HOME/lib/newstime` |
| `tref` | Resolve troff reference labels and report missing definitions |
| `ppm`, `toppm` | Convert between Plan 9 images and portable bitmaps, greymaps and pixmaps |
| `png`, `topng` | Read non-interlaced PNG files and encode PNG images with alpha, optional gamma and comments |
| `rio [-s] [-grey] [-font name] [-term program] [-virtuals n] [exit or restart]` | Use mouse menus to manage all screens of a local X11 display or the Windows desktop and switch virtual desktops, based on David Hogan’s 9wm and Russ Cox’s rio (see LICENSE.rio) |
| `winwatch [-ns] [-e regexp] [-f font] [-W geometry]` | List live X11 or Windows applications by instance or title and right-click to raise a client |
| `xshove [-s screen] [window rectangle]` | List local X11 or Windows applications and adjust matching windows by ID, class or instance. Windows uses outer window bounds. With `-s`, screen 0 is primary and coordinates are relative to the selected display. Without it, coordinates span the desktop |
| `snarfer [-v]` | Keep local X11 clipboard text available after the selection owner exits, copy XQuartz selections to the macOS pasteboard, or request delayed Unicode clipboard text on Windows. The -v flag prints each new value |
| `win [-d] [-n name] [command ...]` | Run a shell or command on a PTY in a new Acme window. Windows uses ConPTY when available |
| `9term [-aclsw] [-W size] [-f font] [command ...]` | Open an X11, AppKit or Win32 terminal for a command or the default shell. Use -l for a login shell (on Windows, configure SHELL with a shell accepting -i -l). Use -w for the rio font and layout. rio -s starts 9term with automatic scrolling. In cooked mode (-c), Escape toggles hold and arrow keys edit and scroll. Click in previous output to edit the transcript locally. Click at the end to resume typing input for the child. Ctrl-A and Ctrl-E move to the start and end of the input line. Ctrl-U erases back to the line start and Ctrl-W erases a word. Erase keys stop at the first visible character. Home and End stop at the last typed line when it lies between the current view and the corresponding end of the transcript. Ctrl-F or Insert completes filenames. The mouse wheel scrolls one line by default. Set `mousescrollsize` to a line count or a percentage such as `50%` for half a page. Hold the middle button for cut, paste, snarf, plumb, look, send, scroll and cook |
| `paint [file]` | Edit a native image in a native window. Drag with left or middle to paint, right to pan. Use 0–9 for brushes, f for fill, u for undo, + and - for zoom, r and w then Enter for files, < and > for rc input and output, &#124; for an rc filter and q then Enter to exit. To export, type `> topng > paint_drawing.png` in the purple Cmd box and press Enter. Escape clears the text, then dismisses an empty box |
| `ico [-dm] [-W size] [file]`, `toico [files ...]` | Extract Windows icons or masks (-m) or build an indexed icon collection. With graphics enabled, right-click for write image or write mask and right-click a thumbnail to save it. Scroll to view more icons |
| `jpegdump [-t] file` | Inspect JPEG markers, components, comments and scan lengths. Use -t to print quantization and Huffman tables. |
| `jpg [-39cdefFJkrtvy] [files ...]` | Decode sequential and progressive JPEG pictures, paired fields and concatenated field movies, with YCbCr or RGB dithering. Use -F for streaming field pairs. Space pauses or resumes playback and n advances one frame while paused |
| `yuv` | Convert 8-bit or 10-bit PAL and NTSC Abekas frames |
| `bmp` | Convert Windows bitmaps with indexed, RGB, bitfield or run-length encoding |
| `gif`, `togif` | Play animated GIFs in a native window, convert the first frame and write multi-frame GIFs with transparency |
| `mk` | Evaluate mkfiles with includes, variables, virtual targets, pattern rules and `-n` dry runs. Recipes use sh on Unix and the bundled rc on Windows. |
| `dist/addsrclinks` | Add links to local PLAN9 source paths in manual HTML |
| `dist/fixurls`, `unix/fixurls` | Rewrite manual links in place using the reference list of omitted pages |
| `mk2make`, `make2mk` | Translate variable references, includes and Make append assignments using the bundled sed |
| `9ar`, `9c`, `9l` | Invoke the native archiver, compiler and linker with Plan 9 options |
| `acmeevent` | Decode Acme event streams including expansions and chorded arguments |
| `B`, `E` | Open paths at an optional line through the original sam pipe, the graphical sam socket or plumber. E waits for the first file to change. |
| `bundle` | Generate a self-extracting shell archive of text files |
| `sam -d`, `ssam` | Apply addressed edits, substitutions, loops and undo across text buffers. Run explicit shell commands and selection filters with bundled rc |
| `sam` | Resizable file and command panes. Graphical by default on Windows. Escape switches between commands and body editing. End multiline text with a period on its own line. Ctrl-G cancels pending input. In the body, Ctrl-A/C/X/V select, copy, cut and paste. Ctrl-Z undoes, Ctrl-Y redoes and Ctrl-S saves. If another program changed the file, saving warns first. Save again to confirm that revision. Hold the middle button for editing or the right button to manage files |
| `samsave` | Save recovered editor text with a prompt or `-f` |
| `web`, `osxvers` | Launch a browser for links or local files and report the macOS compiler flag |
| `macargv` | Print file and URL arguments received through AppKit on macOS |
| `macedit`, `vwhois` | Send editor requests and sender notifications via the plumber |
| `dhcpleases` | Show active leases from local `$PLAN9/ndb/dhcp` binding files |
| `dnsquery [-x service]` | Send interactive queries to a 9P DNS service in the current namespace |
| `ndbquery`, `ndbipquery` | Look up local network attributes and inherited subnet settings |
| `ndbmkdb`, `ndbmkhash` | Convert host lists to network database records and build attribute indexes |
| `ndbmkhosts` | Generate domain, equivalence, and host listings in `/lib/ndb` |
| `acme [-ar] [-l session] [-c columns] [-W size] [-f font] [-F alternate] [files ...]` | [Edit files in stacked windows and resizable columns](#acme). Serve window files over 9P when a namespace is available. |
| `adict` | Browse installed dictionaries in Acme windows |
| `netkey` | Read a password and decimal challenges from the controlling terminal, print legacy Plan 9 responses to stdout and quit on an empty challenge. Refuses to run with `service=cpu` |
| `readcons`, `auxclog` | Prompt on the controlling terminal and append timestamped console records |
| `devdraw` | Serve the window system protocol on standard I/O offscreen or in a native window |
| `Getdir` | Refresh an Acme directory listing and reset the selection |
| `quote1`, `quote2` | Find previous commands in the current window and rerun the latest match with rc |
| `idiff` | Interactively merge two files with diff and rc |
| `dial [-e] addr` | Connect standard input and output to a TCP or Unix socket |
| `9pfuse` | Serve a Linux FUSE mount in the foreground. Use a dash for the mount point to exchange FUSE frames on standard I/O |
| `mount`, `unmount`, `vmount` | Choose Linux 9P, FUSE or read-only NFS mounting tools. Native mount privileges may be needed |
| `dial [-e] address` | Relay standard input and output over TCP, UDP or a Unix socket. A `unix!` path can also name an existing read/write file. With `-e`, keep reading after the input ends |
| `listen1 [-v] address cmd [args...]` | Run one child per TCP or Unix connection with all three standard streams connected to the caller. Use `-v` to log calls on the listener’s stdout |
| `sftpcache [-D] system` | Share a persistent batch session via `$NAMESPACE/system.sftp`. Requires an external sftp that prints the legacy `sftp> ` prompt after each command. Modern OpenSSH generally omits this prompt. |
| `vmount0 [-v] [-h hexhandle] address mountpoint` | Mount a read-only NFSv3 export by file handle on Linux, OpenBSD, FreeBSD or NetBSD. Use an IPv4 host or `udp!host!port` or `tcp!host!port` (default UDP port 2049). Requires mount privileges. Kernel mounts remain untested |
| `mnihongo` | Embed Japanese bitmap glyphs as PostScript masks in ditroff streams |
| `db [-q] [file]` | Read-only file and expression display. Read an ELF load address with `0x1000?8b`, print an expression with `1+2*3=D` or quit with `$q`. Other files use byte offsets. |
| `stack [pid or name or core] [arguments ...]` | Request a stack trace from an installed Plan 9 `db`. Defaults to `core` |
| `ps`, `psu` | Show process status using host ps or Windows tasklist |
| `kill`, `slay`, `start`, `stop` | Print proposed signal commands for matching user processes |
| `hist`, `yesterday` | List file versions and locate, compare or restore dated dumps |
| `pbd` | Print the current directory basename |
| `wintext` | Read an Acme body, 9term stream or tmux pane |
| `label`, `awd` | Set the terminal title to a label or the current directory and host |
| `ramfs [-Dips] [-S service] [-m mountpoint]` | Serve an in-memory 9P2000 filesystem over standard I/O or a namespace socket |
| `venti/venti [-rsdw] [-a address] [-B blockbytes] [-C databytes] [-I indexbytes] [-c config]` | Read and append blocks in Venti arena partitions |
| `venti/fmtarenas [-4Z] [-a arenasize] [-b blocksize] name file` | Format an existing regular file as a Venti partition |
| `9 awk -f $PLAN9/lib/mirror-log.awk mirror.txt` | Render a Venti mirror log as an HTML status report. |
| `venti/reseal [-f] [-b size] [-s ms] partition name ...` | Verify and rewrite the trailers of selected sealed arenas. The `-f` flag accepts a mismatched score and writes a new one. |
| `venti/cmparenas [-b size] [-s ms] [-v] left right [name ...]` | Compare named arenas and print differing rows in hex. With no names, the reference normally checks only the partition tables. |
| `venti/printmap [-B size] config` | List the configured bucket and arena address ranges. |
| `venti/printarenas [-B size] config [arena ...]` | List directory entries in physical storage order. |
| `venti/printindex [-B size] config [section ...]` | List stored entries in bucket order, including address, score, type and length. |
| `venti/printarena [-o offset] file [offset]` | Inspect and verify raw or Whack-compressed arena clumps |
| `venti/wrarena [-v] [-h host] [-M limit] [-o offset] file [clumpoffset]` | Replay verified clumps from a raw arena or a partition |
| `venti/buildindex [-b] [-i section] config` | Populate index buckets and Bloom data from arena directories |
| `venti/checkindex config [tmp]` | Compare index and Bloom data against offline arenas |
| `venti/syncindex [-v] config` | Update changed buckets and refresh the Bloom filter |
| `venti/fmtisect [-1Z] [-b size] name file` | Initialize a Venti index section |
| `venti/fmtindex [-a] config` | Write index and arena range tables or extend an existing map |
| `venti/fmtbloom [-n blocks] [-N hashes] [-s size] file` | Initialize a Bloom filter with a block count or hash count |
| `venti/mirrorarenas [-Fv] source destination [ranges]` | Mirror selected arenas between matching regular-file partitions |
| `venti/readifile file` | Print the original bytes of a small configuration file or the embedded configuration of a Venti volume. |
| `venti/conf [-w] image [config]` | Read or replace the configuration stored in a partition |
| `venti/fixarenas [-fv] [-a arenasize] [-b blocksize] file [ranges]` | Inspect or rebuild partition maps, clump directories and counters |
| `venti/checkarenas [-afv] file [arena ...]` | Check the clump log, reverse directory, block scores and totals |
| `venti/findscore [-v] file score` | Locate a block score in arena directories |
| `venti/clumpstats config` | Count clumps by length and Venti type |
| `venti/printarenapart`, `venti/rdarena`, `venti/verifyarena` | Inspect Venti partitions, stream arenas and verify sealed arena scores |
| `venti/devnull [-v] [-a address]`, `venti/ro [-v] [-a address] [-h upstream]` | Discard writes or expose a read-only Venti proxy |
| `venti/dump`, `venti/readlist`, `venti/copy` | Inspect a score tree, check block lists or copy trees between stores |
| `venti/randtest [-PrwV] [-h host] [-b blocksize] [-n totalbytes] [-M maxblocks] [-m workers] [-p randpct] [-s seed]` | Write repeatable blocks and check the data on readback |
| `venti/read`, `venti/write`, `venti/sync` | Fetch, store and sync Venti blocks |
| `fossil/fossil [-Dit] [-c command] [-f image]` | Edit local Fossil images and serve trees over 9P |
| `fossil/flchk [-fv] [-c cacheblocks] [-h host] image` | Check epochs, labels, references and directories, reporting unreachable blocks |
| `fossil/conf [-w] image [config]` | Read or replace the Fossil configuration sector |
| `fossil/flfmt [-y] [-b blocksize] [-l label] [-h host] [-v score | -i iso offset] image` | Format a pre-sized regular file as a new Fossil filesystem |
| `fossil/last image` | Print the last archived VAC score |
| `fossil/view [-a] image-or-vac-score` | Browse Fossil and VAC blocks, labels and metadata |
| `vnfs [-LLRTVr] [-a address] [-b blocksize] [-c blocks] config` | Serve a snapshot namespace of Venti backups and local images over loopback NFSv3 |
| `disknfs [-LLRTr] image [udp!host!port]` | Serve a local ext2, FFS (UFS1 or UFS2 in either byte order) or HFS+ image over read-only NFSv3 |
| `vbackup [-DfiVnv] [-w workers] [-m name] [-M mountpoint] [-s seconds] disk [score]` | Back up an ext2, FFS (UFS1 or UFS2 in either byte order) or HFS+ image to Venti and print its mount record |
| `vcat [-z] score` | Restore an image to stdout, leaving free blocks sparse in regular files unless given `-z` |
| `vacfs [-dipVs] [-S service] [-h host] archive` | Browse a VAC archive through a read-only 9P service |
| `vac [-Vmqsv] [-a archive] [-b size] [-d archive] [-e pattern] [-x rules] [-f scorefile] [-h host] [-i name] [file ...]` | Store files, directories or stdin in a VAC archive |
| `unvac [-TVcdstv] [-h host] archive [file ...]` | List or restore files from a VAC score or score file |
| `venti/writefile`, `venti/readfile` | Store stdin as a Venti file and retrieve it by its `file:` score |
| `venti/root`, `venti/mkroot` | Inspect and create Venti root records |
| `mntgen [-D] -s service` | Serve temporary, read-only mount point directories while clients hold their fids |
| `srv [-Dn] address [service]`, `9fs system` | Post a dialed 9P service in the namespace |
| `import [-dfx] [-n namespace] [-p program] [-s service] host` | Import or export a namespace service through SSH |
| `9import -A [-d] [-s service] system tree` | Import a clear, unauthenticated exportfs tree to the local namespace |
| `9pserve [-lnuv] [-c address] [-M msize] address` | Share one upstream 9P stream over a Unix or TCP socket |
| `Netfiles [-9D]` | Listen on the plumber’s `netfileedit` port for `/n/service/path`, open files and directories in Acme, follow relative paths, and Get or Put files over 9P or SFTP. Put uses the current tag name and creates missing files in existing directories |
| `netfileget [-d] system path`, `netfileput system path`, `netfilestat system path` | Read, list, create, replace or classify paths. If no local 9P service answers, try a posted SFTP cache, then run the external `sftp` batch client directly. Start `sftpcache` explicitly for persistent sessions with compatible clients. |
| `9p [-n] [-D] [-a address] [-A aname] command path` | Access a 9P2000 service |
| `sleep [seconds]` | Wait for an integer number of seconds |
| `time command [arg ...]` | Report child CPU and elapsed time on standard error |

### Acme

On Windows, opening `acme.exe` starts the graphical editor even without a 9P
namespace. With no arguments, Acme opens the current directory in the
right column. Pass files or directories on the command line, `-c` for
the initial column count, `-W 900x600` for the window size and `-r` to
reverse the left and right scrollbar buttons. Use `-a` for
automatic indentation. Enter inserts LF. Control characters such as
Ctrl-C and Delete insert their bytes as in plan9port.

- **Layout.** Middle-click `Newcol` to split the editor or `New` to stack
  another file in a column. Middle-click `Sort` to order that column
  by file name. Middle-click `Zerox` for a second view of the same file.
  Views share edits and undo history, with independent selections and
  scroll positions. Drag the square on a column or file tag to
  resize it. The box cursor tracks the drag. The layout changes on release.
  Press another mouse button to cancel. Drag a file square across columns
  to move the file. Middle-click `Delcol` to close that column and its
  windows. Check any modified-file warnings in `+Errors` before repeating
  the command. An open event, address or data client can prevent closure.
  Left-click a file square to grow the window. Middle-click to leave
  only the other tags visible or right-click to fill the column.
  Left-click the square again to bring back the other windows.
  Hold the left or right button on the scrollbar to scroll up or down
  repeatedly. The distance from the top sets the step. Drag with the
  middle button for absolute positioning. The mouse wheel scrolls the
  pane under the pointer one line at a time.
  Set `mousescrollsize` to a line count or a percentage such as `50%`
  for half the visible lines. Over a file tag, wheel up to collapse the
  tag to one line or down to expand it.
- **Tags.** Click anywhere in a row, column or file tag to edit it.
  Each tag and body retains its own cursor or selection. Edit the path
  directly in the file tag. Acme updates the commands before the vertical
  bar as the file changes. Keep custom commands after the bar.
  File tags wrap. Row and column tags scroll horizontally.
  Typing follows the pointer. Use `acme -b` for click-to-focus.
  Drag to select text, then type to replace it or middle-click a selected
  command. In a file tag or body, drag with the middle button to select
  a command in red. Release to use it or press the right button while
  dragging to cancel. To pass a body or tag selection as an argument, hold
  the middle button on the command, click the left button and release
  both. The selection may come from another file. A local
  middle-button release can run a command immediately, so check the
  selected text first. A 9P event reader can delegate a completed button 2 gesture back
  to Acme once if the command text still matches.
  Tab and Enter insert a tab and a line break in the tag.
  The blue square marks a modified file. Acme adds `Undo`, `Redo` and
  `Put` to the tag when available. A discard warning appears in `+Errors`.
  Repeat the command to discard the edits, or use `Put` to save first.
- **Files.** Middle-click `Put` or `Get` to save or reload.
  Right-click a directory entry to open it. Right-click also accepts
  sam addresses such as `file.zig:42` or
  `file.zig:#5,#8`. Select and middle-click `New one two` to open both
  names relative to the source file’s directory. Use `Put` to create
  missing files on disk. If the file has changed on disk, review the
  warning in `+Errors` before repeating Put. Reading a file removes NUL
  bytes and replaces invalid UTF-8. Put writes the converted text.
  Interactive `Get` clears the buffer if the file is missing. Use `Undo`
  to recover the previous text before closing the window.
- **Text.** Double-click a word, a line boundary or inside paired brackets
  to select text. Right-click a word to look it up or drag with the right
  button to look up a phrase highlighted in green. Hold Shift to search
  backwards. Acme places the pointer on the match so you can right-click
  again without moving the mouse. Click another button during the drag
  to cancel the lookup.
  To cut, drag across the text with the left button and click the middle
  button before releasing the left one. To paste, hold the left button
  at the insertion point and click the right button. While holding the left button in the body, repeating the same
  chord has no effect. Switching from cut to paste or back undoes the
  preceding chord. Ctrl-A and Ctrl-E go to the beginning and end of the line.
  Ctrl-W erases a word and Ctrl-U erases to the start of the line.
  Ctrl-F or Insert completes a path. Up and Down scroll a third of a page.
- **Selected commands.** Select and middle-click `Tab 8` to set a view's
  tab width or `Indent on` to enable autoindent. Uppercase `ON` and
  `OFF` apply to all windows. `ID` prints the window path in `+Errors`.
  `Send` appends the selection or clipboard to the current file and adds
  a final newline if needed. Use `Incl dir` to add a directory for
  right-click lookups of angle-bracket names such as `<stdio.h>`.
- **Look and Edit.** Look searches forward for literal text and wraps.
  Middle-click `Look` to find the next occurrence of the current selection.
  Select and middle-click a sam command such as `Edit ,s/old/new/g`
  to apply it as one undoable change. Use `Edit 1,3|sort` to
  replace just the first three lines. During an Edit filter that replaces
  text, the window’s `editout` file accepts up to 4 MiB of additional
  text. A successful filter inserts it before the command’s output.
  `Edit B one two` opens named files relative to the current window.
  `Edit D one two` closes their windows. Use `Edit B <command` or
  `Edit D <command` to read a list of names from a local command.
  `Edit f` reports the name and status. Use `Edit f newname` to rename
  a file and `Edit b name` to switch files. `Edit u2` undoes two changes
  and `Edit u-2` redoes them. `Edit e file` loads a file, `Edit 2r file`
  replaces line two with its contents and `Edit 2w copy` writes just line
  two to the named file, overwriting its contents if it exists.
  Grouped reads, writes, filters and text replacements run in order. Addresses refer to the
  original text. Undo reverses the buffer changes across matching windows.
  Files already written to disk keep their new contents.
  Run `python3 tests/acme-edit.py zig-out` and
  `python3 tests/acme-edit.py "$PLAN9" --reference` to check both editors
  on private X11 displays with temporary files.
- **Run.** Select a command and its arguments in the body and middle-click to run it directly. Output appears
  in `+Errors`. Window commands get `winid` and `samfile`. An argument chord also sets `acmeaddr`.
  Prefix a command with `>` to send the selection, `<` to replace the
  selection with command output, or `|` for both. For example, `|sort`
  sorts the selected lines. Direct `|` and `<` filters cut the selection and
  insert output as it arrives. A failed command can leave partial or empty
  output. Use `Undo` to restore the original selection. Editing the file
  during the filter redirects later output to `+Errors`.
- **Sessions.** Middle-click `Dump` to replace `$HOME/acme.dump`, or
  execute `Dump session` to choose a path. POSIX hangup also saves the
  default dump. Reload with `acme -l session`. The editor reloads clean files
  from disk and keeps unsaved text in the session. Save a restored dirty
  file under a new name to avoid overwriting a newer version on disk.
  Active event clients can include command records using the 9P dump
  and dumpdir controls. **Only load trusted sessions.** Both `acme -l`
  and the graphical `Load` command run saved commands, including `win`,
  in their saved directories.
- **Fonts.** Set the main and alternate fonts with `-f` and `-F`. Middle-click
  `Font` to switch the current file between them. To choose another
  font for one window, write `font /mnt/font/Fixed/24/font` to its
  `ctl` file. `font fix` and `font var` return to the configured pair.

### Acme Mail

Start `upas/fs -S mail -f /path/to/mbox` in one terminal. Run Acme and
`9 Mail` in the same namespace. Start the plumber first for showmail,
seemail and sendmail notifications. The `-s` option to upas/fs posts
the service as `upasfs`. Use `9 Mail -n upasfs` to read that service.

An existing name opens a shared mailbox. For another mbox in the same
directory, use `9 Mail stored archive` to open `stored` under the alias
`archive`. Mail releases aliases it creates when it exits. Runtime opens
accept only regular, single-link files beside the configured mailbox.
Use `upas/fs -n -S mail` to start with no default mailbox and open files
from `$HOME/mail`.

Button 3 opens the selected message rows. Use button 2 on Reply or
Reply all to start a draft. Q quotes the selected text and appends
subsequent quotes to the same draft. Save archives a copy in a sibling
mbox. Write requires an existing mbox. Delmesg marks messages for
deletion, UnDelmesg clears a mark and Put commits the marked deletions.
Use Get to refresh the list after outside changes.

Post and the nedmail reply and forward commands require an absolute path to a local delivery helper in
`PLAN9_MAIL_MARSHAL`. Without a helper, no mail is sent. The `-o` option
to Mail appends a copy to an existing outgoing file after the helper
succeeds. To format a draft offline, use `upas/marshal -o draft`.

### Windows rio

Run `zig-out\bin\rio.exe -virtuals 2` to manage windows on the current
desktop. Rio places a gray background behind applications and gives ordinary
top-level windows a colored border. It finds windows that were open before
startup and windows started by other programs. Explorer and the taskbar stay
running. Rio recognizes resizable windows and taskbar applications even when
they draw their own title bars. When Windows provides visible frame bounds,
Rio places its border against those edges, excluding invisible resize margins.
For a maximized application, the border fits inside the monitor's work area. Exiting Rio normally restores its original
maximized state and its earlier Restore Down size. Minimized windows are
picked up when restored. Shell surfaces, tool windows, ordinary owned
popups and windows at higher privilege levels may be skipped.
The background covers each monitor’s work area, leaving taskbars
and gaps between displays clear. Menus stay on the monitor where you
clicked. Tiling arranges windows independently on each monitor. Use `-grey`
for the original staggered black and white dot pattern.
With `rio -debug`, changing focus prints the window class, style flags, owner
status and whether Rio manages the window. New logs the rectangle and child
process ID. If the child exits before Rio finds its window, Rio reports
the exit code. Window titles are omitted.

Hold the right mouse button on the background and release over a menu item.
A plain right-click in 9term text leaves the terminal unobscured.
Choose **New**, then drag with the right button from one corner of the desired
window to the other. This opens `9term` running interactive `rc` with a `% ` prompt.
The rectangle needs at least 100×50 pixels inside the frame. Keep `9.exe`
beside `rio.exe`. If the default font tree under `PLAN9` is missing, 9term
tries the local installation and then the built-in Lucida font. An explicit
`font` setting still needs to point to a usable font.

Press Escape in 9term to hold typed input. Press it again to release the input. The active frame turns dark
blue. Press Escape again to send complete lines and resume normal input.
The `-term` option sets a different command line.

For **Move**, press the right button inside the window and keep it held
while dragging to the new location. For **Reshape**, click and release
the right button on the same window, then draw its new rectangle with a
second right-button drag. The sweep can start over a different window.
Pressing another button cancels it. **Hide** and **Delete** also use a right click to
pick the target. Delete requests a normal application close. The most recently hidden window appears first below Hide.
To move a window to another virtual desktop, hide it, switch desktops and
choose its title from the right-button menu.
The menu remembers your last selection. Drag a border with the right button
to move the window, or with the left or middle button to resize it.
A [red four-pixel outline](docs/rio-moving.png) previews the new bounds until release.
On Windows, start `rio -live` to resize the application as you drag a border.
Press another mouse button during a Windows border drag to cancel it.
While Windows rio is running, Alt+Tab raises and focuses the bottom visible
managed window on the current desktop. Shift+Alt+Tab lowers the top window
without transferring focus. Exiting rio restores the Windows shortcut.
With multiple desktops, hold the middle button on the background to select
one, or use the scroll wheel. Scrolling stops at the first and last desktop.
When you return, rio restores focus to the last active window if it is still
visible there.

![Windows rio under Wine with two mouse-drawn rc terminals and the right-button menu](docs/rio-wine.png)

Run `zig-out\bin\rio.exe exit` in a second shell for a clean exit. Rio restores
the original decorations and geometry and shows windows it hid. Forcibly
ending the process can leave those changes in place. On Windows, `-font` accepts a
local PCF or PCF.gz file for the menu. The default uses bundled Lucida.
The X11 stipple option has no effect on Windows.

`cat`, `wc`, `strings`, `md5sum` and `sha1sum` read standard input when given no files. File opens
use native host paths. The two path manipulation commands always interpret
slashes using Plan 9 conventions. Diagnostics and exit codes can differ from
upstream. Upstream `fsize`, `route`, `scat` and `mapd` return 1 even on success, and this port preserves that status.
Windows uses inherited permissions and does not enforce `mkdir -m` mode bits.
See [the source inventory](PORTING.md) for the full remaining scope.

## 9P services

The archive servers are available under `bin/fs/` and `mkfs` and `mkext`
under `bin/disk/`. The launcher also recognizes these paths, for example
`9 disk/mkfs -a -s ./tree proto` and `9 fs/tarfs -i archive.tar`.

`plan9.fossil` reads and writes headers, superblocks, block labels and
local directory entries. `fossil/flfmt` overwrites filesystem data, preserving
the first 128 KiB including the configuration. It requires `-y` to replace
a recognized Fossil filesystem. Use a disposable image when testing.
With `-v`, the formatter loads a VAC root from Venti before writing
the disk. Choose a block size at least as large as the archive block size.
The restored image continues to use Venti for its file contents.
For a hybrid installation image, use `fossil/flfmt -i iso offset image`.
The offset is the byte position of the target partition in a Plan 9
ISO 9660 image. The target must already contain the corresponding ISO
file data. Choose a Fossil block size matching the file alignment, such
as `-b 2048`. Leave room before the files for Fossil metadata and enough
free space for an active copy. The formatter preserves the original
extents in the first snapshot and keeps them reserved after cleanup.
It stages a full replacement alongside the target. Imported files must
total less than 256 MiB and have distinct, block-aligned extents.

`fossil/conf -w` reads from stdin or a named file. It replaces the 1 KiB
configuration sector in place without creating a backup.
`fossil/flchk` runs read-only. Pass `-v` to print directory names and
`-f` to skip fetching Venti blocks. The checker stops on invalid block
links, and directory checks require accessible metadata.

Use `9 fossil/view image` or `9 fossil/view vac:score` to inspect the
block tree. Set `venti` for Venti-backed data and add `-a` to include
inactive entries. In a graphical session, right-click a box to expand
or collapse a branch, drag with button 1 to pan and use button 2 to
exit. With no graphical backend selected the command prints the tree.
The viewer limits the tree to 100,000 nodes and 128 levels.

Run `9 fossil/fossil -t` for a console on standard input and output.
Use `fsys main config image` then `open -V`, or supply startup commands
with `-c`. The console supports `stat`, `df`, `epoch`, `sync`, `check`,
`vac`, edits, snapshots and `close`. Use `help` to list commands and
`exit` to quit. Console arguments are split on whitespace. To switch
to another image, use `close` and `unconfig` before configuring it.

Use `label address` to show a local data block’s type, state, opening
and closing epochs and tag. Use `block address offset [count]` to print
its bytes in hexadecimal. The count defaults to the remaining bytes
in the block. Both commands accept decimal and `0x` arguments and
support inspection only.

Run `srv store` in the console after opening an image, or pass
`-c 'srv store'` with the startup commands, to serve the open filesystem
while using the console. The service holds the image lock and serializes
console commands with 9P requests and scheduled snapshots. Use `close`
to stop the service and return to the prompt, or `quit` to stop both.
On a writable service, `halt` waits for any current transaction and
pauses 9P requests and scheduled snapshots. Run `check` to inspect the
filesystem while it is paused. Use `unhalt` to resume pending requests.
Exiting the console while halted releases the lock and stops the service.
Without a service, each console command takes its own image lock.

For offline edits, open a local image with `fsys main open -V` and use
`create path uid gid perm`, `remove path ...` or
`wstat path name uid gid mode length` in subsequent `-c` commands.
Use `d755` for a directory, `644` for a regular file, and `-` for
unchanged fields in `wstat`. The commands are staged together. The writer
takes an exclusive lock on a regular file, retains unchanged file data blocks,
writes changed data and new directories in free space and syncs labels
before publishing the root source. It then frees superseded blocks. Interrupted updates may leave unreachable blocks.
Use a backup and check with `fossil/flchk` after an interruption.

Use `snap [-s source] [-d destination]` to keep a read-only copy of a
directory. This publishes any preceding edits and starts a new epoch.
The source defaults to `/active`. The default destination is
`/snapshot/YYYY/MMDD/hhmm`, with numbered suffixes as needed.
Each new epoch needs space for a full copy of the active tree.
Older epochs remain on disk. Use `snapclean minutes` to expire snapshots
under `/snapshot`. Cleanup respects the oldest retained snapshot, including
those outside `/snapshot`, and releases closed blocks below the new low
epoch. Omitting the age preserves all snapshots.

Use `fsys main venti address` to select the Venti server before opening
a configured image or to change it during service. Omit the address
to reconnect to the current server. If the replacement connection fails,
Fossil keeps the previous session. Make sure the replacement contains
the blocks referenced by the image. Opening with `-V` disables redialing.

With a Venti server configured, `snap -a` defaults to `/archive/YYYY/MMDD`,
publishes a Fossil VAC root synchronously and updates `fossil/last` after
the Venti sync. Earlier archive scores are linked from the new root.
A failed upload leaves the local snapshot in place. Archive data remains
local too and continues to use space on the image.

Writes require local data without shared or remotely backed blocks. Allow free
space for modified data, directories and pointer trees and keep file
contents under 512 MiB total, including snapshots. The editor accepts standard files and directories,
including append and exclusive flags. It reserves 2048 additional entries
per session.

Configure a writable service with `snaptime -s minutes -a hhmm -t age`.
`-s` sets the temporary snapshot interval, `-a` sets the daily Venti
archive time in local time, and `-t` sets the snapshot retention age in
minutes. All three default to `none`. Omit options to display the schedule.
The scheduler checks for missing daily archives at startup and serializes
snapshot work with 9P requests. Keep space for the snapshots and additional
entries in the in-memory directory tree.

For a local read-only Fossil service, start the foreground server with
`9 fossil/fossil -c 'fsys main config image' -c 'fsys main open -rV' -c 'srv store'`.
Use `-i` in place of the `srv` command to serve standard I/O. In a
configuration read by `-f`, `*` stands for the image path. Omit `-V` to
read remote blocks from the configured Venti server. The default attach
selects `main/active`. Use `9 9p -A main ls store/` to list the entire
volume. Instead of `srv`, use `-c 'fsys main check'` to check the image
or `-c 'fsys main vac /active'` to export that tree to Venti and print a
VAC score. Export leaves the source image unchanged, reuses existing
Venti data scores and stores local file data as needed.
For writable 9P access, omit `-r`. The startup edit restrictions apply.
Writable attaches must name the user running the service. The service
checks file permissions and serializes changes across connections. Each
mutation publishes the updated tree before replying. After a storage failure,
restart and check the image. The server handles one volume without user
authentication. Keep its socket in a private namespace.

`plan9.sunrpc` supplies bounded XDR encoders and decoders, Sun RPC v2
calls and replies, AUTH_SYS records and port mapper entries. Decoded
slices borrow the original packet buffer. `plan9.nfs3.dispatch` handles
read-only NFSv3 and MOUNTv3 calls on a disk filesystem. `disknfs` serves
these over loopback UDP, by default on 127.0.0.1 port 2049. Port 0
chooses an ephemeral port. The startup line reports the root handle and
resolved endpoint. `-LL` restricts requests to the first local source port.
Use only on a trusted host. The server accepts client-supplied user and
group IDs and maps ID zero to the anonymous user or group.

`vnfs` uses the same local transport. Place `mount /path image timestamp`
lines in its configuration file. The image can be an absolute path or
a Venti score. Timestamps accept Unix seconds or `yyyy/mmdd/hhmm`.
The output of `vbackup` is valid input. Simple `allow` and `deny` rules
match the loopback address in order. Mounted images open on first use.
Read `/+refreshconfig` to reload the configuration. Invalid changes leave
the running configuration intact. Handles for unchanged snapshots survive
a reload. Read `/+refreshdisk` to invalidate open disk caches and reload
filesystem metadata.

Mounts can be nested. For example, with images mounted at `/host` and
`/host/usr/local`, `/host/usr` lists both `local` and the other entries
from the first image. The nested image takes precedence at `local`.
Missing intermediate directories are created in the virtual namespace.
Changes to the parent image leave handles for an unchanged nested mount
valid.

`plan9.venti` packs and unpacks Venti roots and directory entries, including
large block sizes and legacy empty files. The module also formats block
data with `extend` and `truncate`, calculates scores and parses score text.
`plan9.venti.Session` dials a TCP or Unix socket and negotiates version
04 or 02. Its `Client` supports ping, sync, read and write, with score
verification for both reads and writes. Use trusted transports only.
`venti/venti` runs in the foreground, reading `venti.conf` by default.
Use `venti/readifile file` to read a configuration of up to 8192 bytes.
For volumes larger than 256 KiB, the reader expects the embedded sector
and stops at its first NUL after the header. Configuration readers and
read-only arena tools such as `venti/rdarena` and `venti/printarenapart`
accept byte ranges like `disk:8k-4104k` or a Plan 9 partition name like
`disk:arenas`. The end of a byte range is exclusive. Named partitions
can also reside in a primary Plan 9 MBR partition.

Use `venti/conf -w image [config]` to replace the 8 KiB configuration
sector at offset 248 KiB in an offline regular file. It reads stdin
when the config path is omitted. `venti/conf image` prints the stored
text. The server, index commands and `clumpstats` also accept such an
image in place of the configuration path.
Specify each regular partition file with an `arenas path` line and choose
a listener with `addr address` or `-a`. Without either it listens on all
IPv4 interfaces on port 17034. Use a private Unix socket or loopback
address for local access. By default the server scans the clump log on startup
to build an in-memory index and verifies each block on read. With
`index` and `isect` lines, the writable server also checks the on-disk
index and optional `bloom` file before listening. By default this check
sorts the clump records in memory. There is no HTTP interface.

Set `mem` or `-C` to cache verified, uncompressed data by score and block
type. Set `bcmem` or `-B` for a disk block cache divided equally among
partitions. Cache sizes are in bytes and accept binary suffixes such as
`64k` or `8M`. Both caches use least-recently-used eviction. They default
to zero and command-line sizes override the configuration.

The default mode accepts blocks up to 56 KiB on regular-file partitions.
Writes are deduplicated by score and block type. The server uses
`plan9.whack.Encoder` for compression when it reduces the stored size.
`plan9.whack.decode` decodes these blocks before verification.
The server syncs the clump data and reverse directory before publishing
the trailer. When the next clump cannot fit, it seals the full arena
with its checksum and moves on to the next arena. It skips sealed arenas
and stops writing after an I/O failure. By default it syncs configured
index and Bloom updates before acknowledging a write. Use offline
`syncindex` if an interrupted write left these files behind the arena log.
Automatic crash recovery is pending. Use `-r` for read-only access.

With `-w` or a `queuewrites` line, the server acknowledges writes as soon
as they enter a bounded queue. A worker writes the blocks in order. Reads
wait for earlier writes from all sessions. Call `venti/sync` and check its
exit status before relying on a backup. A worker failure causes sync and
subsequent writes to fail. Stopping the server before sync can lose
acknowledged writes.

When index sections are configured, `icmem` or `-I` selects disk-based
lookup and sets the byte limit for cached index entries. Use `-I 0` for
direct bucket reads. Both writable and read-only servers validate the
index on startup in this mode. The check looks up each clump on disk
using one directory block and one index bucket. It verifies the optional
Bloom filter in windows of up to 8 MiB, scanning the index once per
window. This limits memory use at the cost of extra disk reads.
With no index cache setting,
the server retains the full in-memory map and `-r` skips external indexes.

`plan9.ventiIndex` encodes section headers, buckets, index entries and
Bloom filter headers. The index formatters overwrite regular files.
`fmtisect` reserves the first 256 KiB and initializes version 2 by default.
`-1` selects version 1 and clears the section unless given `-Z`.
`fmtbloom` writes from byte zero. `fmtindex` records the mapping from
`index`, `arenas` and `isect` lines in a configuration. It leaves the
individual buckets unpopulated. Use offline files for formatting.

`buildindex` and `syncindex` write only changed buckets. Both update a
configured Bloom filter. With `buildindex -i`, only the named sections
are written and `-b` requests the Bloom update. By default both commands
sort all clump records in memory. Use `buildindex -M size` or
`syncindex -I size` to limit the sort buffer. Each record takes 38 bytes.
If the buffer cannot hold all records, the command counts entries before
writing, then rescans the directories for each batch of whole buckets.
The buffer must fit the largest populated bucket. The counts take two
bytes per index bucket. Allow separate space for the Bloom filter and
I/O buffers. Use `syncindex -B size` to cache disk blocks across arenas.

`checkindex` uses the bounded disk-based check described above. Use
`-B size` to cache index blocks during random lookups. The cache is
split evenly across sections. Use `-Z` to skip buckets that should be
empty. With `-f`, the checker repairs a mismatched Bloom filter after
checking the index. It always opens index sections read-only. The optional
upstream scratch path is unused. All three commands require offline
regular files.

`venti/fmtarenas` overwrites the target file’s arena layout. It preserves
the first 256 KiB. The default is version 5 with 8192-byte blocks. Version
4 clears the arena region unless `-Z` is specified. Use an existing,
pre-sized regular file. Raw devices and symlink targets are rejected.

`plan9.ventiArena` reads version 3 partition maps and version 4 and 5
arena headers and trailers. `venti/fixarenas` scans a standalone arena
or a contiguous partition with intact headers and trailers. It reports
differences by default. Use `-f` to write the reconstructed partition map,
reverse directories and counters to an offline regular file. Ranges select
arena numbers, with `none` limiting repair to the map. The size options
check the recorded geometry. `checkarenas -f` repairs directories and
counters by arena name. Both commands validate the selected logs before
writing and refuse clump corruption, truncation or changes to sealed arenas.
Back up the file first. Use offline `syncindex` after recovering clumps.

`venti/checkarenas` scans complete logs and defaults to read-only mode.
Run it on an idle partition.
`venti/mirrorarenas` overwrites the selected arenas in the destination.
Both partitions must have matching arena names, sizes and versions.
Use `0,2-4` for an inclusive list of indices or omit the range to select
all arenas. It verifies input and copied arenas. `-F` permits replacing
a sealed destination or one containing more data than the source.
`venti/wrarena -h /dev/null` checks clumps without sending them.
`venti/clumpstats` uses the `arenas` lines in a Venti configuration.
`venti/verifyarena` accepts a partition file
with optional arena names or one raw arena on stdin. Use `-v` to see
each result or `-vv` for arena statistics. As in plan9port, the command
reports checksum mismatches and missing names on stderr and continues
with a successful exit status. Check stderr when scripting it. Malformed
records can still return a failing status. Repair and copy operations
continue to reject mismatched checksums by default. The tools accept
regular files and limit the partition table to 16 MiB.

`plan9.serveVenti` serves a stream using a caller-provided store.
`venti/devnull` returns scores and discards all payloads. `venti/ro`
forwards reads and rejects writes. Both commands listen on all IPv4
interfaces by default. Use `-a tcp!127.0.0.1!17034` or `-a unix!path`
to limit access to the local system. These servers accept anonymous
clients and limit blocks to 16 MiB.

`venti/randtest` writes data that persists in the selected store. Use a
disposable store and start with `venti/randtest -n 64k`. The default is
1 GiB in 8 KiB blocks. Use `-M` to cap the number of whole blocks,
`-P` to shuffle their order and `-m` for up to 64 concurrent sessions.
The template follows the Plan 9 generator with seed `-s` and byte range
percentage `-p`. Repeat these settings and the block size to verify a
prior write with `-r`. Use `-w` to write only.

The `venti/` commands use `-h host` or the `venti` environment variable
and default to TCP port 17034. A Unix socket can be specified as
`unix!/path/to/socket`. Use `venti/write -z` to trim zero padding and
`-t type` to select a block type. Root records use deterministic zero
padding in the fixed-width name and type fields.

`plan9.venti.Packet` supports segmented data, length-prefixed strings and
incremental scoring. `dup` and `split` share the backing storage. Fill
any reserved header or trailer before sharing a packet. Keep its allocator
alive until all shared ranges are released with `deinit`. For external
storage, `foreign` calls the supplied release function once the last
reference is dropped. `Client.readPacket` allocates only the returnednbytes. `Client.writePacket` sends each segment directly and leavesnownership with the caller.

`plan9.venti.writeFile` streams blocks from a reader. `plan9.venti.File`
supports random access and sequential copies, caching a single block per
level of the pointer tree. Its `writeAt` and `resize` methods return a new
entry, preserving the original snapshot and sharing unchanged subtrees.
Gaps read as zeros. Directory files support `dirSize`, `child`, `insert`,
`replace` and `remove`. Retain the index and generation from `insert` to
identify the child across updates. Removing a child increments the slot
generation so stale references fail. Sync the client before publishing
a new entry.
`plan9.diskfs.VentiDisk.open` exposes a
single-file Venti disk as a read-only disk view, including partitions and
block caching. Keep the client open for the lifetime of the disk.

Set `venti` to the server address before running `vbackup` or `vcat`.
Backups scan allocated blocks from regular disk images and use
`plan9.venti.FileBuilder` to reuse unchanged scores from the previous
snapshot. Pass `-M` to set the mount path. Otherwise `vbackup` looks for
the source in the Linux, BSD or macOS mount table and falls back to the
image name when no usable mount point is found. As in plan9port, `-n` skips data changes but publishes
the root record. Use `-w workers` to write data blocks in parallel on
separate Venti sessions. All data writes complete before publication.
Use `-f` to probe each changed block and skip uploads when it already
exists on the server.

`plan9.vac.Builder` builds directories with indexed metadata and publishes
a VAC root. `vac` streams file contents and keeps directory metadata in
memory. Select block sizes from 512 to 65535 bytes with `-b`. The default
is 8192 bytes. Use `-i name` to include stdin and `-f` to write a score file.
Exclude paths with `-e pattern` or load ordered `include pattern` and
`exclude pattern` lines with `-x rules`. The first matching rule wins.
`...` matches across path separators. A leading `*` or `?` skips dotfiles.
With `-d archive`, VAC compares data block scores against the earlier
archive, reuses matching blocks and records its predecessor in the new root.
Add `-q` to skip reading files with the same size and modification time.
This can miss changes when a file is rewritten within the same second.
Use `-m` to insert the contents of `.vac` archives alongside local files.
The archive entries retain their data scores and use separate qid ranges.
Use `-a archive` to append snapshots under `YYYY/MMDD` directories and
reuse blocks from the latest snapshot. Additional snapshots on the same
day get suffixes `.1`, `.2` and so on. The score file is replaced atomically
after publication. Use one writer per score file. The `-a` option cannot
be combined with `-d` or `-f`.

`plan9.vac.Iterator` reads VAC directories and metadata versions 7 to 9.
Use `unvac -t` to list, `-tv` for details, `-c` to stream file data to
stdout, or `-d` to reuse matching local blocks during extraction. Regular
files are replaced atomically after verification. Special files are skipped.
The reader accepts Venti block sizes up to 16 MiB and 256 directory levels.

`vacfs -i` serves standard I/O. Without `-i`, it posts a foreground service
named `vacfs.<archive>`, `vacfs` with `-s`, or the name set by `-S`.
It loads catalog metadata on startup and reads file blocks on demand.
Use a trusted namespace. The server checks permissions against the user
named in the attach request unless `-p` disables those checks.

`plan9.post9p.listen` opens a Unix domain socket on Unix or a local
named pipe on Windows in the user's 9P namespace.
`plan9.post9p.serve` runs a session callback for each concurrent connection.
Callbacks share their context and receive a reader and writer. Cancel the
serving task to close clients and remove its socket. An abrupt process exit
can leave a stale socket, which the listener will refuse to overwrite.

`zig-out/bin/ramfs -i` reads binary requests from stdin and writes replies
to stdout. The initial root contains an empty file named `file`. A session
lasts until EOF. Without `-i`, the server runs in the foreground, posting
`ramfs` or the service name set with `-S`. Clients share files and have
independent file handles. Use a trusted, private namespace because the
service accepts unauthenticated attach. The `-p` option attempts to disable swapping
and request private process mode through the host process control file.
On unsupported hosts it warns and continues without that protection.
The Unix `-m` option accepts a mountpoint but does not mount the service.

`plan9.font.Font.openAt(io, allocator, root, path)` resolves `#9/font/`,
`/lib/font/bit/` and `/mnt/font/` names against the given Plan 9 installation.
For example, `/mnt/font/Fixed/19a/font` generates grayscale subfonts lazily
without running a separate file server. Use `fontsrv -p .` to list faces.
A multiplier such as `2*#9/font/fixed/unicode.9x15.font` doubles each pixel.
`Font.openDpiAt(io, allocator, root, path, true)` selects the second of two
comma-separated names or doubles the size of a single font.

`plan9.httpd` exposes Zig HTTP server and request streams with helpers
for parsing queries, matching content types, formatting dates, escaping
URLs and HTML, and sending redirects or method errors.
`plan9.httpd.Hio.reader` and `writer` borrow Zig streams. Use `bodyPush`
to read a fixed-length or chunked body without consuming the next request.
Keep the parent alive until the body is finished. On output, `xferenc(true)`
starts chunking and `close` emits the final empty chunk. The caller owns
the underlying stream. Run `sh tests/hio.sh` to check the C and Zig fixtures.

`plan9.fileio.p9open` and `p9create` accept Plan 9 mode bits such as
`OLOCK` and `ORCLOSE`. The latter removes the directory entry immediately.
The returned file belongs to the caller. For a directory, transfer
ownership to `plan9.fileio.DirectoryReader.init`, release each batch from
`dirread` or `dirreadall` with `deinit`, then call `close` on the reader.

`plan9.lib9pclient.Multiplexer` shares a negotiated connection. Use its
`walk`, `open` and `create` methods for managed fids. Finish each returned
file with one close or remove operation. Keep manually assigned fids on
a separate session.

`plan9.lib9p.serve` dispatches one request at a time per stream to a
callback, checks negotiated message sizes and sets reply tags. Pass a
mutex to guard mutable state shared by multiple clients. The helper
releases the lock before writing the encoded reply. `plan9.lib9p.DirReader`
packs whole directory records and tracks the offset of the next read.
`mntgen -s service` uses this interface to expose a dynamic directory in
the namespace. Native mounting under `/n` remains pending.

`9pserve` runs in the foreground. Specify the listener as `unix!path` or
`tcp!127.0.0.1!port` for local clients. The service has no transport
encryption. It exchanges upstream messages on
standard input and output unless `-c` selects a Unix socket or TCP address.
Use `-M` only for a previously negotiated stream. Each local client gets
its own fid space. The upstream connection handles one request at a time,
so a blocking file read can stall all clients. On a Unix socket listener,
`9pserve` can translate a local openfd request into ordinary 9P file operations
even when the upstream service lacks descriptor support. The descriptor
retains its file after the client disconnects. Run `python3 tests/9pserve.py`
to exercise this with a temporary ramfs. In-flight flush and preauthenticated
attach remain pending.

Use `9pserve -v` for connection diagnostics and `-vv` for request names and
tags. The `verbose9pserve` environment variable sets the initial verbosity
level. With `-l`, diagnostics go to a fresh log at the listener address
plus `.log`, dropping the `unix!` prefix. For example, `-lvv unix!/tmp/p9`
writes to `/tmp/p9.log`. The log omits message payloads.

`srv` runs in the foreground and shares its upstream stream through the
same bridge as `9pserve`. Local Unix clients can use `9p readfd` and
`9p writefd` on the posted service. Use `-n` to reject authentication requests.
Preauthentication through factotum remains pending. `9fs` checks for an
existing service first and starts a foreground bridge if missing. The
`sources` alias uses `9p.io`. Stale namespace sockets are left in place.

`import` starts the remote program through the system `ssh` and posts
the remote service locally. The default service is `plumb`. Use `-x`
to export a local service instead. Both directions run in the foreground.
Debug output goes to standard error. The `-R` mode serves the remote
half of this protocol over standard I/O.

`9import` supports the clear exportfs tree handshake with explicit
`-A` on trusted transports. The default authenticated mode, filters,
encryption and mounting are unsupported and fail before connecting.
Use `-s` to select a local name. The default is the system address
with `!` replaced by `:`. The service runs in the foreground.

The `9p` client supports `read`, `write [-l]`, `rdwr`, `con [-r]`, `create`,
`rm`, `stat` and `ls [-dlnt]`. The `-l` option selects long listings for
`ls` and line-oriented input for `write`. Use `con` to read and write the
same open file concurrently. It strips carriage returns from output unless
you pass `-r`. Ctrl-R at the start of an input block ends the session.

```sh
zig-out/bin/9p -n -a 'tcp!127.0.0.1!564' ls -l /
zig-out/bin/9p -n -a 'unix!/path/to/socket' read file
```

Without `-a`, pass `service/path`. For example, `9p read acme/index`
lists the windows in the editor serving that namespace. On Windows, the
default namespace is `plan9` scoped to your user ID. Set `NAMESPACE` to
the same value for a server and its clients to select a separate namespace.
On Unix, the default is a private directory based on `DISPLAY`.
The client uses unauthenticated attach. Use it with trusted services.
Authenticated mounts and 9P2000.u remain pending.

On Unix, `readfd` and `writefd` use the plan9port openfd extension over a
local Unix socket. The server must support descriptor passing. For example,
`zig-out/bin/9p readfd acme/1/body` reads the body of Acme window 1.
Run `python3 tests/9p-console.py` to check console input, line-oriented
operations and descriptor transfers on a temporary Unix socket.

## Zig libraries

`plan9.utf` decodes and writes runes and exposes the original case and
classification functions, including `tolowerrune`, `totitlerune` and
`isspacerune`. The tables match the pinned Plan 9 revision. Run
`PLAN9=/path/to/plan9port sh tests/runetype.sh` to compare all code points
with an installed original lib9. UTF searches return optional byte offsets
and rune string searches return optional rune offsets. Rune string functions
accept `u32` slices, stopping at an embedded zero or the slice end. Bounded
copies take destination slices and return `error.NoSpaceLeft` if the specified
write exceeds their capacity. `utfecpy` and `runestrecpy` truncate to fit.

`plan9.mux.Mux` routes tagged responses to synchronous or asynchronous
callers. A transport supplies `send`, `receive` and `discard`. Use `start` and
`canFinish` for polling, or `rpc` to wait. Cancellation reserves the tag
until the outstanding response arrives.

Call `startWorkers()` on an idle mux for a dedicated reader and writer.
Keep the mux at a stable address until `deinit`, which cancels and joins
both workers. Use a transport that supports cancellable, simultaneous reads
and writes. The writer queues requests by value. Keep any referenced data
alive until transmission finishes, even if the caller cancels the RPC.

`plan9.thread.Channel(T)` uses caller-owned storage. Pass an empty slice for
a rendezvous. Channels in the same `Domain` can exchange different payload
types in one `alt` call. Null alternatives are disabled. A nonblocking call
returns null if no transfer is possible.

`plan9.thread.Ioproc` serializes blocking calls on a reusable worker. Keep
the worker at a stable address from `try worker.init(io)` through
`worker.deinit()`. A caller can cancel while waiting for the worker.
Once the worker accepts the call, the caller waits for it to finish so
the worker can safely use borrowed buffers. Use `call` for a typed
function and argument tuple, or use the file, dial, Unix descriptor
passing and sleep methods directly.

Use `try worker.dialFrom(remote, local)` to choose a TCP or UDP source
address. Both addresses use Plan 9 syntax, for example `tcp!127.0.0.1!0`
for a loopback source with an ephemeral port. Pass null for automatic
binding. Unix addresses reject a local argument. Close the returned
`.stream` or `.file` when finished.

`plan9.netconn.p9announce` returns a caller-owned socket. A TCP or Unix
listener writes its connection directory into a `[NETPATHLEN]u8` buffer.
Pass the NUL-terminated name to `p9listen` with a second buffer for the
new connection. `p9accept` duplicates the handle named by that second
directory. UDP leaves the directory buffer untouched. Free metadata
returned by `getnetconninfo` with `freenetconninfo(&info)`. Windows
metadata queries require a Winsock handle.

Like libthread's `ioread9pmsg`, the worker's `read9pmsg` reports the
supplied buffer capacity even at EOF. Use `plan9.ninep.read9pmsg` on a
reader when you need the actual byte count. Run `sh tests/ioproc.sh`
with `PLAN9` set to a built plan9port tree to check both implementations.

Use `plan9.thread.Processes` to spawn children and collect their exit
messages. Keep the domain and process manager at stable addresses.

```zig
var domain = plan9.thread.Domain{ .io = io };
var children: plan9.thread.Processes = undefined;
children.init(&domain, allocator, .by_pid);
defer children.deinit();
const pid = try children.threadspawn(.{ null, null, null }, &.{ "9", "pwd" });
const reply = try children.procwait(pid);
if (reply.msg().len != 0) return error.ChildFailed;
```

Each null inherits the corresponding standard stream. A successful spawn
consumes each distinct file once. On failure the caller retains the files.
Use `threadspawnd` to request a working directory. As in plan9port, a failed
directory change leaves the child in the inherited directory.

Choose `.channel` at initialization to receive `Waitmsg` values from
`try children.threadwaitchan()` in completion order. The channel buffers four
messages. Wait before teardown if the children must finish. Use
`return children.threadexec(...)` to end a task after notifying a PID
channel. A failed spawn sends the maximum `u32` value. The executable is
always the first argument. Use `reply.awaitRecord(&buf)` for the text form
of a wait message. A short buffer gets a NUL-terminated prefix when space
allows. Run `sh tests/threadspawn.sh` with `PLAN9` set
to a built plan9port tree to compare process behavior.

`plan9.Display.open(io, allocator, &.{ "9", "devdraw" }, env, "800x600", "Title")`
starts a synchronous display connection. Pass null for the inherited
environment. Use `loadImage`, `flush` and `unloadImage` for packed pixel
transfers. Raw command and snarf replies are borrowed until the next
request. Call `close` when done. Run `zig test src/drawclient_test.zig`
after installation to exercise the offscreen server.

For a default window and font, keep the display at a stable address and
call `display.initDraw(io, allocator, argv, env, .{ .title = "Title" })`.
It returns the window image. The optional `.font` setting takes precedence
over the environment's `font` value and the built-in fallback. The display
owns `default_font` and handles returned by `openFont` or `openFontAt`.
When `getWindow` detects a DPI change, these handles stay valid and reuse
their cached glyphs. Call `display.close()` when done.

Use `plan9.Display.TextFont` with an open display and a local
`plan9.font.Font`. Both `measure` and `stringN` accept UTF-8 bytes
(`.{ .utf8 = "café" }`) or a slice of `u21` code points (`.{ .runes = text }`).
The limit counts characters. Pass `TextFont.all` for the usual libdraw
limit. Both forms stop at a zero character. Measurement populates the same
glyph cache as drawing. Call `deinit` on the text font before closing the
display or freeing the local font.

Use `Image.getRect` for an interactive sweep. To handle mouse events
yourself, create a `plan9.Display.Outline` with `.dst` set to the target
image. Pair each `show` with `restore`. Only the border strips are saved,
so updates inside the outline survive. Call `deinit` before freeing the
image.

`plan9.memdraw.Image` holds packed scanlines. `readmemimage` reads compressed
or uncompressed Plan 9 images, including legacy depth headers.
`memellipse` draws filled and outlined ellipses, including brushed strokes
on narrow ellipses. `memarc` clips them to angular sectors and `memfillpoly`
supports odd-even and nonzero winding rules.
`memline` and `mempoly` draw strokes with square, disc or arrow ends.
Graphical and offscreen `devdraw` share this rasterizer. They composite
memory-backed windows in stacking order on flush and readback.

`plan9.draw` supplies half-open rectangles, clipping, replication, scanline
sizes, channel descriptors and Plan 9 palette conversion.

`plan9.geometry` provides homogeneous points, planes, quaternions,
4×4 matrices and transformation stacks.
`invertmat` returns the determinant and leaves the adjoint for singular input.

`plan9.Bin` groups aligned allocations for release with `binfree`. Use
`binalloc` and `bingrow` with the zero-fill flag when initializing new bytes.

The build exports the `plan9` module rooted at `src/plan9.zig`. It includes
an intrusive AVL tree, filename completion, extensible strings, rune I/O,
the 9P2000 codec,
a synchronous client and the stream-based RAM filesystem server.
Use `plan9.ar.Header` for fixed-width archive members and `plan9.keyboard`
for special key runes. `plan9.cursor.scalecursor` doubles the masks and
offset of a 16-pixel cursor. `Display.setCursor` sends
both sizes, doubling the 16-pixel shape if no larger shape is supplied.
X11 devdraw uses the 16-pixel shape. Pass two nulls
to restore the standard arrow. `plan9.mach.source` finds a named function
in an ELF image with embedded DWARF.
Keep registered AVL walks at a stable address until `end()`. Release an
owned filename completion with `deinit()`.

`plan9.mp` provides multiprecision integer conversion and arithmetic.
`strtomp` returns a value and an unconsumed suffix. Call `deinit()` on
the value and release strings returned by `mptoa` with the caller’s allocator.

For legacy Plan 9 authentication, `plan9.authsrv.passtokey` writes a
seven-byte key and `plan9.netcrypt` returns eight hexadecimal response
bytes. Erase the key after use. These routines implement the historical
DES protocol for compatibility with existing systems.

`plan9.libsec` exposes Zig checksum states under their Plan 9 names.
`readcert` and `readcertchain` decode PEM data without validating certificates.
Free the first result with the supplied allocator or call `chain.deinit(allocator)`
on a non-null chain.

`plan9.string.String` has a cursor for writing and parsing. Use `retain()`
to share storage and cursor position, or `clone()` for an independent copy.
Use `len()` to get the cursor offset. Call `unique()` before modifying shared
data and `deinit()`
to release each reference. `InputStack` follows nested `#include` directives
relative to the directory passed to its initializer. It reports excessive
nesting as an error at 32 open files.

The `plan9.disk.rdproto` reader expands Plan 9 filesystem prototypes into an
arena-owned tree with paths, permissions and owner information.
`plan9.disk.opendisk` reads disk geometry from consistent MBR entries,
Plan 9 controller files or the BIOS geometry fallback. Call `Disk.close`
when finished with the file.

`plan9.diskfs.Disk` reads bounded file or memory views into caller buffers.
Partition views borrow their parent disk. A `diskfs.Cache` adds a synchronized
least-recently-used block cache, invalidated by `Disk.sync` or `Cache.sync`.
`diskfs.FileSystem.open(allocator, disk)` detects the filesystem and offers
one interface for all three drivers. Call `deinit` before closing the disk.
`diskfs.Ext2.open` and `diskfs.Ffs.open` accept a disk view. They expose four-byte handles,
Unix attributes, permission checks, lookup, directory iteration, regular
file and symbolic link reads. Call `sync` to reload filesystem metadata.
`diskfs.Hfs.open(allocator, disk)` indexes HFS+ or HFSX catalog entries
in memory. It uses five-byte handles and exposes resource forks as
`._` files in AppleDouble format. Call `deinit` before closing the disk.

The `plan9.flate` module provides raw and zlib DEFLATE streams using Zig
readers and writers, bounded block operations, CRC tables and Adler-32.
Stream operations return the uncompressed size and CRC-32. Zig allocators
and errors replace explicit initialization and numeric return codes.
For a DEFLATE block trace on stderr, use `deflateDebug` or pass `-D`
to `gzip` or `zip`. The trace reports literal and match counts plus
estimated bit costs for stored, fixed, dynamic and literal-only blocks.
The encoder uses plan9port’s lazy match selection, block boundaries
and length-limited Huffman model. `-DD` adds the emitted block type and
bit cost. `-DDD` also prints input literals and distance/length pairs.

## Regular expressions

`plan9.regexp.compile(allocator, pattern, .{})` builds a Plan 9 regular
expression. Call `deinit()` on the result when done. Options include
`.literal` and `.dot_newline`. Use `find(input, start)` for UTF-8 byte
offsets or `findRunes(input, start)` for rune offsets. Both return an
optional match with group zero spanning the entire leftmost longest match.
`match.substitute(input, replacement, writer)` expands `&` and numbered
captures in UTF-8 replacements. After `findRunes`, use
`match.substituteRunes(input, replacement, dest)` with `u21` slices.
The returned slice excludes the trailing zero. A nonempty destination
reserves one rune for it and truncates excess output.

## Verification

Build the x86-64 Windows executables and the desktop test together.
The Native Zig builds workflow tests Linux, macOS and Windows on pushes
and pull requests to master. The hosted Windows job also checks
GDI, Acme, rio and 9term. Manual runs can disable these desktop tests.

On Unix with Wine, Python 3, Xvfb, xauth, OpenSSL and xdpyinfo, run

```sh
zig build windows-tests -Dtarget=x86_64-windows -p zig-out/windows -j1
sh tests/wine.sh zig-out/windows
```

The runner creates a private X display and a temporary Wine prefix.
For screenshots, install the X11, Xfixes and Xtst libraries and run
`python3 tests/rio-visual.py zig-out/windows zig-out/rio-shots`.
This uses its own authenticated Xvfb display and temporary Wine prefix.
A small X11 helper acknowledges Wine window requests on that display.
For the Acme cut test, add `--acme-chord`. It opens Acme under rio, takes
screenshots before and after a left-middle chord, and checks what Putall
saved to a temporary file.
The test creates two 9term windows, checks rc list expansion in each,
moves and resizes them, then sweeps a third terminal over the first.
It checks every pixel of the red outline during border drags, menu Move,
Reshape and New. A separate process samples an unobstructed point inside
the first terminal to detect flashes when opening the menu and another
terminal. Set `RIO_TEST_LIVE=1` to check client reflow during resize.
The test verifies active frame colors,
hides the third terminal, compares every exposed pixel and restores it.
XFixes records the cursor separately. The test checks that hovering over
active and inactive terminals uses devdraw’s arrow. The hotspot is one
pixel inside both edges. On the desktop it sits at the corner.
The last screenshots show an independent Notepad window before and
after rio exits.

To compare the Windows build to an installed X11 plan9port, set `PLAN9`
to its installation root. Run both test sessions and generate a report with
`sh tests/rio-parity.sh zig-out/windows zig-out/rio-tests`. An optional third
argument gives the X11 menu font path for a second, pixel-exact check.
Set `RIO_TEST_GREY=1` to exercise `-grey` on both desktops.
Set `RIO_X11_MANAGER=zig-out/bin/rio` to also test Zig's X11 window manager
using the same original 9term clients and check every pixel against the
installed manager. Set `RIO_X11_CLIENTS=1` alongside it to repeat
the test with the Zig 9term, rc and their installed fonts. Each run writes screenshots and HTML reports to its own
directory.

For separate captures and a report at a fixed path, run the steps individually.

```sh
python3 tests/rio-reference.py zig-out/reference
python3 tests/rio-visual.py zig-out/windows zig-out/windows-shots
python3 tests/rio-compare.py zig-out/reference zig-out/windows-shots zig-out/rio.html
```

Open `zig-out/rio.html` for side-by-side and difference views of 35 stages.
The report includes the RGB mismatch count and bounding box at each step.
Pass `--exact` to fail on any difference. Fonts and X11 settings can affect
the result. To compare with the same X11 Lucida Typewriter Bold font,
append `--font /usr/X11R6/lib/X11/fonts/75dpi/lutBS14-ISO8859-1.pcf.gz`
to the `rio-visual.py` command on systems with that font. This copies it
into the disposable Wine session and passes its filename to rio.

For Acme, run `python3 tests/acme-mouse.py zig-out` or
`python3 tests/acme-mouse.py zig-out/windows --wine`. Add `--output DIR`
to retain screenshots. The test starts Paint from interactive rc,
checks that the shell remains usable, verifies the Cmd popup and a PNG
export, then exercises Acme scrolling, right-click searches, middle-button
execution, column dragging and Delcol. Run
`python3 tests/acme-mouse.py --reference-paint "$PLAN9"` with the original
installation to recheck six 900×600 frames including drags across the palette on a private display.
The reference check stops before submitting the command. The Zig builds
also submit it and verify the exported PNG in a temporary directory.nAfter clearing the canvas, the test checks that `w` creates an empty file,n`>` sends immediate EOF, and `|` skips the filter.

Both Rio scripts use private 1280×800 Xvfb sessions and verify
interactive rc output. The reference script runs the installed rio with
`-term '9term -w rc -i'` and records xshove coordinates in `geometry.json`.
Both scripts check button three in 9term text, then open New on the
background and draw the new window entirely over the terminal. Before comparing
Hide and restore, the reference test sets the third terminal’s X11 icon
label to `9term` to match Windows and keep the temporary path and hostname
out of the menu. Both tests capture the actual menu pixels. XFixes captures the
desktop, terminal, New, drawing, selection, drag and eight directional border cursors separately. The comparison
checks visible pixels relative to each hotspot, ignoring transparent
padding around the Win32 cursor. The Win32 smoke test checks the cursor
handle separately.

Run `python3 tests/9term.py` on an X11 build with Xvfb and XTest to exercise
cooked editing, hold, nested Unicode double-click selection and wheel steps.
The test runs each case on a private display. It uses `zig-out/bin/9` to
locate the install or accepts `NINE` for another build. Set `PLAN9` to an
original plan9port installation to run the same checks on both terminals.

Run `RIO_DRAG_CYCLES=20 sh tests/rio.sh` for 80 extra X11 frame drags.
The test samples each side of the preview edge while the button is held,
then verifies the final size and position. It also switches the X11
`_9WM_HOLD_MODE` property and checks the resulting frame colors.

For command tests alone run `python3 tests/windows.py zig-out/windows`.
To exercise the same files on a Windows desktop, copy the installation
and `tests/windows.py`, then run `py -3 tests/windows.py zig-out/windows --desktop`.
Run `python3 tests/windows.py --host zig-out` for a native Unix control.
The shared fixtures cover binary pipes, Unicode paths, arguments, file
effects, exit status, rc subprocesses and offscreen devdraw. The desktop
tests exercise GDI readback, input, cursors, window resizing and Acme startup
without a namespace. Only the disposable Wine session and hosted CI desktop
also run the rio tests. They start an independent client before rio, then test
tiling, focus, hiding, restoration, desktop switching, client deletion and
cleanup on exit. A maximized captionless fixture checks frame and size
restoration. On the hosted Windows desktop, `tests/rio-chrome.py` opens
Chrome with a temporary profile and restricts Rio to that process. It checks
adoption, virtual desktops, tiling and maximization on exit.
A second run opens the default 9term and sends a conditional
exit command to rc. Wine results are separate from native Windows checks.

On a Windows desktop, run `zig test src/win32_smoke.zig -luser32 -lgdi32`
to check color order, scanline orientation, Unicode input, mouse events and
window closure. The test opens its own window. Cross-compilation checks the
API bindings and linking only.

Run `sh tests/dump9660.sh` to test incremental ISO images. Each backup
adds a local-time `YYYY/MMDD` directory, with a numeric suffix on repeated
dates. Use `-n` to supply Unix time and `-m` to limit the final image size
in bytes. The command keeps existing directory records and reuses file
data across snapshots, including renamed files. Updates stage an entire
replacement file alongside the original, so allow space for both images.

Run `sh tests/fossil-iso.sh` to test a temporary hybrid installation image.
Run `sh tests/fossil.sh` to check configuration and formatting on a temporary image.
On Unix, run `python3 tests/compress.py` to check interactive overwrite, refusal and metadata preservation in a private pseudo-terminal.

Run `sh tests/venti.sh` on Unix to exercise local arena creation, serving,
copying a VAC archive between stores and reopening read-only. It uses
temporary regular files and Unix sockets and requires no external service.
Run `python3 tests/venti-partitions.py` for a write and reopen cycle using
named and byte-range partitions. Set `PLAN9` to a built reference tree to
also compare the formatted files and diagnostic messages.
Run `python3 tests/venti-format.py` for formatter syntax and failure checks
against the built reference. The fixtures use private temporary files.

Run `sh tests/compare.sh` from the project root for optional output and exit status comparisons.
It expects a built plan9port at `../plan9port` or the directory named by
`PLAN9`. The Zig tests run independently and use an ephemeral loopback TCP socket.

Run `python3 tests/byte-failures.py` after installing the commands. It checks
launcher dispatch and runs bounded pipe, socket and descriptor tests where
supported. Set `NINE` to the installed launcher for a custom prefix.
On Unix, run `python3 tests/byte-tools.py`, `python3 tests/echo.py` and
`python3 tests/tee.py` for additional comparisons with the built reference.

Run `PLAN9=/path/to/plan9port sh tests/diagrams.sh` for byte-for-byte checks of graph, grap, pic, svgpic and tpic output.

For larger text fixtures, run `sh tests/awk.sh`, `sh tests/editors.sh`,
`sh tests/troff.sh`, `sh tests/manuscript.sh` and `sh tests/generators.sh`. The generator comparisons
compile the resulting C with the host compiler. To compare terminal output
for every installed manual page, run `python3 tests/manual-pages.py --report`.
Add `--compact` to compare `man -n` section lookup and preprocessing.
Use `--typeset` to compare `man -t` device output and `--preview` for the full
`man -t | troff2html` pipeline. Use `--html` to compare both converters on the same upstream
`man -t` output. This reports formatting differences and reference crashes separately. Omit
`--report` for a strict comparison or specify pages such as `echo.1 9p.3`.
Run `sh tests/manual-preview.sh` to verify offscreen previews and local HTML.

Use `zig build check -Dtarget=x86_64-windows` to compile the commands
and tests for a foreign target without running them. To install cross-builds
in separate directories, run

```sh
zig build -Dtarget=x86_64-linux -p zig-out/linux
zig build -Dtarget=x86_64-windows -p zig-out/windows
zig build -Dtarget=aarch64-macos -p zig-out/macos
zig build -Dtarget=x86_64-freebsd -p zig-out/freebsd
```

The port follows plan9port’s src/cmd, src/lib9 and src/lib9pclient implementations.
See LICENSE and LICENSE.utf for upstream notices. The legacy bzip2
randomization table is adapted from Julian Seward’s bzip2 1.0 under
LICENSE.bzip2.


Native tests have run on OpenBSD. Windows, Linux, macOS and FreeBSD have
cross-compiled with `-Doptimize=ReleaseSmall`. NetBSD x86-64 type-checks,
but Zig on this host passes incompatible `--execute-only` and `--no-rosegment`
flags when linking the NetBSD libc stub.

`auxstats` emits samples every 900 ms. OpenBSD uses sysctl and interface
counters, Linux reads procfs, and Windows reports CPU, power and memory
statistics. Other BSDs and macOS currently report load only. The remote
form launches the host SSH client.

### Acid type definitions

Run `9 acidtypes [-v] [-p prefix] executable...` to print Acid definitions
for structures, unions, enumerations and typed variables. The prefix applies
to anonymous types. The reader uses embedded, uncompressed DWARF in 32-bit
and 64-bit ELF files of either byte order, Windows PE images with
COFF section names and Mach-O files with a `__DWARF` segment.
For universal binaries the reader prefers the host CPU, falling back to the first Mach-O image. PDB files are unsupported. It supports common DWARF 2–5
C type records and legacy ELF STABS (including continued descriptors,nfile-local type numbers and function scopes). Split debug files, dynamic member locations and
disambiguating conflicting definitions across compilation units remain open.

### Acid expression prompt

`9 acid` evaluates expressions, lists, variables and function definitions.
Use `print(sq(5))` after entering `defn sq(n) {return n*n;}` to display
the return value. The `-l file` option reads definitions from a local file.
`source()` shows the search path and loaded files, `addsrcdir("src")`
prepends a directory and `print(findsrc("acid.zig")[0])` prints its first line.
`-m` chooses the architecture directory in that path. Debugging a running
target and the complete module set remain unimplemented. Branches,
`while` and inclusive `loop` statements work in functions and at the prompt.
