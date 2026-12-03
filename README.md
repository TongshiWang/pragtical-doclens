# pragtical-doclens

**English** | [简体中文](README.zh-CN.md)

[![Pragtical mod-version](https://img.shields.io/badge/Pragtical-mod--version%203-3574F0.svg)](https://pragtical.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**DocLens** is a lightweight, dual-mode document viewer plugin for [Pragtical](https://pragtical.dev/) that lets you read **Word (`.docx`, `.doc`)** and **PDF (`.pdf`)** files directly inside editor tabs — with two complementary viewing lenses, anchor-based cross-mode scroll synchronization, and configurable startup defaults:

1. **Reading Mode (Pure Lua + Native `MarkdownView`)**:
   - Fast pure-Lua startup (zero Chromium/CEF overhead), automatic dark/light theme matching, word wrapping in split panes, text selection/copy, outline headings (including `w:outlineLvl` & `basedOn` chains), lists, tables, embedded/floating images, and an optional **Revisions & Comments** toggle (`{++ins++}`, `{--del--}`, `[cN]`, `[fn:N]`).
   - Protected by a pure-Lua Central Directory + Local File Header consistency pre-check (blocking ZIP Slip path traversal, symlinks/reparse points, and decompression bombs) plus post-extraction directory audit and atomic unpack staging.
   - Performs strict `mc:AlternateContent` `Requires` namespace selection (falling back to `mc:Fallback` rather than blindly rendering unsupported XML branches) and emits explicit notices for merged/nested tables, OMML equations (`m:oMath` / `m:oMathPara`), and complex charts/SmartArt/embedded objects.
2. **Exact Layout Mode (Native Office Pagination & Rasterized PDF)**:
   - Renders genuine pagination, headers/footers, merged cells, formulas, native Word markup/revision balloons (`wdExportDocumentWithMarkup` when **Revisions** is enabled), and `.pdf` pages into cached HiDPI PNG canvases in a smooth, zoomable multi-page view.
   - **Scalable Long-Document Architecture**: Serializes Office COM exports through a global FIFO queue, pre-inspects PDF page sizes for non-jumping placeholder layout, rasterizes visible viewport pages + ±1–2 adjacent pages on demand, re-renders visible pages cleanly from cached PDFs when zooming in, reuses a persistent idle-timeout `Windows.Data.Pdf` worker on Windows (with auto-respawn on unexpected exit), and enforces a configurable RAM Canvas LRU budget (default `128 MiB`) with periodic native buffer reclamation.
   - **Anchor-Based Scroll Sync (`Ctrl+Shift+M`)**: Extracts Word heading `(page, y_ratio)` coordinates alongside Office PDF export (with OOXML `page_hint` fallback) and maps positions via piecewise linear interpolation with `MarkdownView` heading positions so switching modes stays aligned even on documents with sparse/dense asymmetric sections.
   - Versioned atomic cache keyed by zero-I/O `mtime:size` stat polling + full-file streamed content fingerprint (`schema_version = 2`) prevents stale hits cleanly.

*(Note: Zero Chromium/CEF binaries are bundled with DocLens; Exact Layout conversion for `.docx`/`.doc` relies on a local Office suite plus OS PDF rendering APIs or tools.)*

---

## Supported Formats

| Extension | Reading Mode | Exact Layout Mode | Notes & Limitations |
| :--- | :--- | :--- | :--- |
| **`.docx`** | ✅ Pure Lua parser (no Office required) | ✅ Office → PDF + on-demand PDF rasterizer | Password-protected/encrypted OLE `.docx` is detected gracefully and rejected without password. Complex math/charts show fallback notices in Reading Mode. |
| **`.doc`** | ✅ Converted via local Office to cached `.docx`, then Lua parser | ✅ Converted via local Office to PDF + PDF rasterizer | Legacy binary `.doc` requires a local Office converter (Word / WPS / LibreOffice) for **both** modes. |
| **`.pdf`** | ❌ Not applicable | ✅ Direct PDF inspect & on-demand rasterization (no Office needed) | Enabled by default; can be toggled off via `handle_pdf` in plugin settings. |

**Not currently supported**: `.rtf`, `.odt`, `.wps`, `.xlsx`/`.xls`, `.pptx`/`.ppt`, `.epub`, `.djvu` (left to Pragtical's default handling).

---

## Engine Compatibility & Verification Status

| OS & Pipeline | Status | Notes & Known Limitations |
| :--- | :--- | :--- |
| **Windows 10/11 — Microsoft Word COM (`Word.Application`) + WinRT `Windows.Data.Pdf`** | **Verified (Real Environment)** | Verified end-to-end: clean (`print_fast`) & markup (`print_markup`) export, heading anchor extraction, FIFO serial queue, cancellation cleanup, encrypted OLE guard, high-zoom rerender, 300-page PDF & 300-page DOCX suites, and worker crash auto-respawn. |
| **Windows 10/11 — WPS Office COM (`KWPS.Application`) + WinRT `Windows.Data.Pdf`** | **Implemented Fallback — Real-Machine Verification Pending** | Uses the Office COM wrapper with `ExportAsFixedFormat` / `SaveAs2` fallbacks; exact markup flag and COM lifecycle behavior may vary across WPS builds and have not been tested on a live WPS installation. |
| **Windows / Linux / macOS — LibreOffice (`soffice --headless`)** | **Implemented Fallback — Real-Machine Verification Pending** | Uses `--headless --convert-to pdf` (plus `pdftoppm` / `mutool` on Unix); pagination/CJK font fallback can differ from Microsoft Word, and native Word revision markup balloons are not supported. |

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

## Separated Performance Benchmarks (Measured on Windows + Word COM + WinRT)

Office export latency is reported separately from on-demand PDF rasterization so fast PDF page latency is not conflated with Office COM startup/export time:

| Scenario | Stage / Metric | Measured Result | Conditions & Notes |
| :--- | :--- | :--- | :--- |
| **Small DOCX (`sample_zh.docx`)** | Word COM cold export (`open_ms` / `export_ms` / `word_ms`) | `330.6 ms` / `1066.1 ms` / `6966.5 ms` | Includes COM startup/teardown; warm cache hits bypass Word COM completely. |
| **300-Page Asymmetric DOCX (`sample_long_300p.docx`)** | Reading Mode cold open (`223 KB` MD, `1,329` blocks, `30` chapters) | **`317.6 ms`** | Pure Lua unzip + XML parse + async `MarkdownView` parse (headless coroutine pump). |
| **300-Page Asymmetric DOCX (`sample_long_300p.docx`)** | Word COM cold export + heading anchors (`open` / `export` / `anchors` / `word_ms`) | `345.7 ms` / `6,677.6 ms` / `1,455 ms` (`30` anchors) / **`12,090.8 ms`** | Full Office COM conversion + heading position extraction (`300` pages). |
| **300-Page Asymmetric DOCX (`sample_long_300p.docx`)** | WinRT inspect + Page 1 render (`load` / `inspect` / full cold total) | `58.4 ms` / `21.6 ms` / `13,557.2 ms` (`init_pngs=1`) | Only Page 1 rasterized on open; warm reopen hits cache in **`6.9 ms`**. |
| **300-Page PDF (`sample_long_300p.pdf`)** | First-screen render | **`984.9 ms`** (`init_pngs=1`, `300` pages) | On-demand WinRT render of viewport page only; warm single page render takes `~34–37 ms`. |
| **300-Page PDF Sweep (15 stops, `128 MiB` LRU budget)** | LRU cache & OS `PrivateUsage` | Max LRU `125.73 MiB` (`13` evictions); OS Private `76.56` → peak `243.64` → close **`87.78 MiB`** | `collectgarbage("collect")` every `32 MiB` evicted bounds native canvas buffers; closing tab auto-reclaims to `+11.22 MiB`. |
| **Cross-Mode Scroll Sync** | Asymmetric 11p & 300p DOCX Ch.20 | 11p Ch.2: page **`6/6`** (naive `1`); rev Ch.3: `0.8 px`; 300p Ch.20: page **`191/191`** (naive `182`) | Uses Word heading anchors + `MarkdownView` heading layout interpolation. |

> **Verification caveat**: Automated stress/frame timings were recorded via Pragtical CLI (`pragtical.com run`) on `MockGPU` (`avg_draw_ms=0.003 ms` CPU dispatch only). Because `MockGPU` omits real SDL GPU texture uploads and VSync swapchain presentation, real desktop scroll/zoom smoothness should always be verified interactively in a Pragtical GUI window.

---

## Shortcuts & Commands

| Shortcut | Command | Scope |
| :--- | :--- | :--- |
| `Ctrl+Shift+M` | Toggle Reading ↔ Exact Layout Mode (with anchor scroll sync) | DocLens view |
| `Ctrl+Alt+R` | Toggle Tracked Revisions & Comments (Reading Mode & Word Markup PDF) | DocLens view |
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

## Known Limitations & Roadmap

- **Current Limitation**: Exact Layout Mode renders visual rasterized page canvases and does not yet support inline text selection or `Ctrl+F` search directly inside PDF pages. Press `Ctrl+Shift+M` anytime to switch to Reading Mode to search, select, and copy `.docx`/`.doc` text.
- **Planned Next Milestone (v2)**: Overlay a lightweight, optional transparent text selection & `Ctrl+F` search layer on top of Exact Layout `Canvas` pages using extracted PDF character/word bounding boxes (`pdfium.dll` via LuaJIT FFI primary, `pdftotext -bbox-layout` CLI fallback), while keeping the existing WinRT rasterizer and dependency-free MIT core intact.

---

## License

[MIT License](LICENSE)
