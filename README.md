# servo.el

Read web pages as text in Emacs, terminal included, with their real column layout.
A headless [Servo](https://servo.org) loads the page and runs its JavaScript; a small
program lays it out on a grid of character cells, borders included. Emacs shows the
result with live links.

## Install

Linux x86_64 only, with glibc 2.35+ (Ubuntu 22.04, Debian 12 or later) and Emacs 29.1+.
Servo also needs a few system libraries and a monospace font. On Debian and Ubuntu:

    sudo apt install libgstreamer1.0-0 libgstreamer-plugins-base1.0-0 libgstreamer-plugins-bad1.0-0 \
      libgstreamer-gl1.0-0 libfontconfig1 fonts-liberation ca-certificates

**Ready to use:** unpack `emacs-servo-VERSION-linux-x86_64.tar.gz` from the
[releases](https://github.com/asanchez75/emacs-servo/releases). It contains Servo and
everything else; nothing is downloaded or compiled. Add the unpacked directory to
`load-path` and call `(require 'servo)` in your init file.

**From source:** needs `git`, `curl`, a C compiler and [Rust](https://rustup.rs) 1.88+.
With [straight.el](https://github.com/radian-software/straight.el), add this to your init file:

```elisp
(straight-use-package
 '(servo :type git :host github :repo "asanchez75/emacs-servo"
         :files (:defaults "*.js" "*.css" "vendor")
         :pre-build ("./install.sh")))
```

The first start takes a little longer: `install.sh` downloads Servo 0.9.0 (47 MB), checks
its SHA-256, and builds the layout program. It runs again when the package is rebuilt.

Run `M-x servo` and type an address or a search.

## Keys

| Key | Action |
|---|---|
| `RET` / mouse-2 | Follow link, press button, fill in or tick field |
| `TAB` / `S-TAB` | Next / previous link or field |
| `f` / `F` | Label the links in view; type a label to follow it / move to it |
| `i` | Type in the field at point, or the next one |
| `s` | Submit the form |
| `l` / `r` | Back / forward |
| `G` | Open another address or search |
| `g` | Reload |
| `w` | Copy address of link or page |
| `E` | Open page in eww |
| `C` | Show this site through Chrome (see below), or stop that |
| `D` | Lines: the page's own borders, every box, or none |
| `&` | Open link or page in the desktop browser |
| `q` / `K` | Hide the buffer / stop Servo |

With Evil, normal state keeps its movement keys and uses these instead:
`RET`, `TAB`, `S-TAB`, `f`, `F`, `i`, `s`, `H` / `L` back / forward, `o` open, `gr` reload,
`yu` copy address, and `E`, `C`, `D`, `&`, `q`, `K` as above.

`C-h m` on a page lists the keys that apply to your setup.

`f` and `F` work as in Vimium and need the [avy](https://github.com/abo-abo/avy) package.
`DEL` starts a label again, `ESC` or `C-g` quits. `servo-hint-keys` sets the letters.

## Forms

Fields appear as `[text]`, `[ ]`, `( )` and `[choice ▾]`, buttons as `[Send]`, or
`[·]` if the page gives them no name, as with the arrows of some menus. You type
in the minibuffer, or in a separate buffer for large text areas. If a form has a single
text field, as search boxes do, it is submitted at once; otherwise press its button or `s`.
What you type is not kept in the minibuffer history, and passwords are never shown.

## For AI agents and Lisp programs

An assistant that runs Lisp in your Emacs, such as [mate](https://github.com/asanchez75/mate),
can browse with the functions of `servo-agent.el`, much as with Playwright. You watch
the same page in `*servo*`. Each call waits until the page is ready and returns its text,
with a reference after everything that can be used:

```elisp
(servo-agent-help)                          ; the manual, written for the agent
(servo-agent-open "https://www.google.com") ; ... [Search      ]{e4} ...
(servo-agent-fill "e4" "clojure emacs" t)   ; type, submit, return the results
(servo-agent-click "e12")
```

The others are `-read`, `-find`, `-outline`, `-links`, `-select`, `-submit`, `-back`,
`-forward`, `-reload` and `-wait-for`. Failures are Lisp errors that say what to do. An
agent finds the manual through the documentation of `servo`. To have mate know it from
the start, and read pages without asking you:

```elisp
(with-eval-after-load 'mate
  (dolist (f '(servo-agent-help servo-agent-read servo-agent-find
               servo-agent-links servo-agent-outline))
    (add-to-list 'mate-elisp-safe-functions f t)))
```

Pages can contain text meant to mislead an agent, and in Chrome it acts with your
logins. Keep confirmations on where that matters. Agents cannot fill in passwords.

## Sites that refuse Servo

Some sites show Servo a robot check it cannot pass. Those in `servo-chrome-sites`
(landportal.org and google.com by default), and any page where you press `C`, are
shown through a tab of a real Chrome instead. The header line then says `[Chrome]`.
If the site wants a robot check, pass it in the Chrome window; the page then appears
in Emacs. No code runs in the page while the check is showing.

From then on Emacs stays in Chrome, whatever site you go to, so that both show the same
page. Press `C` again to return to Servo, or set `servo-chrome-stay` to `nil` to use
Chrome only for the sites listed.

This uses [browser-gt](https://github.com/dmgerman/browser-gt), unmodified, and the
`websocket` package. Tested with browser-gt commit `1a949f2`:

1. `git clone https://github.com/dmgerman/browser-gt`, and set
   `servo-chrome-browser-gt-directory` to the directory it creates.
2. Start Chrome with its own profile: `google-chrome --user-data-dir="$HOME/.config/chrome-emacs"`.
3. In `chrome://extensions`, turn on Developer mode, choose "Load unpacked" and pick
   `browser-gt/extension/build/chrome`.
4. Open the extension's Details and turn on "Allow User Scripts".
5. The first time Emacs reads a tab, Chrome asks: choose "Allow this tab".

Good to know:

- Emacs and its Chrome tab stay together. Follow a link, search or go back in that tab and
  Emacs shows the new page within a second or two, unless you are typing, searching or
  selecting text in Emacs. Your other tabs are never followed.
- Do not load the extension in your everyday profile: Emacs could then read your tabs.
- browser-gt has no password. `servo-chrome.el` makes it refuse connections from web
  pages, but other programs on this machine can still connect.
- Any web page can ask the extension to start an Org capture or eww in Emacs, so
  those are off. Set `servo-chrome-allow-browser-actions` to `t` before loading to
  use them. Handlers you register yourself can be reached by pages in the same way.
- Type passwords in the Chrome window; Emacs refuses to send them this way.
- Closing the tab, or `K`, means allowing the next tab again.

## How it works

Each part has one job, and hands its result to the next:

| Part | Job |
|---|---|
| Servo, or Chrome | Loads the page, runs its scripts, decides which styles apply |
| `cell.css` | Tells the browser that every letter is 10x20 px |
| `snapshot.js` | Records the visible content and its styles, as JSON |
| `layout/` (Rust) | Turns that into words and lines at rows and columns |
| `servo.el` | Shows them, handles keys, drives Servo over WebDriver |
| `servo-layout.el`, `servo-chrome.el` | Talk to the layout program, and to Chrome |
| `act.js` | Fills in and submits forms from inside the page |
| `servo-agent.el` | The same for programs: waits, and returns text |

The layout program knows nothing about browsers or Emacs: it reads one line of JSON and
writes another (`layout/src/main.rs`). [Taffy](https://github.com/DioxusLabs/taffy) places
blocks, flex, grid, floats and positioned boxes. The rest is ours: `css.rs` turns pixels
into cells, `boxes.rs` decides what becomes a box (tables included), `text.rs` breaks
lines, `paint.rs` draws.

Letters here are wider than pages expect, and nothing can scroll inside a page of text.
So, unlike a browser, it never cuts or covers words to keep a size: boxes grow, a row
of small things such as a menu takes one line, text that should stay on one line wraps
when there is no room, and boxes fixed to the window go before or after the page. A box
that would cover text gets room of its own, and a row of icons, whose names are written
out, wraps if it would push its neighbours away. A table too wide for its place cuts its
long words over several lines. Rows that say nothing new are left out.

`snapshot.js` reads the styles while no element has a box, to get them as written. Styles
that depend on the size of a container (`@container`) are read with that size held.
A box that is set to hide what exceeds it counts as such only if it hides something in the
browser, and not if just our larger letters do not fit.

- The page is shown as soon as it is stable, then refreshed if scripts change it
  within a few seconds.

## Security

- Servo's WebDriver server listens on all interfaces and has no option to change
  that. `localbind.c`, preloaded into Servo only, forces it to loopback. Emacs
  checks the port before using it and stops Servo if it is reachable from outside.
  Other programs running on this machine can still reach the port.
- Pages run their JavaScript in a young browser engine. Use it for reading, not
  for banking or logins.
- Cookies and storage are temporary and vanish when Servo stops.

## Limits

No file uploads, images, video or shadow DOM content. Newspaper columns, transforms and
right-to-left layout are ignored. Some sites, Google search among
them, may ask for a robot check that needs a normal browser. One page at a time. Servo lacks some
web features, so some sites will not work: use `E` or `&` for those.

## Tests

    cargo test --release --manifest-path layout/Cargo.toml
    emacs -Q --batch -L . -l test/servo-tests.el -f ert-run-tests-batch-and-exit
    emacs -Q --batch -L . -L test -L DIR-OF-WEBSOCKET -l test/servo-chrome-tests.el \
      --eval '(ert-run-tests-batch-and-exit "^sct-")'      # needs Node and Chrome

## Releases

Set `Version:` in `servo.el`, commit, and push a tag of the same name (`v0.2.3`). GitHub
then runs `install.sh` and `package.sh`, tests the package on a clean system, and prepares
a draft release for you to publish. To try it here: `./install.sh && ./package.sh`.

## Licence

[GPL-3.0-or-later](LICENSE). Servo (MPL-2.0) is not part of this repository; releases
contain its unmodified official build, and the notices of all libraries in `THIRD-PARTY`.
