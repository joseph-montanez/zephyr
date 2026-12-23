# Zephyr Command Reference

Full command tables for Zephyr. For the pitch, see the [README](../README.md).
For external references, see [XREFS.md](XREFS.md). For scripting, see
[AUTOLISP.md](AUTOLISP.md).

## Drawing Commands

| Command | Alias | Description |
|---|---|---|
| LINE | `L` | Line segments |
| POLYLINE | `PL` | Multi-vertex polylines with arc segments |
| CIRCLE | `C` | Center-radius circles |
| ARC | `A` | 3-point arcs |
| RECTANGLE | `REC` | Axis-aligned rectangles |
| ELLIPSE | `EL` | Ellipses and elliptical arcs |
| HATCH | `H` | Boundary hatches with pattern fill |
| SPLINE | `SPL` | NURBS splines |
| RAY | `R` | Infinite construction rays |
| TEXT | `T` | Multi-line text with font selection, height, rotation, alignment, column width |
| IMAGE | `IMG` | Embedded raster image placement (PNG, JPG, etc.) — use `IMAGEATTACH` for a live reference |
| PDFIMPORT | `PDFI` | Embed a PDF page as raster/vectors — use `PDFATTACH` for a live underlay |
| TABLE | `DT` | Insert a configurable data table with rows and columns |
| MEASURE | | Place points or blocks at measured intervals along an object |
| DIVIDE | `DIV` | Place points or blocks at equal divisions along an object |

## File Commands

| Command | Alias | Description |
|---|---|---|
| NEW | `N` | Create a new blank drawing in a new tab |
| OPEN | | Open a DXF, DWG, or EAB file in a new tab |
| CLOSE | | Close the active drawing tab |
| CLOSEALL | | Close all open drawing tabs |
| CLOSEALLOTHERS | | Close all tabs except the active one |
| SAVE | `QSAVE` | Save the current drawing to its file |
| SAVEAS | | Save the current drawing as a new file |
| PDFEXPORT | `EXPORTPDF` | Export the current drawing to a PDF file |
| DWGBACKEND | `DWGIO` | Switch DWG I/O between the default built-in native codec (`Native`) and the optional ODA FileConverter (`ODA`), reloading the active DWG tab |
| INSTALLODA | `ODAINSTALL` | Optional: download and install ODA FileConverter if you want the `ODA` DWG backend fallback |

## Tabs, Windows & Split Views

| Command | Alias | Description |
|---|---|---|
| TABLEFT | `TABL` | Move the active tab one position left |
| TABRIGHT | `TABR` | Move the active tab one position right |
| TABWINDOW | `TABW`, `FLOAT` | Float the active tab into its own OS window |
| TABDOCK | `TABD`, `DOCK` | Dock the active floating tab back into the main window |
| FILETAB | | Show the file tab bar |
| FILETABCLOSE | | Hide the file tab bar |
| VPORTS | | Manage split panes: `VPORTS 2V`, `2H`, `SINGLE`, `JOIN`, `TOGGLE`, or `?` |
| VSPLIT | | Split the focused pane side-by-side |
| HSPLIT | | Split the focused pane stacked |
| UNSPLIT | `CLOSESPLIT` | Remove all splits, keeping the focused pane |
| CLOSEPANE | | Close the focused pane |
| VPMAX | | Maximize the focused pane (arrangement is saved) |
| VPMIN | | Restore the split arrangement saved by VPMAX |

### Working with tabs

- Click a file tab to activate that drawing. Drag it left or right to reorder it, or drag it out of the main window to float it.
- `TABLEFT`/`TABL` and `TABRIGHT`/`TABR` move the active tab one slot. Moving a tab does not change which drawing is active.
- `Ctrl+Tab` and `Ctrl+Shift+Tab` cycle open drawings, including drawings hosted in floating windows.
- Dirty drawings keep their unsaved marker and save/discard confirmation. `CLOSE` still closes the active drawing; it is not the same as closing a float window (below).
- `FILETAB` and `FILETABCLOSE` show or hide the file-tab bar. The file-tab bar itself remains in the main window; floated drawings do not get a second copy of it.

### Floating a drawing into an OS window

`TABWINDOW` (`TABW` or `FLOAT`) moves the active drawing into a true SDL/OS window with its own native title bar, so it can be moved to another monitor. Running the command again for an already floated drawing raises its window. You can pan, zoom, select, edit, use commands, and edit blocks in the float window. Click, mouse-wheel, pen, and keyboard input in a window activates the drawing it hosts; merely hovering over it does not steal activation.

`TABDOCK` (`TABD` or `DOCK`) returns the active floating drawing to the main tab bar at its existing tab-order position. The float window's OS close box also docks it. It never closes the drawing, so unsaved work is not lost. Up to four drawings can be floated at once. All windows belong to one Zephyr process and share one active drawing and editing session at a time, while inactive windows continue to show their hosted drawing, cursor, hover, and stored selection.

### Splitting the main window

`VSPLIT` splits the focused main pane side-by-side; `HSPLIT` stacks it. Repeating either command splits the newly focused pane again, creating a nested arrangement. New panes start at 50/50. Drag a divider to resize (minimum pane size: 80 points).

When another docked drawing is available, a new pane shows the next docked drawing. When only one docked drawing is available, the new pane shows the same drawing, AutoCAD-viewport style. Click a pane to focus it and activate its drawing. Click a file tab while split to bring that drawing into the focused pane. Each pane remembers its own pan/zoom/rotation and its Model or paper-layout view for the drawing it shows, so one pane can show `Model` while another shows `Layout1`, or two panes can compare different drawings.

`CLOSEPANE` joins away the focused pane. `UNSPLIT` and `VPORTS SINGLE` collapse to the focused pane and remember the arrangement. `VPMAX` does the same as a maximize step, `VPMIN` restores the remembered arrangement, and `VPORTS TOGGLE` switches between single and split. `VPORTS ?` lists the current panes in command output and marks the focused pane with `*`. Bare `VPORTS` prints the accepted options and the current layout; Zephyr's compact forms are `VPORTS 2V` and `VPORTS 2H`.

### AutoCAD compatibility

| Area | AutoCAD behavior | Zephyr behavior |
|---|---|---|
| File-tab visibility | `FILETAB` / `FILETABCLOSE` | Same command names and purpose. |
| Tiled viewports | `VPORTS` creates multiple model-space views of one drawing. | Same-drawing panes are supported, and panes may also show different drawings. Supported options are `2V`, `2H`, `SINGLE`, `JOIN`, `TOGGLE`, and `?`. AutoCAD named configurations (`SAVE`/`RESTORE`/`DELETE`) and preset 3/4 arrangements are not implemented yet. |
| Maximize a viewport | `VPMAX` / `VPMIN` expand and restore a layout viewport for model-space editing. | The names are reused for Zephyr split panes: maximize the focused pane, then restore the saved pane tree. This is not paper-space `MSPACE` editing. |
| Drawing layouts | Model/layout tabs and the full `LAYOUT` management command. | Model/layout tabs switch views. `MODEL`, `SHEET`/`LAYOUT`, `VIEW`, `NEXTVIEW`, and `PREVIOUSVIEW` are selectors for imported Model/paper views; they do not implement AutoCAD layout creation/copy/rename options or `MSPACE`/`PSPACE`. |
| Tab order and floating | File tabs and document-window workflows vary by AutoCAD version. | `TABLEFT`, `TABRIGHT`, `TABWINDOW`, and `TABDOCK` (with the `TABL`/`TABR`/`TABW`/`TABD` aliases) are Zephyr command names. Drag-to-reorder and drag-out-to-float provide the pointer workflow. |
| Drawing activation | One current drawing/viewport receives editing input. | Exactly one tab and, when split, one focused pane is active across the main and float windows. Direct interaction activates the clicked window/pane. |

Dialogs are parented to the window hosting the active drawing where the platform supports it. Tab-close confirmations surface in the main window, where the file tabs live. Split layouts and floated positions are session state; they are not saved as named viewport configurations yet.

## Dimension Commands

| Command | Alias | Description |
|---|---|---|
| DIMLINEAR | `DLI` | Horizontal/vertical dimension between two points |
| DIMALIGNED | `DAL` | Dimension parallel to the measured distance |
| DIMANGULAR | `DAN` | Angle dimension between two lines or an arc |
| DIMARC | `DAR` | Arc length dimension along a curve |
| DIMRADIUS | `DRA` | Radius dimension for arcs/circles |
| DIMDIAMETER | `DDI` | Diameter dimension for arcs/circles |
| DIMORDINATE | `DOR` | X or Y ordinate dimension from a UCS origin |
| DIMJOGGED | `DJO` | Jogged radius dimension (for large radii) |

## Leader Commands

| Command | Alias | Description |
|---|---|---|
| LEADER | `LEAD` | Create a leader line with annotation |
| QLEADER | `LE` | Quick leader — specify points then text |
| MLEADER | `MLD` | Create a multileader object |
| MLEADEREDIT | `MLE` | Edit multileader content and properties |
| MLEADERALIGN | `MLA` | Align selected multileaders |
| MLEADERCOLLECT | `MLC` | Collect multileaders into a group |
| MLEADERSTYLE | `MLS` | Create and manage multileader styles |

## Edit & Modify

| Command | Alias | Description |
|---|---|---|
| JOIN | `J` | Join collinear/contiguous entities — lines and arcs auto-convert to NURBS splines for joining |
| TRIM | `TR` | Trim to cutting edges |
| SPLINEEDIT | `SPE` | Edit splines: convert to polyline, close, reverse, insert knot, join |
| MATCHPROP | `MA` | Format painter — copy layer, color, weight, and linetype from source to destinations |
| DDEDIT | `ED` | Edit text and attributes in-place via text editor dialog |
| ARRAY | `AR` | Create a rectangular, polar, or path array |
| CLEANSPECKLES | `CS` | Sample-and-erase speckle artifacts from scanned drawings |
| MEASUREGEOM | `MEA` | Quick Measure — hover to raycast orthogonal distances |
| ERASE | `E` | Delete selected entities |
| COPY | `CO` | Duplicate selected entities in-place |
| BRINGTOFRONT | `BTF` | Move selected entities to front of draw order |
| SENDTOBACK | `STB` | Move selected entities to back of draw order |
| BRINGABOVEOBJECTS | `BAO` | Place selection above a picked reference entity |
| SENDUNDEROBJECTS | `SUO` | Place selection under a picked reference entity |
| TEXTTOFRONT | `TTF` | Bring all text, dimensions, and leaders to front |
| HATCHTOBACK | `HTB` | Send all hatches and solid fills to back |
| FILLET | `F` | Round corners between objects using an exact tangent arc |
| CHAMFER | `CHA` | Bevel corners between two objects |
| OFFSET | `O` | Parallel copy at a distance or through a point — Through, Erase, Layer, and Multiple options |
| ALIGN | `AL` | Align objects by matching two pairs of source/destination points (move, rotate, optionally scale) |
| TORIENT | `TO` | Rotate text individually to an absolute or most-readable angle |

### Offset

`OFFSET` (`O`) makes a parallel copy of one object at a time, then loops back for the next object until Enter or Esc.

1. **Specify the distance** — type a value, press Enter to reuse the last distance, or pick two points and Zephyr uses the distance between them. A live preview follows the cursor once an object is picked.
2. **Select object to offset** — lines, rays, circles, arcs, ellipses, splines, and polylines (arc/bulge segments included). Block references, text, hatches, leaders, and dimensions cannot be offset.
3. **Pick a point on the side** to place the copy.

Options at the distance prompt, AutoCAD-style:

- **Through (`T`)** — skip the distance; the copy passes through the point you pick.
- **Erase (`E`)** — delete the source object after offsetting (Yes/No, default No).
- **Layer (`L`)** — `Source` (default) keeps the original layer and color; `Current` places copies on the active layer with BYLAYER color.

At the side prompt, **Multiple (`M`)** offsets the same object repeatedly with each click, **Undo (`U`)** reverts the last offset without leaving the command, and **Exit (`E`)** ends it. Ellipses and splines offset to splines, as in AutoCAD.

`OFFSETGAPTYPE` controls outside corners when offsetting polylines: `0` extends segments to sharp corners (default), `1` rounds corners with an arc whose radius equals the offset distance, `2` chamfers them. Inside corners always trim to the intersection. The last distance is remembered as the next default; from AutoLISP both settings are the `OFFSETDIST` (`-1` means Through is the default) and `OFFSETGAPTYPE` system variables.

## Array Commands

| Command | Alias | Description |
|---|---|---|
| ARRAY | `AR` | Create a rectangular, polar, or path array |
| ARRAYRECT | `ARRAYR` | Create an associative rectangular array |
| ARRAYPOLAR | `ARRAYP` | Create an associative polar array |
| ARRAYPATH | `ARRAYPA` | Create an associative path array |
| ARRAYEDIT | | Select and edit an associative array |
| ARRAYCLOSE | | Close array editing or source-edit mode |
| -ARRAYCLOSE | | Close array source editing from command line (`[Yes\|No]`) |
| ARRAYCLASSIC | | Create a legacy non-associative rectangular or polar array |
| -ARRAY | | Create a non-associative rectangular or polar array from prompts |
| ARRAYASSOCIATIVITY | | Set whether new arrays are associative (`[0\|1]`) |
| ARRAYEDITSTATE | | Display whether array source editing is active |
| ARRAYTYPE | | Set the default array type (`[0\|1\|2]`: rectangular, path, polar) |
| EXPLODE | `X` | Break compound objects into component elements |
| GROUP | `G` | Create a lightweight named or unnamed object group |
| UNGROUP | | Disassociate objects from a group (`[Name\|All]`) |

## Clipboard (Copy/Paste)

| Command | Description |
|---|---|
| COPYCLIP | Copy selected entities to clipboard |
| COPYBASE | Copy selected entities with a specified base point |
| PASTECLIP | Paste clipboard entities at viewport center |
| PASTEORIG | Paste clipboard entities at original coordinates |
| PASTEBLOCK | Paste clipboard entities as a new block |

## Tool Modes

SELECT, MOVE, ROTATE, SCALE, PAN, ZOOM

## View Commands

| Command | Alias | Description |
|---|---|---|
| ZOOM | `Z` | AutoCAD-style ZOOM with sub-commands: All, Center, Dynamic, Extents, Left, Previous, Right, Scale, Object, Window, Realtime |
| ZOOMEXTENTS | `ZOOME` | Zoom to fit all entities |
| PAN | `P` | Click-and-drag pan (hand cursor mode) |
| -PAN | | Pan by displacement vector |
| DVIEW | `DV` | Dynamic view twist (rotate the 2D view angle) |
| PLAN | | Reset view rotation to standard orientation |
| VIEW | `VIEWS` | List, select, or cycle model and sheet views |
| SHEET | `LAYOUT` | Select or cycle imported DXF sheet layouts |
| MODEL | `2DVIEW` | Switch to the DXF 2D model-space view |
| NEXTVIEW | `VIEWNEXT` | Switch to next model or sheet view |
| PREVIOUSVIEW | `PREVVIEW`, `VIEWPREV` | Switch to previous model or sheet view |
| SELECTALL | `SELALL` | Select all entities in the active layer |
| VPORTS | | Split the main view into tiled panes showing different tabs (`2V`, `2H`, `SINGLE`, `JOIN`, `TOGGLE`, `?`) |
| VPMAX / VPMIN | | Maximize the focused pane / restore the saved arrangement |
| AUTOCONTRAST | `TRUECOLORCONTRAST`, `CONTRAST` | Toggle viewport auto-contrast adjustment for 24-bit TrueColors and gradients (`ON`/`OFF`, default `ON`). Preserves contrast for standard ACI colors |

## Ribbon Commands

| Command | Alias | Description |
|---|---|---|
| RIBBON | | Show or hide the ribbon (a dockable window; position persists) |
| RIBBONCLOSE | | Hide the ribbon |
| RIBBONMODE | | Switch presentation: `RIBBONMODE menu`, `labels`, or `full`; bare Enter reports the current mode |
| RIBBONRELOAD | | Re-read the AutoLISP ribbon definition (`lisp/ribbon.lsp`) |

The ribbon's contents are **defined in AutoLISP**, not in the binary — see [AUTOLISP.md](AUTOLISP.md).

## Update Commands

| Command | Alias | Description |
|---|---|---|
| CHECKUPDATE | `CHECKFORUPDATES`, `UPDATECHECK` | Check GitHub Releases for a newer Zephyr build (with UI prompt) |
| -CHECKUPDATE | | Check for updates and report to the command line only |

## Snap Engine

9 anchor types with two-tier filtering (AABB proximity → exact distance):
center, vertex, midpoint, insertion point, quadrant, nearest, perpendicular, tangent, intersection

## Tracking

- **Ortho mode (F8)** — Hard-constrain cursor to cardinal axes (0°/90°/180°/270°) from the reference point. Works with direct distance entry — type a number during MOVE to move precisely along the ortho axis.
- **Polar tracking** at configurable angle increments (`POLARANG`)
- **Object snap tracking (OTRACK)** from acquired points (500ms dwell)
- **Extension snapping** along existing geometry
- **Snap angle** (`SNAPANG`) sets crosshair and ortho rotation angle
- **Direct distance entry** — during MOVE/COPY, type a distance and press Enter to move exactly that far along the current direction. Works with ortho, polar, OTRACK, and extension snaps — the ghost preview and tracking line always follow the active snap direction.
- Toggle via `POLAR`, `OTRACK`, `EXTENSION`, `ORTHO` commands or `F8` (ortho)

## Grips

Per-vertex grips on polylines and polygons. Corner, center, midpoint, and rotation grips on selection bounding boxes. Configurable limits: `SETTINGSGRIPOBJECTMAX` (entity count threshold, default 100) and `SETTINGSGRIPMAX` (total grip squares drawn, default 1000).

## Display & Theme

- **Dark/Light theme** toggle (`THEME` command, or the View ribbon's Display panel).
- **Background color** — settable via `SET-BACKGROUND <hex|ACI>`.
- **Auto-contrast toggle** — `AUTOCONTRAST [ON/OFF]` toggles viewport auto-contrast clamping for 24-bit TrueColors and gradient fills while preserving contrast adjustment for standard ACI 1–255 colors (persisted per document in `.eab`).
- **Display palette generation counter** ensures line colors update immediately on background/theme change without requiring a zoom.
- **Anti-aliased line rendering** toggle (`AALINES`/`AA`).
- **FPS counter** (`FPS` toggle, shown in titlebar).

## Grid

- Configurable grid with `GRID`, `GRID SPACING <value>`, `GRID ORIGIN <x> <y>`, `GRID SNAP` commands.

## Document Settings

| Command | Alias | Description |
|---|---|---|
| UNITS | `UNIT`, `DDUNITS` | Set or display the drawing base unit (mm, cm, m, in, ft, yd). Flows through to PDF `/Measure` dictionary for Bluebeam Revu, DXF `$INSUNITS`, and EAB file header. |
| SETUISCALE | `ZOOMUI`, `UISCALE` | Override UI zoom scale (e.g. `SETUISCALE 1.5` for 150%). `SETUISCALE AUTO` reverts to system DPI. Scales all UI elements including fonts. |
| STYLE | `ST` | Create, edit, and manage text styles (font file, height, width, oblique) |
| OFFSETGAPTYPE | | Polyline offset corner style for `OFFSET`: `0` extend (sharp corners), `1` fillet (arc radius = offset distance), `2` chamfer |
| LANGUAGE | `LANG` | Set the UI font glyph profile without translating UI text (e.g. `LANGUAGE cjk` for Chinese/Japanese/Korean glyphs) |

## Layers

- Full layer table with ACI color indexing.
- Per-layer line type, weight, and **opacity** (DXF group code 440, 0–100%).
- Layer opacity slider in the layer panel.
- Layer management commands: `LAYER NEW`, `LAYER DELETE`, `LAYER RENAME`, `LAYER ?` (alphabetical listing).
- **Sortable Layers panel** — Run `LAYERSORT` (for example `LAYERSORT COLOR DESC`, `LAYERSORT USED`, or `LAYERSORT REVERSE`) to sort by name, state, color, linetype, lineweight, opacity, plot, or used; it opens the Layers panel so the new order is visible. Repeating a key toggles direction. The panel also has **On/Color/Name** sort buttons, a **Sort** menu, and a name search box. Sort choice persists across sessions, not in the drawing.
- Layer move command (`LAYERMOVE` / `LM`) — modal dialog with filterable layer list.
- **Layer Properties Manager** — the Layers panel (`LA`/`LAYER`) shows global columns plus selected-viewport columns (`VP Freeze`, `VP Color`, `VP Linetype`, `VP Lineweight`, `VP Transparency`, `VP Plot Style`) with per-row VP-frozen markers. Scope the grid with stored property filters, stored layer states, unreconciled-only, and VP-frozen-only; bulk-apply On/Off, Freeze/Thaw, Lock/Unlock, Plot/NoPlot, and VP Freeze/Thaw to the whole scope in one undo step. Pickers and dialogs cover color (ACI/RGB), linetype, lineweight, transparency, plot style, description, merge, delete (optionally erasing entities), a `LAYWALK` isolation walk, and a state manager with save/restore/delete, `LAYERP`, and reconcile-all. Rendering caps at 500 rows per group; the status bar flags unreconciled and VP-frozen layers.

## Native DWG Codec

Zephyr reads and writes DWG files natively in pure Swift (R12–R2018) with no external converter required. The codec lives in `Engine/EngineAsBuilt/Sources/ZephyrCore/DWG/` and is ported from [acadrust](https://github.com/hakanaktt/acadrust) / [ACadSharp](https://github.com/DomCR/ACadSharp) (see [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md)). If you ever want to A/B compare a drawing against the external ODA FileConverter, run `DWGBACKEND ODA` (or set `ZEPHYR_DWG_BACKEND=oda`) and switch back with `DWGBACKEND Native`.

## DXF Internals (SwiftDXFrw)

Zephyr's DXF pipeline runs entirely in Swift — a native port of [libdxfrw](https://github.com/LibreCAD/libdxfrw) that eliminates the C++ bridge and its ABI pitfalls. ~9.7k lines of Swift (excluding blanks/comments) across `DXFReader`, `DXFWriter`, `DXFEntity`, `DXFColorTable`, and `DXFTextCodec`. The port preserves every enhancement from the original C++ fork while adding Swift-native safety and cross-platform builds with zero C++ toolchain dependency.

| Feature | Description |
|---|---|
| **Layer transparency** | Reads DXF group code 440 (opacity 0–100%) and exposes per-layer transparency. Full round-trip support. |
| **Spline NURBS weights** | Parses rational NURBS weights (group 41) for each control point. Enables faithful rendering of weighted spline curves instead of flattening to uniform. |
| **Hatch gradient fills** | Decodes gradient fill sub-objects (codes 450–470) — linear, cylindrical, spherical, etc. Stores gradient name, angle, and two RGB colors per hatch. |
| **Attribute text & block attribute support** | `ATTRIB` and `ATTDEF` entity types with tag, flag, and text value extraction. Block inserts carry their full attribute payload. |
| **Background fill color** | Hatch background fill (ACI group 63) surfaced independently from pattern color, matching AutoCAD's background fill mechanic. |
| **Encoding/codec improvements** | Strips malformed `$DWGCODEPAGE` headers, auto-detects and sanitizes MText embedded objects, error recovery for charset conversion. Binary DXF sniffing with hex-dump diagnostics for bad input. |
| **Zero-C++ dependency** | Compiles on macOS, Windows, and Linux via Swift Package Manager. No vcpkg, no CMake, no iconv linkage — pure Swift with Foundation's encoding support. |
