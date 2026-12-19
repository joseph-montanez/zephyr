# Zephyr AutoLISP

Native AutoLISP engine with **305 builtins** — the full inventoried set,
verified against every documented example. Runs your existing `.lsp`
routines: entity creation and editing (`entmake`/`entmod`/`entget`),
selection sets, system variables, file I/O, dictionaries, layer states, and
scripted `(command …)` calls, with AutoCAD-compatible undo grouping per
script.

| Command | Alias | Description |
|---|---|---|
| LOAD | | Load and evaluate a `.lsp` file (opens a file picker) |
| EVAL | | Evaluate a single Lisp expression string |
| SCRIPT | `SCR` | Run a `.scr` command script (opens a file picker) |

```lisp
;; Color all circles red
(setq ss (ssget "_X" '((0 . "CIRCLE"))))
(setq i 0)
(repeat (sslength ss)
  (setq e (entget (ssname ss i)))
  (entmod (if (assoc 62 e)
            (subst '(62 . 1) (assoc 62 e) e)
            (append e (list '(62 . 1)))))
  (setq i (1+ i)))
```

Scripted command calls include `(command "INSERT" ...)`, `(command "_CHPROP" ...)`
(color, layer, linetype, ltscale, lineweight), and, for images/PDFs,
`(command "-ATTACH" path [page] point [scale [rotation]])`. Drawing properties
and system variables (`CELTYPE`, `CELTSCALE`, `CELWEIGHT`, `CECOLOR`, `LTSCALE`,
`AUTOCONTRAST`, plus xref variables `REFPATHTYPE`, `VISRETAIN`, `BINDTYPE`,
`XDWGFADECTL`, `XREFNOTIFY`, `XLOADCTL`) work through `getvar`/`setvar`, and
`(tblsearch "BLOCK" name)` returns an xref's saved path (group 1) and flags
(group 70).

Runnable examples live in `Engine/EngineAsBuilt/Tools/lisp/examples/` (`SHAPES`,
`SELCOUNT`, `REDCIRCLES`, `INPUTDEMO`) — `LOAD` one and run its command. Each is
executed by `LispExamplesTests`, so they double as compatibility checks. Loaded
`c:` routines stay resident for the session and run by bare name (built-ins win
on collision); `setq` globals persist across `EVAL` runs too.

Not yet supported (Tier 2, clean errors for now): DCL dialogs, reactors, the
rest of the `vla-*`/`vlax-*` object model beyond `vl-load-com`,
`vlax-ename->vla-object`, `vla-getboundingbox`, and `vlax-safearray->list`, and
ARX/VLX/VBA application loading. Out-of-process COM interop (foreign ActiveX
servers, type-library import) is Windows-only and not planned.

## The ribbon is AutoLISP

The ribbon and its classic `File / Edit / View` menu bar are also
AutoLISP-defined (`lisp/ribbon.lsp`) — a declarative layout document, not a
dialog toolkit.

`lisp/ribbon.lsp` defines the whole command chrome — tabs, panels, items, their
order, labels, icons, tooltips and when they enable. It is created from the
bundled default on first run at `Zephyr/lisp/ribbon.lsp` inside the app-data
directory (`%LOCALAPPDATA%` on Windows, `~/Library/Application Support` on
macOS), and reloads itself about a second after you save, or immediately with
`RIBBONRELOAD`.

```lisp
(defun zephyr-ribbon ()
  (zr-ribbon
    (zr-menubar
      (list (zr-menu "File"
              (list (zr-item "NEW" "New" nil)
                    (zr-item "OPEN" "Open..." nil)))))
    (zr-tabs
      (list (zr-tab "Home"
              (list (zr-panel "Draw"
                      (list (zr-big   "LINE"   "Line"   "line" nil)
                            (zr-small "CIRCLE" "Circle" "circle"
                              (list (zr-enable (zr-sel 1))))))))))))
```

Any registered command can be used, including your own `c:` routines
(`(zr-big "MYTOOL" "My Tool" nil nil)`). Items can be enabled/checked from
declarative predicates — `(zr-sel n)`, `(zr-nocmd)`, `(zr-cmd "TRIM")`,
`(zr-undoable)`, `(zr-redoable)`, `(zr-dirty)`, `(zr-var "GRIDMODE" 1)`,
`(zr-tabcount n)` — and labels interpolate system variables
(`"Layer: %CLAYER%"`). The shipped file documents every helper at the top; a
broken definition leaves the previous one live and prints the error.

## AI control: live-app MCP server

The running app can host a local MCP server for AI-driven CAD work: the agent
creates geometry with AutoLISP, sees deterministic thumbnails back, and iterates
— all against the live drawing. No screen scraping, no synthetic mouse input.

Run the app with `--mcp-port` (any free localhost port, e.g. `17813`); the
server binds localhost only and exposes `POST /mcp` plus `GET /health`.
Repo-shipped configs attach Claude Code, Pi, OpenCode, Cursor, and VS Code
through `Tools/mcp-bridge.py`, which translates client stdio to `POST /mcp`.

Full setup is documented in
[`Engine/EngineAsBuilt/docs/mcp.md`](../Engine/EngineAsBuilt/docs/mcp.md).
