# emacs-servo

Read web pages as text in Emacs, terminal included, with their real column layout.
A headless [Servo](https://servo.org) loads the page, runs its JavaScript and lays
it out on a grid of character cells. Emacs shows the result with live links.

## Install

Linux x86_64 only. Needs Emacs 29.1+, `curl`, a C compiler and a monospace font
(Liberation Mono preferred).

    ./install.sh          # downloads Servo 0.9.0 (47 MB), checks its SHA-256

Then add to your init file:

```elisp
(add-to-list 'load-path "~/claude-code/emacs-servo")
(autoload 'emacs-servo "emacs-servo" nil t)
```

Run `M-x emacs-servo` and type an address or a search.

## Keys

| Key | Action |
|---|---|
| `RET` / mouse-2 | Follow link |
| `TAB` / `S-TAB` | Next / previous link |
| `l` / `r` | Back / forward |
| `G` | Open another address or search |
| `g` | Reload |
| `w` | Copy address of link or page |
| `E` | Open page in eww |
| `&` | Open link or page in the desktop browser |
| `q` / `K` | Hide the buffer / stop Servo |

With Evil, normal state keeps its movement keys and uses these instead:
`RET`, `TAB`, `S-TAB`, `H` / `L` back / forward, `o` open, `gr` reload,
`yu` copy address, and `E`, `&`, `q`, `K` as above.

## How it works

- `emacs-servo.el` starts Servo and drives it over WebDriver (plain HTTP + JSON).
- `cell.css` forces every character into a 10x20 px cell.
- `extract.js` measures each word, then restores the page's own text nodes.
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

No forms, images, video or shadow DOM content. One page at a time. Servo lacks some
web features, so some sites will not work: use `E` or `&` for those.

## Tests

    emacs -Q --batch -L . -l test/emacs-servo-tests.el -f ert-run-tests-batch-and-exit
