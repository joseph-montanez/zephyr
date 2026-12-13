# Zephyr app icon

The logo is a bold block **Z** in drafting amber on a blueprint-navy badge,
with a CAD crosshair/snap mark knocked out of the diagonal and a faint
blueprint dot grid behind it. It evolves the original snap placeholder, so
the palette matches what Linux users already had.

## Source of truth

`generate_icons.py` defines the geometry once (256-unit space) and renders
every asset from it, SVG included, so files cannot drift apart. To change
the logo, edit the constants there, re-run, and commit the regenerated files:

```sh
pip install Pillow
python packaging/icons/generate_icons.py
```

## Generated assets and where CI bundles them

| Asset | Bundled by |
|---|---|
| `zephyr.ico` (16–256 px) | Windows: stamped into `Zephyr.exe` with rcedit (step 9a) and used as the Inno Setup icon (`SetupIconFile`). The step also stash/restore's the PE symbol table around rcedit (`packaging/windows/restore_pe_symbols.py`) — rcedit v2.0.0 corrupts lld-link (SwiftPM) exes otherwise |
| `AppIcon.iconset/` | macOS: `iconutil -c icns` → `Zephyr.app/Contents/Resources/AppIcon.icns`, referenced by `CFBundleIconFile` |
| `zephyr.svg`, `png/zephyr-<n>.png` | Linux: AppImage + Flatpak hicolor themes (16–512 px + scalable), `.DirIcon` |
| `zephyr.png` (512 px), `zephyr.svg` | Linux portable ZIP (for user-made launchers) |
| `snap/gui/zephyr.png`, `snap/gui/zephyr.svg` | Snap (`icon:` in `snap/snapcraft.yaml`); synced by the generator |
| `docs/assets/zephyr-logo.svg`, `zephyr-logo-512.png`, `apple-touch-icon.png`, `docs/favicon.ico` | Website (`docs/index.html` nav/hero/footer, favicon, `og:image`); synced by the generator because GitHub Pages only serves `docs/` |
| `zephyr.svg` | Repo `README.md` header (referenced in place, no copy needed) |

The Windows workflow fails fast if `zephyr.ico` is missing, and the icon
step verifies the stamp actually landed in the exe's version info.
