# Zephyr External References (XREFs)

Attach DWG/DXF drawings, raster images, and PDF pages as live references.
For commands in general, see [COMMANDS.md](COMMANDS.md). For the pitch, see
the [README](../README.md).

- **Block edit in-place** (`BEDIT` / `BE`) — enter block editor with green banner and titlebar indicator. Save/Discard/Cancel dialog on close.
- **BCLOSE** — close block editor with save confirmation prompt.
- **BLOCKS panel** — block library with preview and Insert.
- **SIMPLIFY** — swaps heavy blocks for bounding-box stand-ins during pan/zoom.
- **MAKE BLOCK** — `BLOCK` / `BMAKE` to create a new block from selected entities.

| Command | Alias | Description |
|---|---|---|
| INSERT | `I`, `-INSERT` | Insert an existing block, or a whole DWG/DXF/EAB file as an embedded block copy |
| ATTACH | | Attach a drawing, raster image, or PDF as a live reference (routes by file type) |
| XATTACH | `XA` | Attach a DWG/DXF drawing as an xref — Attachment or Overlay |
| IMAGEATTACH | | Attach a raster image (PNG, JPG, GIF, BMP, …) as a live reference |
| PDFATTACH | | Attach one page of a PDF as a live underlay |
| -ATTACH | | Command-line attach: path → (page) → insertion point → scale → rotation; `?` at the page prompt lists the page count |
| XREF | `ER`, `EXTERNALREFERENCES` | External References palette — every drawing, image, and PDF reference with live status |
| -XREF | | Command-line xref manager: `?/Bind/Attach/Detach/Reload/Unload/Load/Path` |
| XBIND | | Bind one xref-dependent layer (`Xref\|Layer`) into the host |

## How references work

- **Attachment vs Overlay** — Attached drawings travel with the host when the host is itself referenced elsewhere; overlays don't. Nested overlays show as *Orphaned*, reference cycles as *Circular*.
- **Paths** are saved per `REFPATHTYPE` (default `1` = relative to the host drawing). Resolution follows AutoCAD's search order: the saved path, relative to the immediate host, the drawing folder, then configured support search paths. Windows paths degrade gracefully to a filename search on macOS/Linux.
- **Statuses** in the palette match AutoCAD's vocabulary: Loaded, Unloaded, Not Found, Unresolved, Orphaned, Unreferenced, Needs Reloading — plus Zephyr's Circular and Over Budget. Changed source files are detected in the background and flagged Needs Reloading; the status bar shows `XREF ⚠`.
- **Delete ≠ Detach.** Deleting a placed instance leaves the reference definition in the list as *Unreferenced* (that's AutoCAD behavior too). **Detach** (palette or `-XREF`) removes the definition and all its placements. **Bind** makes a drawing permanent (`BINDTYPE 0` keeps `Name$0$Symbol` names, `1` merges like INSERT); **Embed** does the same for an image or PDF.
- **Layers** from a referenced drawing appear as `XrefName|Layer` and behave like normal layers (freeze/off/opacity). `VISRETAIN` controls whether host overrides survive a reload. Xref geometry is dimmed by `XDWGFADECTL` (default 50) so host work stays readable.
- **Loading is async and capped** — up to 32 loaded drawing xrefs, nesting depth 16, and 5M total primitives per tab (set `XLOADCTL` to `0` to disable the caps). Loading never dirties the drawing and never enters undo. Images/PDFs share a decoded-pixel budget.
- **Clipping** — `CLIP` works on xrefs, images, and PDF underlays, and clips print to PDF correctly.

| System variable | Default | Meaning |
|---|---|---|
| `REFPATHTYPE` | `1` | Saved path kind for new references: `0` none (filename only), `1` relative, `2` full |
| `VISRETAIN` | `1` | `1` keep host layer overrides on reload, `0` reset to the referenced file's layer states |
| `BINDTYPE` | `0` | Bind mode: `0` Bind (`$0$` names), `1` Insert (merge, host wins) |
| `XDWGFADECTL` | `50` | Xref fade percent, `0`–`90` (display only) |
| `XREFNOTIFY` | `1` | Background change detection for referenced files |
| `XLOADCTL` | `2` | `0` disables the load caps; `1`/`2` keep them |

Not yet: `REFEDIT` in-place editing of a referenced drawing (Bind or open the file instead), DWF/DGN underlays (they parse but don't render), and on-zoom re-rendering of PDF pages (fixed rasterization DPI). Two AutoCAD caveats apply as usual: AutoCAD displays only **DWG** xrefs — a DXF target must be converted to DWG first (saving as DWG warns you) — and the unloaded state is remembered only in EAB files, not in DWG/DXF.
