# markdown-sidecar

Live GitHub-style Markdown preview beside your Emacs buffer.

![A Markdown buffer on the left and its preview on the right](images/screenshot.png)

- Updates as you type, without saving. Only the changed blocks are redrawn, so images and diagrams do not flicker.
- Scrolls in both directions: move the buffer and the preview follows, and vice versa.
- Double-click the preview to jump to that line. Links to files in the project open in Emacs.
- Renders tables, task lists, alerts, footnotes, emoji, highlighted code, math (KaTeX) and Mermaid diagrams.
- Follows you from one Markdown buffer to the next, and hides while no Markdown is on display.
- Works offline once installed. The document is not sent to any service.

## Requirements

- Emacs 30.1 or later (tested on 31.1 on Linux)
- `markdown-mode` or `markdown-ts-mode`
- Node.js with `npm`, to download the rendering libraries on first use
- Emacs built with `--with-xwidgets` to show the preview inside Emacs. Without it, the preview opens in your web browser.

## Installation

```elisp
(use-package markdown-sidecar
  :vc (:url "https://github.com/kuratas/markdown-sidecar" :rev :newest)
  :bind ("C-c p" . markdown-sidecar))
```

The first `M-x markdown-sidecar` runs `npm ci --ignore-scripts` in the package directory. It runs again when an update changes the libraries.

## Usage

| Key | Action |
|---|---|
| `M-x markdown-sidecar` | Open or close the preview |
| `C-u M-x markdown-sidecar` | Open the preview in a web browser |
| `q` in the preview | Close the preview |

## Options

| Variable | Default | Meaning |
|---|---|---|
| `markdown-sidecar-port` | `6428` | Server port. A free one is used if it is taken |
| `markdown-sidecar-window-function` | `selected-window` | Returns the window in which links open files |
| `markdown-sidecar-code-font` | `nil` | Font family for code. `nil` uses GitHub's fonts |
| `markdown-sidecar-base-font-size` | `14` | Default font size in pixels at which the pane is shown at 100%. Lower it to enlarge the pane; `nil` disables zooming |

## Security

The server listens on 127.0.0.1 only and rejects requests that come from other web sites. It serves images and videos from the current project, and no other files of yours. HTML in the document is sanitized before it is shown.

There is no password: while Emacs is running, other users logged in to the same machine can read the document being previewed. Remote images in a document are loaded from their servers, as in any browser.

## Development

```sh
emacs --batch -L . -l test/markdown-sidecar-test.el -f ert-run-tests-batch-and-exit
```

## Author

Shinsuke Kurata

## License

GPL-3.0-or-later. The rendering libraries are downloaded from npm and keep their own licenses.
