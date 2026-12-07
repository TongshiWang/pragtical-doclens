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
   - **Anchor & Slide Scroll Sync (`Ctrl+Shift+M`)**: Extracts Word and LibreOffice/UNO heading `(page, y_ratio)` coordinates alongside Office PDF export (with OOXML `outline[i].page_hint` interpolation for presentations and Word documents) and maps positions via piecewise linear interpolation with `MarkdownView` heading coordinates.
   - **Safe Security & Process Boundaries**: Every OOXML container runs pure-Lua Central Directory + Local File Header validation (blocking ZIP Slip, symlinks, and bombs). Local Microsoft Word & PowerPoint COM exports run via separate Office COM queues (`Word.Application` vs `PowerPoint.Application`, global Office concurrency = 1) with strict **fail-closed macro disable verification (`AutomationSecurity = 3` read-back check)** (`KWPS.Application` honors `AutomationSecurity = 3` too, whereas `KWPP.Application` ignores `AutomationSecurity = 3` writes and reads back `1`). All WinRT requests enforce strict request `id` matching on the shared singleton worker, and all Lua subprocess pipes avoid `process.stream:read("all")` (using non-blocking `proc:read_stdout(8192)` / `proc:read_stderr(4096)` loops) for compatibility on LuaJIT builds both before and after [`pragtical/pragtical#749`](https://github.com/pragtical/pragtical/pull/749).
   - **Cross-Tab Memory & Disk Cache Lifecycle**: Enforces both per-tab LRU (`canvas_memory_budget_mb`, default `128 MiB`) and a **global RAM Canvas cap across all open tabs** (`global_canvas_memory_budget_mb`, default `256 MiB` — background tabs evict before active tabs and restore seamlessly from disk PNGs). Cached conversions track `.last_access` timestamps under a configurable **Disk Cache Size Limit** (`disk_cache_limit_mb`, default `512 MiB`) with automatic stale temp cleanup and active-tab protection during both background pruning and `Clear DocLens Cache`.
   - **File Association Error Fallback**: Error cards wrap diagnostics cleanly and provide one-click **`Open With...`** (`rundll32 shell32.dll,OpenAs_RunDLL` on Windows, avoiding default-app self-reopen loops), **`Show in Folder`**, **`Reading Mode`**, and **`Retry`** buttons.
   - **Presentation Capability Boundaries**: Exact Layout renders static exported slides (no animations, transitions, or audio/video playback). **Speaker Notes** remain available in Reading Mode (`Ctrl+Shift+M`).
   - **Export Cache**: Exact Layout uses atomic, content-fingerprinted caching. Export cache `schema_version = 3` invalidates earlier entries so documents with stale Word table-of-contents page references are exported again. The export does not save changes to the source document.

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
| **Windows 11 & Linux (`Ubuntu 24.04` WSL2) — LibreOffice (`soffice --headless`) + WinRT / Poppler / MuPDF** | **Verified (Windows 11 & Linux WSL2; macOS Unverified)** | Verified on Windows 11 (`LibreOffice 26.8.3.1` across `.docx`/`.doc`/`.docm`/`.dotx`/`.rtf`/`.odt`/`.wps`/`.wpt`/`.pptx`/`.ppt`/`.ppsx`/`.odp` with short `%TEMP%\dl_lo_*` profiles avoiding `MAX_PATH`) and on `Ubuntu 24.04` WSL2 (`Pragtical 3.16.0-jit`, `LibreOffice 24.2.7.2`, isolated Python/UNO, `pdfinfo`/`pdftoppm`, and standalone `mutool pages`/`mutool draw` without Poppler, plus `jgmdev`'s real-Linux confirmation on `.odt`/`.pdf`). Pagination/CJK font fallback can differ from MS Office, and native Word revision markup balloons are not supported. |

> **Platform Verification Notice**: Real-machine checks now cover **Windows 11** (live desktop GUI + MS Word/PowerPoint/WPS COM + LibreOffice + WinRT) and **Linux** (`Ubuntu 24.04` WSL2 CLI/MockGPU suites, real WSLg/X11 fullscreen and lifecycle checks, and maintainer confirmation on `.odt`/`.pdf`). **Windows 10 and macOS have NOT yet been verified on real machines.**

---

## Startup & Plugin Configuration

Configure DocLens in **Tools > Settings > Plugins > DocLens**. Settings include the global canvas budget (`global_canvas_memory_budget_mb`, `256 MiB` by default), disk cache limit (`disk_cache_limit_mb`, `512 MiB` by default), and `handle_pdf` / `handle_presentations` switches.

- **Default View Mode (`default_mode`)**:
  - `Reading Mode` *(default)* — Fast theme-aware flow reading
  - `Exact Layout Mode` — High-fidelity paginated view
  - `Remember Last Used Mode` — Reuses whichever mode you switched to last
- **OS "Open With" / Double-Click Mode (`os_open_mode`)**:
  - `Follow Default View Mode` *(default)*
  - `Reading Mode` — Always open OS-launched `.docx`/`.doc` files in Reading Mode
  - `Exact Layout Mode` — Always open OS-launched files directly in Exact Layout Mode (while keeping in-editor opens fast in Reading Mode, or vice versa)
  - `Remember Last Used Mode`

### Faster switching to Exact Layout

Under **Tools > Settings > Plugins > DocLens**, **Warm Private Word Runtime** (`warm_word_runtime`, default `false`) starts isolated Word alongside the active Reading tab on Windows. Budget roughly **220 MiB** extra private memory (working set can be higher) for a Reading-to-Exact switch of roughly **2 s** on the reference document; warming alone does not open the document or export a PDF. With warming off, a foreground Exact request can still use the fast isolated worker, but it is told to exit as soon as the Office queue drains. The disposable converter remains a fallback. A retained Word runtime idles out after 60 seconds; after the last DocLens tab closes, both idle Word and WinRT PDF workers are shut down after a four-second grace period.

When the requested location is the top of page 1, Word exports just the first page. DocLens defers TOC repair only when it can verify that a field-free cover is separated from the remaining content by a next-page section break; otherwise it repairs the TOC before previewing. For other locations it still uses the current heading or scroll position and can export a two-page slice. Only the target page is rasterized before the first frame. The full PDF keeps print quality and heading anchors; text search waits for it.

**Persist Home Preview Cache** (`persist_home_preview_cache`, default `false`) lets an unchanged document reuse its first-page preview when the full export was interrupted. The opt-in cache is keyed by document fingerprint, exporter, cache schema and markup setting, counts against the disk quota and is removed once the full PDF cache is ready. With it off, DocLens keeps no reusable `preview_home_*.pdf`: the preview canvas is temporary and the Word/WinRT file handoff and raster tiles are removed on completion or cancellation.

Run `tests/cold_home.ps1 -Pragtical <install> -Sample <19-page DOCX>` to measure page-1 presentation with warm Word, cold Word, and both cache types in an isolated GUI session. The suite reports separate percentiles and phase timings. Use `-DwellRuns` for the 1.5/3-second Reading-to-Exact scenario, `-ReadingBaselineRuns` for interleaved Reading controls, `-ResourcePaths` for the hot preload and visual-only paths, and `-Lifecycle` for last-tab, idle, and host shutdown checks.

**Preload Exact Layout in Reading Mode** (`preload_exact_in_reading`, default `false`) trades roughly **350–450 MiB** peak extra private memory (working set can be higher) for a cached switch of **under 50 ms** on the reference document. After the active Reading tab stays idle for about 1.25 seconds, DocLens can silently prepare an uncached Office document. When disabled, Reading does not start a background Exact export. It runs at most one idle export at a time. Switching to Exact Layout joins the same in-flight export or uses the completed cache. If the full export has already started, the join uses it without restarting Word for a slice. PDFs and inactive restored tabs do not trigger it.

### Word table of contents in Exact Layout

DocLens can restore a missing `_Toc…` bookmark in a `.doc` or `.docx` export when the TOC title matches exactly one body paragraph. It leaves the source file, valid entries, and ambiguous matches alone. After pagination, heading anchors can synchronize Reading Mode and Exact Layout. Word uses Windows COM. LibreOffice uses its bundled Python/UNO bridge or a compatible system `python3-uno` (e.g. on Ubuntu); it exports in an isolated profile and falls back to plain `soffice` when UNO is unavailable or fails. Linux starts no LibreOffice process for ordinary Reading unless an Office conversion is required or preloading is enabled.

Old Linux layout caches are renewed once for the geometry/UNO upgrade; the Windows v3 contract is unchanged. After installing UNO or changing fonts, rebuild an already-cached export with **Reload** or **Clear DocLens Cache**. Page counts depend on the fonts installed in LibreOffice.

### Optional PDF text layer

**Exact Layout Text Layer** (`exact_text_layer`, default `true`) enables selection, copy and search for embedded text. Turn it off for a visual-only preview with drag-to-pan: DocLens does not load PDFium, probe `pdftotext`, or write `pdf-text-*` caches for that view. `Ctrl+F` explains why search is unavailable. When enabled, this layer is separate from page rendering:

1. DocLens prefers a compatible local **PDFium** library loaded via LuaJIT FFI. Set `config.plugins.doclens.pdfium_path` to the absolute path of a compatible library (for example, `C:\path\to\pdfium.dll`) to override automatic discovery. On Linux the search covers standard library locations and the resolved `soffice` program directory (`libpdfium.so` / `libpdfiumlo.so`). PDFium is optional; DocLens bundles no DLL or shared object.
2. If PDFium is unavailable, DocLens can use **Poppler**'s `pdftotext -bbox-layout` command. Poppler's `pdfinfo` supplies rotation metadata for the text geometry. Put Poppler on `PATH` or set `DOCLENS_PDFTOTEXT_PATH` to its executable. The same-named Xpdf command (including the version shipped with Git for Windows) does not provide bounding boxes and is skipped.
3. With neither extractor, Exact Layout still renders, zooms, and pans. Text selection, search, and copy require an extractable text layer. Scans without embedded text are not searchable; DocLens does not perform OCR.

### Linux setup and verification

- Install `unzip` (or libarchive's `bsdtar`) for OOXML. GNU `tar` does not extract ZIP files. Use `xdg-utils` if you want the external-open and show-in-folder commands.
- Exact Layout uses LibreOffice for Office files and either Poppler (`pdfinfo` + `pdftoppm`) or standalone MuPDF (`mutool pages` + `mutool draw`). Both raster paths account for CropBox and rotation on demand, including at high zoom. MuPDF rasterization alone does not provide positioned PDF text to DocLens.
- Run `bash tests/linux_wsl.sh /path/to/pragtical /path/to/works-manual.docx` for the isolated suite (requires both raster toolsets and matching UNO). The strict 19-page fixture assertions require matching CJK fonts; `DOCLENS_WSL_FONTS` can point to an existing Windows font directory for the test only. `DOCLENS_WSL_UNO_DEB` optionally points to a matching Ubuntu `python3-uno` package to extract privately, without installing it. Set `DOCLENS_WSL_GUI=1` to also test a real X11/WSLg window; otherwise results are CLI/MockGPU only. The runner never opens the installed USERDIR, copies the sample under `/tmp`, and writes `/tmp/doclens-wsl-acceptance.log`.
- For a browser-free PDF regression check at 100%, 200%, and 300% zoom, see the [visual/text alignment oracle](tests/pdf_alignment.md).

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
| `Ctrl+Shift+F11` | Toggle document fullscreen (also available on the toolbar) | Exact Layout Mode |
| `Ctrl+F` | Open or focus the document search bar | Exact Layout text layer |
| `Enter` / `Shift+Enter` in search, or `F3` / `Shift+F3` | Next / previous search match | Exact Layout text layer |
| `Ctrl+C` | Copy selected text | Reading Mode and Exact Layout text layer |
| `Esc` | Close search if open; otherwise exit document fullscreen | Exact Layout Mode |
| `F5` | Reload & clear view cache for current file | DocLens view |

**Zoom and pan.** Zoom in and out around the viewport center, subject to the page edges. At high zoom, use the scrollbars or drag to reach the right and bottom edges. Middle-drag or hold `Space` and left-drag to pan in either toolbar mode. The toolbar button switches between **Pan** and **Select Text**. In **Pan**, left-drag anywhere in the page area. In **Select Text**, left-drag over text to select it, or left-drag in a blank area or on a page without available text to pan.

**Search and fullscreen.** Search highlights matches and scrolls to the active result, including on other pages. Document fullscreen temporarily hides the editor panes. Exiting restores the previous window and pane layout; if Pragtical was already fullscreen, it stays fullscreen.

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

- **Text extraction limits**: Selection and search use the PDF's embedded text and depend on how its producer encoded it. For Word or presentations, switch to Reading Mode (`Ctrl+Shift+M`) if the export has no usable text layer.
- **Planned Side-by-Side Split Preview**: Add a one-click **Split Preview** toggle to the top toolbar to view the same Word/Presentation document side-by-side in linked **Reading Mode** (fast theme-aware reading, text selection/copy, search, and speaker notes) and **Exact Layout Mode** (native pagination, formulas, and complex tables), with bidirectional heading/slide anchor scroll sync and one-click collapse.

---

## License

[MIT License](LICENSE)
