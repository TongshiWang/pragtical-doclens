# pragtical-doclens

**English** | [简体中文](README.zh-CN.md)

[![Pragtical mod-version](https://img.shields.io/badge/Pragtical-mod--version%203-3574F0.svg)](https://pragtical.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**DocLens** is a Windows-first, cross-platform dual-mode document viewer plugin for [Pragtical](https://pragtical.dev/) (**verified on real Windows 11 with MS Office, WPS Office 12, LibreOffice, and WinRT, plus Linux `Ubuntu 24.04` WSL2 with LibreOffice / Poppler / standalone MuPDF `mutool` and maintainer real-Linux confirmation on `.odt`/`.pdf`; Windows 10 and macOS have not yet been verified on real machines**) that lets you read **Word/Text documents (`.docx`, `.doc`, `.docm`, `.dot`, `.dotx`, `.dotm`, `.rtf`, `.odt`, `.wps`, `.wpt`)**, **Presentations (`.pptx`, `.ppt`, `.ppsx`, `.pps`, `.odp`)**, and **PDF (`.pdf`)** files directly inside editor tabs — with two complementary viewing lenses, anchor/slide cross-mode scroll synchronization, and configurable startup defaults:

1. **Reading Mode (Pure-Lua OOXML Parser + Native `MarkdownView`)**:
   - Fast startup (zero Chromium/CEF overhead; XML parsing and layout run purely in Lua while ZIP extraction delegates non-blockingly to built-in OS `tar` on Windows or `unzip`/`tar` on Unix), automatic dark/light theme matching, word wrapping in split panes, text selection/copy, outline headings (including `w:outlineLvl` & `basedOn` chains), lists, tables, embedded/floating images, and an optional **Revisions & Comments** toggle for Word documents (`{++ins++}`, `{--del--}`, `[cN]`, `[fn:N]`).
   - **Presentation Reading Mode (`pptx_parser.lua`)**: Parses `.pptx` / `.ppsx` slides directly in pure Lua following explicit `ppt/presentation.xml` `p:sldIdLst` ordering — rendering per-slide headings (`## Slide N: Title`), body & grouped-shape bullets, Markdown tables (`a:tbl`), embedded images (`p:pic`/`a:blip`), chart/SmartArt/OLE notices, and **Speaker Notes** (`> **Speaker Notes:** ...`) with slide outline `page_hint` coordinates. (Legacy `.ppt`/`.pps` and `.odp` convert to cached `.pptx` first via PowerPoint/WPS/LibreOffice.)
   - Protected by a pure-Lua Central Directory + Local File Header consistency pre-check (blocking ZIP Slip path traversal, symlinks/reparse points, and decompression bombs) plus post-extraction directory audit and atomic unpack staging.
   - Performs strict `mc:AlternateContent` `Requires` namespace selection (falling back to `mc:Fallback` rather than blindly rendering unsupported XML branches) and emits explicit notices for merged/nested tables, OMML equations (`m:oMath` / `m:oMathPara`), and complex charts/SmartArt/embedded objects.
2. **Exact Layout Mode (Native Office Pagination & Rasterized PDF)**:
   - Renders genuine pagination, headers/footers, merged cells, formulas, native Word markup/revision balloons (`wdExportDocumentWithMarkup` when **Revisions** is enabled), slide decks (`.pptx`/`.ppsx`/`.ppt`/`.pps`/`.odp`), and `.pdf` pages into cached HiDPI PNG canvases in a smooth, zoomable multi-page view.
   - **Presentation Fit & Centering**: Slide decks enforce a viewport height cap alongside width fit in **Fit Width** mode (`zoom_mode = "fit"`) and vertically center shorter slides so 16:9 / 4:3 slides frame cleanly in split or maximized tabs without vertical clipping.
   - **Scalable Long-Document Architecture**: Serializes Office COM exports through a global FIFO queue, pre-inspects PDF page sizes for non-jumping placeholder layout, rasterizes visible viewport pages + ±1–2 adjacent pages on demand, re-renders visible pages cleanly from cached PDFs when zooming in, reuses a persistent idle-timeout `Windows.Data.Pdf` worker on Windows (with auto-respawn on unexpected exit), and enforces a configurable RAM Canvas LRU budget (default `128 MiB`) with periodic native buffer reclamation.
   - **Anchor & Slide Scroll Sync (`Ctrl+Shift+M`)**: Extracts Word heading `(page, y_ratio)` coordinates alongside Office PDF export (with OOXML `outline[i].page_hint` interpolation for presentations and Word documents) and maps positions via piecewise linear interpolation with `MarkdownView` heading coordinates.
   - **Safe Security & Process Boundaries**: Every OOXML container runs pure-Lua Central Directory + Local File Header validation (blocking ZIP Slip, symlinks, and bombs). Local Microsoft Word & PowerPoint COM exports run via separate Office COM queues (`Word.Application` vs `PowerPoint.Application`, global Office concurrency = 1) with strict **fail-closed macro disable verification (`AutomationSecurity = 3` read-back check)** (`KWPS.Application` honors `AutomationSecurity = 3` too, whereas `KWPP.Application` ignores `AutomationSecurity = 3` writes and reads back `1`). All WinRT requests enforce strict request `id` matching on the shared singleton worker, and all Lua subprocess pipes avoid `process.stream:read("all")` (using non-blocking `proc:read_stdout(8192)` / `proc:read_stderr(4096)` loops) for compatibility on LuaJIT builds both before and after [`pragtical/pragtical#749`](https://github.com/pragtical/pragtical/pull/749).
   - **Cross-Tab Memory & Disk Cache Lifecycle**: Enforces both per-tab LRU (`canvas_memory_budget_mb`, default `128 MiB`) and a **global RAM Canvas cap across all open tabs** (`global_canvas_memory_budget_mb`, default `256 MiB` — background tabs evict before active tabs and restore seamlessly from disk PNGs). Cached conversions track `.last_access` timestamps under a configurable **Disk Cache Size Limit** (`disk_cache_limit_mb`, default `512 MiB`) with automatic stale temp cleanup and active-tab protection during both background pruning and `Clear DocLens Cache`.
   - **File Association Error Fallback**: Error cards wrap diagnostics cleanly and provide one-click **`Open With...`** (`rundll32 shell32.dll,OpenAs_RunDLL` on Windows, avoiding default-app self-reopen loops), **`Show in Folder`**, **`Reading Mode`**, and **`Retry`** buttons.
   - **Presentation Capability Boundaries**: Exact Layout renders static exported slide frames (excluding slide animations, transitions, and embedded audio/video); search, text copy, and **Speaker Notes** are available in Reading Mode (`Ctrl+Shift+M`).
   - Versioned atomic cache keyed by zero-I/O `mtime:size` stat polling + full-file streamed content fingerprint (`schema_version = 2`) prevents stale hits cleanly.

*(Note: Zero Chromium/CEF binaries are bundled with DocLens; OOXML unzip uses OS-built-in `tar`/`unzip`, while Exact Layout export and legacy format conversion rely on a local Office suite plus OS PDF rendering APIs or tools.)*

---

## Supported Formats (16 Extensions)

| Category | Extension | Reading Mode | Exact Layout Mode | Notes & Limitations |
| :--- | :--- | :--- | :--- | :--- |
| **Word / Text (OOXML)** | **`.docx`**, **`.docm`**, **`.dotx`**, **`.dotm`** | ✅ Pure Lua parser (no Office required) | ✅ Office → PDF + on-demand PDF rasterizer | Encrypted/password-protected OLE containers are rejected gracefully without a password. Word COM opens with `AutomationSecurity = 3` (macros forced disabled). |
| **Word / Text (Converted)** | **`.doc`**, **`.dot`**, **`.rtf`**, **`.odt`**, **`.wps`**, **`.wpt`** | ✅ Converted via local Office to cached `.docx`, then Lua parser | ✅ Converted via local Office to PDF + PDF rasterizer | Verified with genuine OLE2 `.doc`/`.dot`/`.wps`/`.wpt` fixtures. `.wps`/`.wpt` prefer WPS COM (`KWPS`) → LibreOffice → Word; `.odt` skips WPS (`auto` routes Word/LibreOffice) because headless `KWPS` hangs on `.odt`. |
| **Presentations (OOXML)** | **`.pptx`**, **`.ppsx`** | ✅ Pure Lua `pptx_parser` (slide order, tables, images, speaker notes; no Office required) | ✅ PowerPoint/WPS/LibreOffice → PDF + slide-fit HiDPI canvases | Encrypted OLE containers rejected cleanly. Revisions button is hidden on slide decks. Can be toggled off via `handle_presentations`. |
| **Presentations (Converted)** | **`.ppt`**, **`.pps`**, **`.odp`** | ✅ Converted via local Office (`SaveAs 24`) to cached `.pptx`, then Lua parser | ✅ Converted via local Office to PDF + PDF rasterizer | Verified with genuine OLE2 `.ppt`/`.pps` and `.odp` fixtures. `.odp` skips WPS (`auto` routes PowerPoint/LibreOffice) because `KWPP` throws `0xFFF40002` on `.odp`. |
| **Fixed Layout** | **`.pdf`** | ❌ Not applicable | ✅ Direct PDF inspect & on-demand rasterization (no Office needed) | Enabled by default; can be toggled off via `handle_pdf` in plugin settings. |

**Out of scope / Not handled**: `.xlsx`/`.xls`/`.csv`, `.epub`/`.fb2`, `.ofd`, `.chm`, `.eml`, `.djvu`, unknown binary hex dumps (left to Pragtical's default handling).

---

## Engine Compatibility & Verification Status

| OS & Pipeline | Status | Notes & Known Limitations |
| :--- | :--- | :--- |
| **Windows 11 — Microsoft Word COM (`Word.Application`) + WinRT `Windows.Data.Pdf`** | **Verified (Real Windows 11 Machine)** | Verified end-to-end across `.docx`/`.doc`/`.docm`/`.dot`/`.dotx`/`.dotm`/`.rtf`/`.odt`: clean (`print_fast`) & markup (`print_markup`) PDF export, intermediate `.docx` conversion (`doc_to_docx`), `AutomationSecurity = 3`, heading anchor extraction, FIFO serial queue, cancellation cleanup, encrypted OLE guard, high-zoom rerender, 300-page suites, and worker crash auto-respawn. |
| **Windows 11 — Microsoft PowerPoint COM (`PowerPoint.Application`) + WinRT `Windows.Data.Pdf`** | **Verified (Real Windows 11 Machine)** | Verified end-to-end across `.pptx`/`.ppt`/`.ppsx`/`.pps`/`.odp`: `DisplayAlerts = 1` (`ppAlertsNone`), `AutomationSecurity = 3`, `Presentations.Open(..., WithWindow=0)`, PDF export (`SaveAs(..., 32)` primary / `ExportAsFixedFormat` fallback), `.ppt`/`.pps`/`.odp` → `.pptx` intermediate conversion (`SaveAs(..., 24)`), Slide 3 cross-mode scroll sync, and fit-height centering. |
| **Windows 11 — WPS Office COM (`KWPS.Application` / `KWPP.Application`) + WinRT `Windows.Data.Pdf`** | **Verified (Real Windows 11 Machine — WPS 12.1.0)** | Verified across `.wps`/`.wpt`/`.docx`/`.doc`/`.rtf` (`KWPS`) and `.pptx`/`.ppt`/`.ppsx`/`.pps` (`KWPP`), including Prometheus multi-process PID tracking (`wps.exe` host + child `wps.exe`/`wpp.exe`) and clean exit. Known boundaries: `KWPS` honors `AutomationSecurity = 3`, whereas `KWPP` ignores `AutomationSecurity = 3` (reads back `1`); `.odt` hangs headlessly in `KWPS` and `.odp` fails (`0xFFF40002`) in `KWPP`, so `auto` routes `.odt`/`.odp` away from WPS and explicit `wps` fails fast cleanly. |
| **Windows 11 & Linux (`Ubuntu 24.04` WSL2) — LibreOffice (`soffice --headless`) + WinRT / Poppler / MuPDF** | **Verified (Windows 11 & Linux WSL2; macOS Unverified)** | Verified on Windows 11 (`LibreOffice 26.8.3.1` across `.docx`/`.doc`/`.docm`/`.dotx`/`.rtf`/`.odt`/`.wps`/`.wpt`/`.pptx`/`.ppt`/`.ppsx`/`.odp` with short `%TEMP%\dl_lo_*` profiles avoiding `MAX_PATH`) and on `Ubuntu 24.04` WSL2 (`Pragtical 3.16.0-jit`, `LibreOffice 24.2.7.2`, `pdfinfo`/`pdftoppm`, and standalone `mutool pages`/`mutool draw` without Poppler, plus `jgmdev`'s real-Linux confirmation on `.odt`/`.pdf`). Pagination/CJK font fallback can differ from MS Office, and native Word revision markup balloons are not supported. |

> **Platform Verification Notice**: Real-machine checks now cover **Windows 11** (live desktop GUI + MS Word/PowerPoint/WPS COM + LibreOffice + WinRT) and **Linux** (`Ubuntu 24.04` WSL2 headless CLI suites + maintainer confirmation on `.odt`/`.pdf`). **Windows 10 and macOS have NOT yet been verified on real machines.**

---

## Startup & Plugin Configuration

Configure DocLens in **Tools > Settings > Plugins > DocLens** (`12` settings, including `global_canvas_memory_budget_mb` = `256 MiB`, `disk_cache_limit_mb` = `512 MiB`, `handle_pdf`, and `handle_presentations`):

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

### Method 1: PPM / Plugin Manager (Recommended — Windows / Linux / macOS)

Now included in the official [`pragtical/plugins`](https://github.com/pragtical/plugins) repository:

```sh
ppm install doclens
```

- Or search for **`doclens`** directly inside Pragtical's **Tools > Plugin Manager** and click **Install**.
- *(Optional)* To track bleeding-edge `main` directly: `ppm repo add https://github.com/TongshiWang/pragtical-doclens.git:main` before running `ppm install doclens`.

### Method 2: PowerShell Installer (Windows)

```powershell
.\install.ps1
# Optional: register all 16 supported extensions (.docx/.doc/.docm/.dot/.dotx/.dotm/.rtf/.odt/.wps/.wpt/.pptx/.ppt/.ppsx/.pps/.odp/.pdf)
# via OpenWithProgids, SupportedTypes, and Capabilities\FileAssociations (without hijacking your existing defaults)
.\install.ps1 -RegisterAssociations

# Uninstall (add -PurgeCache to also delete converted PDF/image caches)
.\uninstall.ps1 -PurgeCache
```

### Method 3: Manual Install

Copy `plugins/doclens/` into `<USERDIR>/plugins/doclens/` and restart Pragtical.

---

## Known Limitations & Roadmap

- **Current Limitation**: Exact Layout Mode renders visual rasterized page canvases and does not yet support inline text selection or `Ctrl+F` search directly inside PDF pages. Press `Ctrl+Shift+M` anytime to switch to Reading Mode to search, select, and copy `.docx`/`.doc` text.
- **Planned Next Milestone (v2)**: Overlay a lightweight, optional transparent text selection & `Ctrl+F` search layer on top of Exact Layout `Canvas` pages using extracted PDF character/word bounding boxes (`pdfium.dll` via LuaJIT FFI primary, `pdftotext -bbox-layout` CLI fallback), while keeping the existing WinRT rasterizer and dependency-free MIT core intact.
- **Planned Side-by-Side Split Preview**: Add a one-click **Split Preview** toggle to the top toolbar to view the same Word/Presentation document side-by-side in linked **Reading Mode** (fast theme-aware reading, text selection/copy, search, and speaker notes) and **Exact Layout Mode** (native pagination, formulas, and complex tables), with bidirectional heading/slide anchor scroll sync and one-click collapse.

---

## License

[MIT License](LICENSE)
