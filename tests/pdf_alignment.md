# DocLens PDF alignment oracle

Run from the repository root with Python 3.10+ and an existing LuaJIT Pragtical runtime. The oracle copies only the runtime and this checkout's plugin into a disposable `USERDIR`. It never copies the installed user directory. No Python packages, browser, or bundled binaries are required. Supply an existing standalone TrueType font with half-width Latin and full-width Chinese glyphs (e.g. `simhei.ttf`). The font and fixture are hashed in the report; neither is retained by the test.

Windows 11 (WinRT + PDFium; Word only if `--docx` is given):

```powershell
py -3 -B tests/pdf_alignment_oracle.py --app 'C:\path\to\pragtical.com' --font 'C:\Windows\Fonts\simhei.ttf' --pdfium 'C:\path\to\pdfium.dll' --docx 'C:\path\to\works-manual.docx' --json "$env:TEMP\alignment-win.json"
```

Linux / WSL2 (Poppler and standalone MuPDF on `PATH`, both with PDFium and Poppler text extraction; LibreOffice + working Python/UNO only if `--docx` is given):

```bash
python3 -B tests/pdf_alignment_oracle.py --app /path/to/pragtical \
  --font /mnt/c/Windows/Fonts/simhei.ttf --pdfium /usr/lib/libreoffice/program/libpdfiumlo.so \
  --office-fonts /mnt/c/Windows/Fonts --docx /path/to/works-manual.docx --json /tmp/alignment-wsl.json
```

Omit `--docx` for synthetic-only checks. Add `--member 'exact/path.docx'` when `--docx` is a ZIP; only that member is copied. `--office-pages` defaults to `2,3,8`. The Office sample is opt-in and is never committed. Linux uses a matching UNO installation if present; the existing `tests/linux_wsl.sh` also documents how to use an already-available `python3-uno` package without installing it. For the two-platform diagnostic, make both reports available to the same Python process:

```bash
python3 -B tests/pdf_alignment_oracle.py --compare-office alignment-win.json alignment-wsl.json --json office-comparison.json
```

| Tier | Check |
| --- | --- |
| 0 | Generate a four-page embedded-font PDF with `MediaBox [0 0 420 280]`, `CropBox [60 40 360 220]`, corner anchors and mixed-width words. Capture DocLens metadata, PNGs, normalized units and draw calls (search, byte-range selection, real mouse press/drag/release). On Linux the MuPDF run exposes only `mutool` to the renderer. |
| 1 | Require matching page counts and known synthetic frame dimensions (WinRT metadata uses DIPs, Linux uses points). Require <1.5% image/viewport aspect error at 100%, 200%, 300%, the requested quantized HD width, and identical **decoded** pixels on two forced draws of each frame. No cross-engine pixel equality. |
| 2 | Dark luminance <128; union coverage of text boxes with 2 px padding, no double counting. Synthetic: no empty boxes and ≥97% ink recall. Targets use fixture-font advance bands independent of DocLens, not the brightest region near a predicted box. Search/selection/drag overlays need ≥85% target ink recall, ≥80% ink precision, and longitudinal center drift ≤0.35 em. The report includes full 2-D pixel drift and verifies the exact drag-selected text. |
| 3 | Log per-frame counts, metrics, gates, and likely `file:function` roots. A report with capture errors exits 2; failed gates exit 1; passing runs exit 0. Only JSON and the summary survive normal cleanup. |

The Office comparison matches heading identities by hash and reports page counts, page boxes, anchor offsets and per-page text-box coverage. Office pages can contain images/rules: their coverage denominator is **all dark page ink**, a diagnostic proxy, not a glyph-only recall gate. The synthetic fixtures are the strict ground truth. Substring placement inside a Poppler word is still approximate on proportional fonts; the oracle does not claim general vertical-writing or bidirectional layout support. The Tier 0–3 structure is adapted from [dompdf.js](https://github.com/lmn1919/dompdf.js/blob/main/docs/pdf-diff-system.md).

For a Before/After run, use identical test scripts, font, tools and samples. Keep `scripts`, `inputs`, `gates` and case keys equal when comparing reports. Unit tests for the PNG/ink math: `python -B -m unittest discover -s tests -p test_pdf_alignment_oracle.py`.
