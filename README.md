<p align="center">
  <img src="packaging/icons/zephyr.svg" width="120" alt="Zephyr logo">
</p>

<h1 align="center">Zephyr</h1>

<p align="center">
  <strong>Native 120 FPS 2D CAD. Zero subscriptions.</strong><br>
  A free, open-source drafting app that opens real-world DWGs, keeps your AutoCAD muscle memory, and runs natively on macOS, Windows, and Linux.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-blue.svg" alt="License: GPL v3"></a>
  <a href="#download--install"><img src="https://img.shields.io/badge/platforms-macOS%20%7C%20Windows%20%7C%20Linux-lightgrey.svg" alt="Platforms: macOS, Windows, Linux"></a>
  <a href="https://github.com/joseph-montanez/zephyr/releases/tag/nightly"><img src="https://img.shields.io/github/v/release/joseph-montanez/zephyr?include_prereleases&label=nightly" alt="Latest nightly release"></a>
  <a href="https://joseph-montanez.github.io/zephyr/"><img src="https://img.shields.io/badge/website-zephyr-green.svg" alt="Zephyr website"></a>
</p>

<p align="center">
  <a href="https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-macOS-Universal.zip"><strong>Download for macOS</strong></a> ·
  <a href="https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Setup-Windows-x64.exe"><strong>Download for Windows</strong></a> ·
  <a href="https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-x64.AppImage"><strong>Download for Linux</strong></a><br>&nbsp;
  <a href="https://joseph-montanez.github.io/zephyr/">or pick your build on the auto-detecting download page</a>
</p>

![Zephyr screenshot](docs/uploads/zephyr.png)

<!-- Demo video wanted: a ~10 s looping MP4/GIF of a real DWG opening, smooth
     zoom/pan, snapping, and MEASUREGEOM or XREF in action. GitHub renders a
     dragged .mp4 natively — drop it at docs/uploads/demo.mp4 and embed it here. -->

## Why Zephyr?

| Feature | **Zephyr** | **AutoCAD LT** | **LibreCAD** | **QCAD Community** |
| --- | --- | --- | --- | --- |
| **Price** | **Free forever (GPL v3)** | $540–$840/yr | Free | Free (Pro paid for DWG) |
| **AutoLISP (Mac & Linux)** | **Yes (305 builtins)** | Blocked on Mac LT ($2k+/yr full AutoCAD) | No | JS only |
| **Rendering** | **120 FPS native GPU** (Metal / D3D12 / Vulkan) | DirectX / Metal | CPU / Qt | CPU / Qt |
| **DWG read/write** | **Yes** (native Swift codec, R12–R2018) | Yes | Limited / read-only | Paid Pro only |
| **XREFs (DWG, PDF, image)** | **Yes** (with clipping & fade) | Yes | No | Limited |
| **Bluebeam-measured PDF** | **Yes** (vector PDF 1.7 `/Measure`) | Yes | No | No |
| **Account / telemetry** | **None** | Required | None | None |

*Competitor cells are to the best of our knowledge as of December 2026 — please file an issue if one goes stale.*

### Escape the rent trap

AutoCAD LT costs **$540/yr** paid upfront, or **$840/yr** paid monthly — with aggressive marketing pushing 3-year lock-ins just to avoid price hikes, and the moment you stop paying you own nothing. Worse, AutoCAD LT on Mac completely blocks AutoLISP, so Mac drafters who need automation are forced up to full AutoCAD at over **$2,000/yr**. Zephyr is GPL v3: free to use, fork, and ship, on all three desktop OSes.

## Highlights

- **Opens and saves real client DWGs natively** — built-in pure-Swift DWG reader/writer (R12–R2018) works out of the box with no external converter (optional ODA fallback via `DWGBACKEND`). MText formatting, SHX shape fonts, NURBS splines, dimensions, hatches, and title blocks all render correctly. No raw escape codes leaking into labels, no flattened curves. R2007 DXF round-trips, including layer transparency (group code 440).
- **Your muscle memory survives** — `L`, `PL`, `C`, `REC`, `M`, `O`, `TR`, `J` all work. Command palette with fuzzy autocomplete, polar tracking, object snap tracking (OTRACK), extension snaps, direct distance entry, and grips.
- **AutoLISP on every OS, and a ribbon you can rewrite** — 305 builtins on macOS, Windows, and Linux, running your existing `.lsp` routines. The entire ribbon and menu bar live in an editable `ribbon.lsp` that reloads about a second after you save — add your own `c:` routine as a button with one line:

  ```lisp
  (zr-big "MYTOOL" "My Tool" nil nil)
  ```

  Full guide: [docs/AUTOLISP.md](docs/AUTOLISP.md).
- **Real XREFs and Bluebeam-ready PDFs** — attach DWG/DXF drawings, images, and PDF pages as live references with clipping, fade control (`XDWGFADECTL`), and background change detection. Export vector PDF 1.7 carrying a `/Measure` calibration dictionary that Bluebeam Revu can take quantities straight from. Details: [docs/XREFS.md](docs/XREFS.md).
- **Multi-monitor floating windows and split panes** — `TABWINDOW` floats a drawing to its own OS window for a second monitor; `VSPLIT`/`HSPLIT` tile panes side by side, each with its own pan/zoom and Model/layout view. Full reference: [docs/COMMANDS.md](docs/COMMANDS.md).
- **Zero telemetry, AI-controllable, self-updating** — no account, no email gate, no phone-home. Run with `--mcp-port` to drive the live drawing from an AI agent ([setup guide](Engine/EngineAsBuilt/docs/mcp.md)), and `CHECKUPDATE` pulls newer builds from GitHub Releases.

## Download & Install

Three clicks above cover the common cases. Every build, plus distro notes, lives below.

<details>
<summary><strong>All nightly builds (updated on every push) + Linux distro notes</strong></summary>

| Platform | Architecture | Download |
|---|---|---|
| macOS 12+ | Universal (Apple Silicon & Intel) | [Zephyr-macOS-Universal.zip](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-macOS-Universal.zip) |
| Windows 10+ | ARM64 (Snapdragon / Surface) | [Zephyr-Windows-arm64.zip](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Windows-arm64.zip) |
| Windows 10+ | x64 | [Zephyr-Windows-x64.zip](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Windows-x64.zip) |
| Windows 10+ (installer) | ARM64 (Snapdragon / Surface) | [Zephyr-Setup-Windows-arm64.exe](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Setup-Windows-arm64.exe) |
| Windows 10+ (installer) | x64 | [Zephyr-Setup-Windows-x64.exe](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Setup-Windows-x64.exe) |
| Linux (AppImage) | x64 | [Zephyr-Linux-x64.AppImage](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-x64.AppImage) |
| Linux (AppImage) | ARM64 | [Zephyr-Linux-arm64.AppImage](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-arm64.AppImage) |
| Linux (Flatpak) | x64 | [Zephyr-Linux-x64.flatpak](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-x64.flatpak) |
| Linux (Flatpak) | ARM64 | [Zephyr-Linux-arm64.flatpak](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-arm64.flatpak) |
| Linux (Portable ZIP, glibc 2.35+) | x64 | [Zephyr-Linux-x64.zip](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-x64.zip) |
| Linux (Portable ZIP, glibc 2.35+) | ARM64 | [Zephyr-Linux-arm64.zip](https://github.com/joseph-montanez/zephyr/releases/download/nightly/Zephyr-Linux-arm64.zip) |
| Linux (Snap) | x64 | [zephyr_1.0_amd64.snap](https://github.com/joseph-montanez/zephyr/releases/download/nightly/zephyr_1.0_amd64.snap) |
| Linux (Snap) | ARM64 | [zephyr_1.0_arm64.snap](https://github.com/joseph-montanez/zephyr/releases/download/nightly/zephyr_1.0_arm64.snap) |

*Note: the Windows installers are currently unsigned, so SmartScreen will warn on first run — choose "More info" → "Run anyway". The portable zips need no install.*

| Format | Compatible distributions & versions | How to run / install |
|---|---|---|
| **Flatpak** | **Any Linux distribution with Flatpak installed**<br>• Ubuntu (all supported releases)<br>• Debian 11/12+<br>• Fedora (all releases)<br>• Arch Linux / Manjaro<br>• openSUSE Leap & Tumbleweed<br>• RHEL / Rocky / AlmaLinux 8/9+<br>• Linux Mint & Pop!_OS | `flatpak install --user <file>.flatpak`<br>`flatpak run com.zephyr.cad` |
| **AppImage** | **Any Linux distribution with `glibc >= 2.35`**<br>• Ubuntu 22.04 LTS (Jammy) & 24.04 LTS (Noble)+<br>• Debian 12 (Bookworm) & 13 (Trixie)<br>• Fedora 37+ (including 38, 39, 40, 41+)<br>• Linux Mint 21+ & Pop!_OS 22.04+<br>• Arch Linux / Manjaro (all rolling)<br>• openSUSE Leap 15.5+ & Tumbleweed | `chmod +x <file>.AppImage`<br>`./<file>.AppImage` |
| **Snap** | **Any Linux distribution with `snapd`**<br>• Ubuntu (pre-installed)<br>• Debian, Fedora, Arch, openSUSE with `snapd` installed | `sudo snap install --dangerous <file>.snap`<br>(see [DEVELOPMENT.md](DEVELOPMENT.md#4-snap-packaging)) |
| **Portable ZIP** | **Distributions with `glibc >= 2.35`**<br>• Portable directory; requires host graphics/audio drivers | Extract and execute `./Zephyr` |

</details>

## Documentation

- [Command reference](docs/COMMANDS.md) — every command, alias, and option (`OFFSET`, `VPORTS`, arrays, views, layers, settings).
- [External references](docs/XREFS.md) — attaching, paths, statuses, clipping, and system variables.
- [AutoLISP + ribbon + MCP](docs/AUTOLISP.md) — 305 builtins, the hackable `ribbon.lsp`, and the live-app MCP server.
- [Building from source](DEVELOPMENT.md) — macOS, Windows, and Linux compile scripts.

## Tech stack & roadmap

- **Language:** Swift (~284k lines, excl. blanks/comments). **UI:** ImGui on the SDL3 GPU backend. **License:** GPL v3.
- **GPU:** Metal on macOS, Direct3D 12 on Windows, Vulkan on Linux — one Swift rendering pipeline with MSAA, GPU picking, and a BVH spatial index. No Qt/OpenGL legacy stack.
- **I/O:** Native pure-Swift DWG codec (R12–R2018 read/write, ported from [acadrust](https://github.com/hakanaktt/acadrust) / [ACadSharp](https://github.com/DomCR/ACadSharp); optional ODA FileConverter fallback via `DWGBACKEND`) and DXF via a native Swift port of libdxfrw. PDF export via PDFium (Windows/Linux) and PDFKit (macOS); SHX fonts via a custom byte-code interpreter; zstd compression via zlib-ng.
- **Roadmap:** parametric constraints solver, in-place `REFEDIT`, DWF/DGN underlay rendering, Tier-2 AutoLISP (DCL dialogs, reactors, VLA/VLAX), and Web (SDL3 WebGPU) plus iOS/Android targets.

## More open-source CAD & legal

Other great open-source CAD tools worth trying: **QCAD**, **LibreCAD**, **FreeCAD**, **SolveSpace**, **Open CAD Studio**, **Open 2D Studio**, **CADCraft**, and **DraftCraft**. Zephyr exists alongside these community solutions as a performance-oriented alternative with a single native GPU pipeline on all three OSes.

[Development Setup](DEVELOPMENT.md) · [Issues](https://github.com/joseph-montanez/zephyr/issues)

> AutoCAD and DWG are registered trademarks of Autodesk, Inc. Zephyr is an independent application and is not affiliated with, sponsored by, or endorsed by Autodesk.
