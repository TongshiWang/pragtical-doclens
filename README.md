# pragtical-doclens

**English** | [简体中文](README.zh-CN.md)

[![Pragtical mod-version](https://img.shields.io/badge/Pragtical-mod--version%203-3574F0.svg)](https://pragtical.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**DocLens** is a lightweight, dual-mode viewer plugin for [Pragtical](https://pragtical.dev/) that lets you read **Word (`.docx`, `.doc`)** and **PDF (`.pdf`)** files directly inside editor tabs — with two complementary viewing lenses and configurable startup defaults:

1. **Reading Mode (Pure Lua + Native `MarkdownView`)**:
   - Instant startup (~150–200 ms), zero Chromium/CEF overhead, automatic dark/light theme matching, word wrapping in split panes, text selection/copy, outline headings (including `w:outlineLvl` & `basedOn` chains), lists, tables, embedded images, and an optional **Revisions & Comments** toggle (`{++ins++}`, `{--del--}`, `[cN]`, `[fn:N]`).
   - Detects merged/nested tables cleanly and suggests switching to Exact Layout Mode when full table geometry matters.
2. **Exact Layout Mode (Zero-CEF High-Fidelity Multi-Page Canvas)**:
   - Renders genuine Word / WPS / LibreOffice pagination, headers/footers, merged cells, formulas, and `.pdf` pages into cached HiDPI images (`Windows.Data.Pdf` natively on Windows 10/11; `pdftoppm`/`mutool` on Linux/macOS) displayed in a smooth, zoomable multi-page Pragtical canvas view.
   - Cache keyed by `path + mtime + size` makes repeat switches instantaneous.

---

## Startup & OS Default Mode Configuration

Configure how documents open in **Tools > Settings > Plugins > DocLens**:

- **Default View Mode (`default_mode`)**:
  - `Reading Mode` *(default)* — Fast theme-aware flow reading
  - `Exact Layout Mode` — High-fidelity paginated view
  - `Remember Last Used Mode` — Reuses whichever mode you switched to last
- **OS "Open With" / Double-Click Mode (`os_open_mode`)**:
  - `Follow Default View Mode` *(default)*
  - `Reading Mode` — Always open OS-launched `.docx`/`.doc` files in Reading Mode
  - `Exact Layout Mode` — Always open OS-launched files directly in Exact Layout Mode (while keeping in-editor opens fast in Reading Mode, or vice versa)
  - `Remember Last Used Mode`

---

## Shortcuts & Commands

| Shortcut | Command | Scope |
| :--- | :--- | :--- |
| `Ctrl+Shift+M` | Toggle Reading ↔ Exact Layout Mode | DocLens view |
| `Ctrl+Alt+R` | Toggle Tracked Revisions & Comments (Reading Mode) | DocLens view |
| `Ctrl+=` / `Ctrl+-` / `Ctrl+0` | Zoom In / Out / Fit Width | Exact Layout Mode |
| `PageDown` / `PageUp` | Next Page / Previous Page | Exact Layout Mode |
| `F5` | Reload & clear view cache for current file | DocLens view |

---

## Installation

### Method 1: PowerShell Installer (Windows)

```powershell
.\install.ps1
# Optional: also add .docx / .doc / .pdf to Windows "Open with" & Default Apps for Pragtical
.\install.ps1 -RegisterAssociations
```

### Method 2: Manual Install

Copy `plugins/doclens/` into `<USERDIR>/plugins/doclens/` and restart Pragtical.

---

## Platform Support

| Feature | Windows 10 / 11 | Linux / macOS |
| :--- | :--- | :--- |
| Reading Mode (`.docx`) | Pure Lua + `tar` (0 extra dependencies) | Pure Lua + `unzip`/`tar` |
| Exact Layout (`.docx` / `.doc`) | Microsoft Word COM / WPS COM / LibreOffice + WinRT PDF | LibreOffice + `pdftoppm` or `mutool` |
| Native `.pdf` Viewing | Built-in WinRT `Windows.Data.Pdf` (0 downloads) | `pdftoppm` or `mutool` |

---

## License

[MIT License](LICENSE)
