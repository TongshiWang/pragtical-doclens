# pragtical-doclens（文档双镜）

[English](README.md) | **简体中文**

[![Pragtical mod-version](https://img.shields.io/badge/Pragtical-mod--version%203-3574F0.svg)](https://pragtical.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**DocLens（文档双镜）** 是为 [Pragtical](https://pragtical.dev/) 打造的 **Windows 优先、跨平台兼容** 双模式文档阅读插件（**已在 Windows 11 实机完成 MS Office / WPS Office 12 / LibreOffice / WinRT 全后端验收，并已在 Linux `Ubuntu 24.04` WSL2 完成 LibreOffice / Poppler / 独立 MuPDF `mutool` 实机测试及获上游维护者 Linux `.odt`/`.pdf` 实测确认；Windows 10 与 macOS 尚未经过真机验证**），支持直接在编辑器标签页内查看 **Word/文本文档（`.docx`/`.doc`/`.docm`/`.dot`/`.dotx`/`.dotm`/`.rtf`/`.odt`/`.wps`/`.wpt`）**、**演示文稿（`.pptx`/`.ppt`/`.ppsx`/`.pps`/`.odp`）** 与 **PDF（`.pdf`）** 文档，免去内置浏览器/CEF 上百兆体积，兼顾毫秒级护眼流式阅读、跨模式锚点/幻灯片同步与原版打印版式核对：

1. **阅读模式（纯 Lua OOXML XML 解析 + 原生 `MarkdownView`）**：
   - 秒级打开、零浏览器内核开销（XML 解析与排版完全为纯 Lua，无第三方二进制依赖；ZIP 安全解包非阻塞调用系统内置 `tar` 或 Unix `unzip`/`tar`）、自动匹配当前编辑器暗色/亮色主题、窄屏分栏自动换行、直接划词复制，并支持大纲标题（含 `w:outlineLvl` 与样式 `basedOn` 继承链）、列表、表格、嵌入/浮动图片，以及 Word 文档的 **修订痕迹及批注** 切换（`{++新增++}`、`{--删除--}`、`[cN]`、`[fn:N]`）。
   - **演示文稿阅读模式（`pptx_parser.lua`）**：按 `ppt/presentation.xml` 的 `p:sldIdLst` 显式顺序纯 Lua 解析 `.pptx` / `.ppsx`，提取每页标题（`## Slide N: ...`）、正文与组合形状项目符号、表格（`a:tbl`）、内嵌图片（`p:pic`/`a:blip`）、图表/SmartArt/OLE 提示以及 **演讲者备注**（`> **Speaker Notes:** ...`），并记录 `outline[i].page_hint` 用于双向同步。`.ppt`/`.pps`/`.odp` 先经 Office 转为缓存 `.pptx` 再走同一 Lua 解析器。
   - **安全解包与 XML 容错**：解压 OOXML 容器前先执行纯 Lua Central Directory + Local File Header 双重一致性校验（拦截路径穿越 / ZIP Slip、符号链接/重解析点、解压炸弹）以及解包目录落地审计；支持基于 `mc:Choice Requires` 命名空间严格校验的 `mc:AlternateContent` 分支选择，对合并单元格/嵌套表格、OMML 公式（`m:oMath`）与复杂图表对象给出明确切换提示。
2. **准确格式模式（原版打印与幻灯片版式预览）**：
   - 自动通过**全局 FIFO 串行队列**调度本机 Microsoft Word / PowerPoint / WPS / LibreOffice 生成原版 PDF（Word 开启顶部 **Revisions** 时按原版修订批注 `Item = 7` 导出；Office COM 统一启用 `AutomationSecurity = 3` 禁用宏），随后极速读取总页数与每页真实宽高建立无跳动占位布局，并**仅优先光栅化当前视口及前后 1–2 页**。
   - **幻灯片高度适应与垂直居中**：演示文稿在 **Fit Width（适应页面）** 模式下自动封顶视口高度并在高屏宽下垂直居中对齐，宽屏 16:9 / 4:3 页面不会被纵向裁切。
   - **常驻 Worker、高清重绘与内存预算**：Windows 复用空闲自动退出的 `Windows.Data.Pdf` 常驻 Worker（已在 Windows 11 实机验收，异常退出自动重建），放大视图直接重绘原版 PDF；按字节预算执行 **Page Canvas LRU 淘汰**（默认 `128 MiB`）并在累计淘汰每 `32 MiB` 及关闭标签页时主动回收底层 C++ Canvas 像素缓存。
   - **跨模式标题与页码锚点同步（`Ctrl+Shift+M`）**：随 Word 或 LibreOffice/UNO PDF 导出提取原版标题 `(page, y_ratio)` 锚点，对演示文稿与无原生锚点场景则通过 `outline[i].page_hint` 与 `MarkdownView` 标题纵坐标分段线性插值，切页对齐稳健可靠。
   - **安全边界与进程隔离**：OOXML 读取先经纯 Lua Central Directory + LFH 双重安全校验；Microsoft Word COM（`Word.Application`）与 PowerPoint COM（`PowerPoint.Application`）**严格使用各自独立 COM 实例**并共用全局串行队列，打开前均执行 **`AutomationSecurity = 3` 写入后回读校验（fail-closed 禁宏保护）**（WPS 中 `KWPS.Application` 支持并回读校验 `AutomationSecurity = 3`，而 `KWPP.Application` 忽略该写入并回读 `1`）；WinRT PDF Worker 全局单例按请求 `id` 严格隔离回包，全部 Lua 子进程管道读取均已彻底移除 `process.stream:read("all")`（改用非阻塞 `proc:read_stdout(8192)` / `proc:read_stderr(4096)` 轮询），在 [`pragtical/pragtical#749`](https://github.com/pragtical/pragtical/pull/749) 合入前后的 LuaJIT 版本上均可直接稳定运行。
   - **跨标签全局内存与磁盘缓存生命周期管理**：在单标签 `128 MiB` 预算之上增加 **全局多标签画布内存上限**（`global_canvas_memory_budget_mb`，默认 **`256 MiB`**，优先淘汰后台标签页并在切回时从磁盘 PNG 秒级恢复），并引入 **磁盘缓存空间上限**（`disk_cache_limit_mb`，默认 **`512 MiB`**），自动清理超限最久未访问的非活动文档缓存及遗留临时文件，手动清理同样保护已打开中的标签页。
   - **关联打开失败兜底与能力边界标注**：错误提示卡片支持 **`选择其他程序打开...`**（Windows 调用系统 `OpenAs_RunDLL`，避免已被设为默认应用时无限唤起自身）、**`在文件夹中显示`**、**`阅读模式`** 与 **`重试`**；演示文稿准确模式明确标注为**静态幻灯片版式**（不含动画、切换效果与音视频播放）；演讲者备注仍可在阅读模式中查看（`Ctrl+Shift+M`）。
   - **导出缓存**：准确格式模式使用基于内容指纹的原子缓存。导出缓存升级至 `schema_version = 3`，旧缓存失效，下次打开时会重新导出，避免继续显示旧版 Word 目录页码错误。导出不会将更改写回原文档。

*(注：插件自身不含任何浏览器内核；OOXML 解压调用系统自带 `tar`/`unzip`，准确格式导出与非 OOXML 旧格式转换依赖本机已安装的 Office 套件及系统 PDF 渲染能力。)*

---

## 支持的文档格式（共 16 种扩展名）

| 类别 | 扩展名 | 阅读模式 | 准确格式模式 | 依赖与已知边界 |
| :--- | :--- | :--- | :--- | :--- |
| **Word / 文本（OOXML）** | **`.docx`、`.docm`、`.dotx`、`.dotm`** | ✅ 纯 Lua 原生解析（无需 Office） | ✅ Office 导出 PDF → 按需光栅化 | 加密/密码保护（OLE 容器）会被提前识别并给出中文提示；Word COM 强制 `AutomationSecurity = 3` 禁用宏。 |
| **Word / 文本（需转换）** | **`.doc`、`.dot`、`.rtf`、`.odt`、`.wps`、`.wpt`** | ✅ 先经本机 Office 转为缓存 `.docx`，再走 Lua 解析 | ✅ 经本机 Office 导出 PDF → 按需光栅化 | 已用真实 OLE2 二进制样本验证 `.doc`/`.dot`/`.wps`/`.wpt`；`.wps`/`.wpt` 优先走 WPS COM（`KWPS`）→ LibreOffice → Word；因无头模式 `KWPS` 打开 `.odt` 会挂起，`auto` 模式对 `.odt` 自动跳过 WPS。 |
| **演示文稿（OOXML）** | **`.pptx`、`.ppsx`** | ✅ 纯 Lua `pptx_parser`（含幻灯片顺序、表格、图片、演讲者备注；无需 Office） | ✅ PowerPoint / WPS / LibreOffice 导出 PDF → 按需光栅化 | 加密 OLE `.pptx`/`.ppsx` 会被拦截提示；幻灯片视图自动隐藏「修订痕迹」按钮；可在设置中通过 `handle_presentations` 关闭。 |
| **演示文稿（需转换）** | **`.ppt`、`.pps`、`.odp`** | ✅ 先经本机 Office（`SaveAs 24`）转为缓存 `.pptx`，再走 Lua 解析 | ✅ 经本机 Office 导出 PDF → 按需光栅化 | 已用真实 OLE2 `.ppt`/`.pps` 与 `.odp` 样本实测验证；因 `KWPP` 打开 `.odp` 会报 `0xFFF40002`，`auto` 模式对 `.odp` 自动跳过 WPS。 |
| **固定版式** | **`.pdf`** | ❌ 不适用（直达原版视图） | ✅ 直连 WinRT / `pdftoppm` / `mutool`（无需 Office） | 默认接管；可在设置中通过 `handle_pdf` 关闭。 |

**明确不做 / 暂未纳入范围**：`.xlsx`/`.xls`/`.csv`、`.epub`/`.fb2`、`.ofd`、`.chm`、`.eml`、`.djvu` 及未知二进制十六进制视图（交由 Pragtical 默认行为处理）。

---

## 转换与渲染引擎兼容矩阵

| 运行环境与后端 | 当前验证状态 | 说明与已知限制 |
| :--- | :--- | :--- |
| **Windows 11 — Microsoft Word COM (`Word.Application`) + WinRT `Windows.Data.Pdf`** | **✅ 已在 Windows 11 实机完成全链路验收** | 实测通过 `.docx`/`.doc`/`.docm`/`.dot`/`.dotx`/`.dotm`/`.rtf`/`.odt`：无批注（`print_fast`）与带修订批注（`print_markup`）PDF 导出、中间 `.docx` 转换（`doc_to_docx`）、`AutomationSecurity = 3` 禁用宏、标题锚点提取、全局串行排队、导出取消、加密文档拦截、高倍重绘、300 页长文档压测与 Worker 自动重启。 |
| **Windows 11 — Microsoft PowerPoint COM (`PowerPoint.Application`) + WinRT `Windows.Data.Pdf`** | **✅ 已在 Windows 11 实机完成全链路验收** | 实测通过 `.pptx`/`.ppt`/`.ppsx`/`.pps`/`.odp`：`DisplayAlerts = 1`（`ppAlertsNone`）、`AutomationSecurity = 3`、`Presentations.Open(..., WithWindow=0)` 静默打开、PDF 导出（主路径 `SaveAs(..., 32)` + `ExportAsFixedFormat` 回退）、`.ppt`/`.pps`/`.odp` → `.pptx` 中间转换、Slide 3 跨模式同步与适应高度居中布局。 |
| **Windows 11 — WPS Office COM (`KWPS.Application` / `KWPP.Application`) + WinRT `Windows.Data.Pdf`** | **✅ 已在 Windows 11 实机验收（WPS 12.1.0）** | 实测通过 `.wps`/`.wpt`/`.docx`/`.doc`/`.rtf`（`KWPS`）与 `.pptx`/`.ppt`/`.ppsx`/`.pps`（`KWPP`），含 Prometheus 多进程宿主+子进程 PID 追踪与零残留退出。已知边界：`KWPS` 支持 `AutomationSecurity = 3`，而 `KWPP` 忽略该写入（读回 `1`）；`KWPS` 无头打开 `.odt` 挂起、`KWPP` 打开 `.odp` 报 `0xFFF40002`，因此 `auto` 模式会自动跳过 WPS，显式指定 `wps` 时快速报错返回。 |
| **Windows 11 & Linux (`Ubuntu 24.04` WSL2) — LibreOffice (`soffice --headless`) + WinRT / Poppler / MuPDF** | **✅ 已在 Windows 11 与 Linux WSL2 实测（macOS 未测）** | Windows 11 实测 `LibreOffice 26.8.3.1` 全格式通过（采用短临时目录 `%TEMP%\dl_lo_*` 隔离配置避免 `MAX_PATH` 静默失败）；`Ubuntu 24.04` WSL2（`Pragtical 3.16.0-jit`）实测通过 `LibreOffice 24.2.7.2`、隔离 Python/UNO、`pdfinfo`/`pdftoppm` 及无 Poppler 时的独立 `mutool pages`/`mutool draw`，且获上游维护者 Linux 真机确认 `.odt`/`.pdf` 正常。中文字体回退与分页细节可能与 MS Office 存在差异，且不支持 Word 原生批注气泡。 |

> **平台实机验证说明**：实机测试已覆盖 **Windows 11**（真实桌面 GUI + MS Word/PowerPoint/WPS COM + LibreOffice + WinRT）与 **Linux**（`Ubuntu 24.04` WSL2 无头 CLI/MockGPU、真实 WSLg/X11 全屏与生命周期测试，以及维护者 Linux 真机确认 `.odt`/`.pdf`）。**Windows 10 与 macOS 尚未经过真机验证。**

---

## 启动模式与插件设置

打开 **工具 > 设置 > 插件 > DocLens（文档双镜）**，可配置全局画布上限（`global_canvas_memory_budget_mb`，默认 `256 MiB`）、磁盘缓存上限（`disk_cache_limit_mb`，默认 `512 MiB`），以及 `handle_pdf` / `handle_presentations` 接管开关。

**阅读模式后台预导出**（`preload_exact_in_reading`，默认 `false`）：活动阅读标签稳定空闲约 1.25 秒后，可在后台准备尚未命中缓存的 Office PDF。峰值额外私有内存约 **350–450 MiB**（工作集可能更高），参考样本热命中切换可低于 **50 ms**。关闭时阅读模式不启动任何准确格式后台导出。全局同时最多运行一个空闲预热导出；切入准确格式时，直接接入同一在途任务或复用已完成的缓存；若整本导出已开始，不会为获取切片重启 Word。PDF 和未激活的恢复标签不会触发预热。

**预热私有 Word 进程**（`warm_word_runtime`，默认 `false`）：启用后，Windows 活动阅读标签可提前启动隔离 Word，额外私有内存约 **220 MiB**（工作集可能更高），参考样本切入准确格式约 **2 秒**。预热本身不打开文档、不导出 PDF。关闭时不由阅读模式启动私有 Worker；前台准确格式仍可使用快速隔离 Worker，Office 任务队列清空即通知退出。一次性转换器仍可回退。已保温的 Word 空闲 60 秒后退出；关闭最后一个 DocLens 标签约 4 秒后，空闲的私有 Word 和 WinRT PDF Worker 都会关闭。

明确打开第 1 页页首时，只导出首页预览。只有确认封面没有域、且通过下一页分节符与后续内容隔开时，才把目录修补移到首页绘制之后；无法确认则先修补。非首页仍按标题或滚动位置定位，可使用两页切片。首屏仅优先光栅化目标页，完整 PDF 保持打印质量与锚点，搜索待完整 PDF 就绪后执行。

**持久化首页预览缓存**（`persist_home_preview_cache`，默认 `false`）：仅在启用时，全本导出被中断后才能复用未修改文档的首页预览。缓存按内容指纹、后端、缓存版本和修订开关隔离，计入磁盘配额；完整 PDF 就绪后清理。关闭时不保留 `preview_home_*.pdf`；临时画布以及 Word 与 WinRT 传递所用的临时 PDF、栅格图在导出结束或取消后清理。

运行 `tests/cold_home.ps1 -Pragtical <安装目录> -Sample <19页样本DOCX>` 可在隔离目录中分组统计实际首页绘制的分位数与各阶段耗时。`-DwellRuns` 测试阅读 1.5/3 秒后切换，`-ReadingBaselineRuns` 交错测量阅读首屏，`-ResourcePaths` 测试预导出热命中和纯视觉路径，`-Lifecycle` 验证最后标签关闭、空闲与宿主退出清理。

- **默认打开模式 (`default_mode`)**：**阅读模式** *（默认）* / **准确格式模式** / **记住上次使用的模式**
- **从系统打开方式 / 双击启动时的默认模式 (`os_open_mode`)**：**跟随默认打开模式** *（默认）* / 可单独固定从资源管理器「打开方式」或命令行打开文档时直接进入阅读或准确格式模式。

### 准确格式中的 Word 目录

若 `.doc` 或 `.docx` 的目录项标题能唯一匹配到正文段落，DocLens 可在导出时补回缺失的 `_Toc…` 书签。不会改动源文件、正常目录项或有歧义的匹配。重新分页后，标题锚点可用于阅读模式与准确格式之间的滚动同步。Word 使用 Windows COM；LibreOffice 使用随附的 Python/UNO 或相容的系统 `python3-uno`（例如 Ubuntu），在独立配置目录中导出，UNO 缺失或失败时回退到普通 `soffice`。Linux 普通阅读不会启动 LibreOffice，旧格式需要转换或显式开启预导出时除外。

旧 Linux 版式缓存会为几何与 UNO 升级重建一次，Windows v3 缓存契约不变。安装 UNO 或更换字体后，可用**重新加载**或**清除 DocLens 缓存**重建已缓存的导出文件。实际页数取决于 LibreOffice 可用字体。

### 可选的 PDF 文本层

**准确格式透明文字层**（`exact_text_layer`，默认 `true`）支持对 PDF 或 Office 导出页面的内嵌文字选字、复制、搜索。关闭后仅显示页面并支持拖拽平移，不加载 PDFium、不探测 `pdftotext`、不写 `pdf-text-*` 缓存；按 `Ctrl+F` 会提示文字层已关闭。启用时，文本提取与页面渲染相互独立：

1. DocLens 优先通过 LuaJIT FFI 加载本机兼容的 **PDFium**。将 `config.plugins.doclens.pdfium_path` 设为兼容动态库的绝对路径（例如 `C:\path\to\pdfium.dll`），可替代自动查找。Linux 仅探测标准库路径和解析后的 `soffice` 程序目录（`libpdfium.so` / `libpdfiumlo.so`）。PDFium 为可选依赖，插件不捆绑 DLL 或共享对象。
2. 找不到可用的 PDFium 时，可回退到 **Poppler** 的 `pdftotext -bbox-layout`。文字坐标用同套工具的 `pdfinfo` 旋转信息校正。将 Poppler 加入 `PATH`，或用 `DOCLENS_PDFTOTEXT_PATH` 指定其可执行文件。Git for Windows 等环境里的同名 Xpdf 命令不提供文字坐标，DocLens 会跳过它。
3. 两种后端都不可用时，准确格式模式仍可正常渲染、缩放和平移。选字、搜索和复制需要可提取的文本层；不含内嵌文字的扫描件无法搜索，DocLens 不执行 OCR。

### Linux 依赖与复测

- OOXML 解包使用 `unzip`，也可用 libarchive 的 `bsdtar`；GNU `tar` 无法解 ZIP。需要「外部打开」或「显示所在文件夹」时安装 `xdg-utils`。
- 准确格式使用 LibreOffice 导出，光栅化可选 Poppler（`pdfinfo` + `pdftoppm`）或独立 MuPDF（`mutool pages` + `mutool draw`）。两路按需出图及高清重绘均处理 CropBox 和旋转页；仅有 MuPDF 光栅化时不会获得透明文字层。
- 运行 `bash tests/linux_wsl.sh /path/to/pragtical /path/to/作品说明书.docx` 可复跑隔离测试（需要两套渲染工具与相容的 UNO）。严格的 19 页样本断言需要匹配的 CJK 字体，可设 `DOCLENS_WSL_FONTS` 指向已有 Windows 字体目录，仅用于测试。也可用 `DOCLENS_WSL_UNO_DEB` 指向匹配版本的 Ubuntu `python3-uno` 包，只解包到临时目录，不安装到系统。设 `DOCLENS_WSL_GUI=1` 追加真实 X11/WSLg 窗口测试；不设则仅为无头 CLI/MockGPU。脚本不打开正式 USERDIR，样本复制到 `/tmp`，日志写入 `/tmp/doclens-wsl-acceptance.log`。
- 核对 100%、200%、300% 缩放下的 PDF 几何、文字墨迹与搜索/拖选高亮，可运行[零浏览器对齐回归测试](tests/pdf_alignment.md)。

---

## 分阶段实测耗时与内存指标（Windows + Word COM + WinRT）

> 以下严格区分 **Office COM 整份导出耗时** 与 **PDF 按需光栅化耗时**，不把 300 页纯 PDF 的首屏速度与 Word 冷启动混为一谈：

| 测试场景 | 阶段 / 指标 | 实测数据 | 说明与适用边界 |
| :--- | :--- | :--- | :--- |
| **短文档 DOCX（`sample_zh.docx`）** | 准确模式 Word COM 冷启动（打开 / 导出 / 总耗时） | `open_ms=330.6 ms` / `export_ms=1066.1 ms` / `word_ms=6966.5 ms` | 含拉起与释放独立 `WINWORD.EXE`；热缓存命中后无需再启动 Word。 |
| **300 页非对称 DOCX（`sample_long_300p.docx`）** | 阅读模式冷启动（`223 KB` Markdown，`1,329` 块，`30` 章） | **`317.6 ms`** | 纯 Lua 解压 + XML 解析 + `MarkdownView` 异步解析就绪。 |
| **300 页非对称 DOCX（`sample_long_300p.docx`）** | Word COM 冷导出 + 标题锚点（打开 / 导出 / 锚点 / 总耗时） | `345.7 ms` / `6,677.6 ms` / `1,455 ms`（`30` 个锚点）/ **`12,090.8 ms`** | 整份 300 页文档冷启动导出 PDF 与提取标题位置。 |
| **300 页非对称 DOCX（`sample_long_300p.docx`）** | WinRT 检页 + 首页渲染 + 冷启动总计 | `load_ms=58.4 ms` / `inspect_ms=21.6 ms` / 全程冷启动 `13,557.2 ms`（`init_pngs=1`） | 仅光栅化首屏页；二次打开命中缓存仅 **`6.9 ms`**（`cache_hit=true`）。 |
| **300 页 PDF（`sample_long_300p.pdf`）** | 首屏按需渲染与单页热渲染 | 首屏 **`984.9 ms`**（仅生成 `1` 张 PNG）；常驻 Worker 单页热渲染 `~34–37 ms` | 无需启动 Word，常驻 Worker 同 PID 复用。 |
| **300 页 PDF 往返跨页（15 站，默认 `128 MiB` 预算）** | LRU 缓存与 OS 真实内存（`PrivateUsage`） | LRU 封顶 `125.73 MiB`（触发 `13` 次淘汰）；OS 私有内存 `76.56` → 峰值 `243.64` → 关闭自动回收至 **`87.78 MiB`** | 每淘汰 `32 MiB` 与关闭标签时主动 `collectgarbage("collect")`，关闭后相对基线仅余 `+11.22 MiB`。 |
| **跨模式锚点滚动同步** | 非对称 11 页 & 300 页 DOCX 第 20 章 | 11 页第 2 章准确落点 **第 6 页**（纯比例误落第 1 页）；回切偏差 **`0.8 px`**；300 页第 20 章落点 **第 191/191 页**（纯比例误落第 182 页） | 基于 Word 标题 `(page, y_ratio)` 与 `MarkdownView` 标题坐标分段线性插值。 |

> **测试口径说明**：自动化压测通过 Pragtical 无头 CLI（`pragtical.com run`，`MockGPU` 渲染器，绘制分派耗时 `0.003 ms`）测量。`MockGPU` 不包含真实桌面窗口的 SDL GPU 纹理上传与垂直同步呈现开销，实际桌面拖拽与滚动跟手度需在 Pragtical 图形界面窗口中进行真机体感确认。

---

## 快捷键与操作

| 快捷键 | 功能 |
| :--- | :--- |
| `Ctrl+Shift+M` | 一键切换 **阅读模式 ↔ 准确格式模式**（带标题锚点定位同步） |
| `Ctrl+Alt+R` | 切换显示/隐藏 **修订痕迹与批注**（阅读模式标红及准确模式原生 Word 批注） |
| `Ctrl+=` / `Ctrl+-` / `Ctrl+0` | 准确格式模式放大 / 缩小 / 适应宽度 |
| `PageDown` / `PageUp` | 下一页 / 上一页 |
| `Ctrl+Shift+F11` | 切换准确格式全屏（也可点击工具栏全屏按钮） |
| `Ctrl+F` | 打开或聚焦文内搜索条（需要文本层） |
| 搜索条内 `Enter` / `Shift+Enter`，或 `F3` / `Shift+F3` | 下一个 / 上一个搜索结果 |
| `Ctrl+C` | 复制选中文字（阅读模式或准确格式文本层） |
| `Esc` | 搜索条打开时先关闭搜索条，否则退出文档全屏 |
| `F5` | 刷新当前文档并重建缓存 |

**缩放与平移：** 放大、缩小时以视口中心为锚点，接近页面边缘时会限制滚动位置。放大后可用滚动条或拖动查看右侧和底部。无论工具栏处于哪种模式，都可中键拖动，或按住 `Space` 再用左键拖动。切换为**拖动**后，可直接左键拖动页面；在**选字**模式下，左键拖过文字可选字，在页面空白处或没有可用文本的页面上则可平移。

**搜索与全屏：** 搜索会高亮匹配项并滚动到当前结果，支持跨页定位。文档全屏会暂时隐藏编辑器面板，退出后恢复原窗口与面板布局。如果 Pragtical 原本已处于全屏状态，退出文档全屏后仍保持窗口全屏。

---

## 安装与 Windows 关联设置

### 方式一：通过 PPM / 官方插件管理器安装（推荐，全平台适用）

现已正式收录进 [`pragtical/plugins`](https://github.com/pragtical/plugins) 官方插件目录！一行命令即可安装：

```sh
ppm install doclens
```

- 也可以直接在 Pragtical 中打开 **工具 > 插件管理器 (Plugin Manager)**，搜索 **`doclens`** 一键安装。
- *（可选）* 如需跟踪 `main` 分支最新提交，可先执行 `ppm repo add https://github.com/TongshiWang/pragtical-doclens.git:main`。

### 方式二：PowerShell 脚本安装（Windows）

```powershell
# 安装插件到 Pragtical USERDIR
.\install.ps1

# 安装并同时向 Windows 注册全部 16 种支持格式到“打开方式 / 默认应用”候选列表
.\install.ps1 -RegisterAssociations

# 卸载插件（附加 -PurgeCache 可一并彻底删除缓存的 PDF 与页面图像）
.\uninstall.ps1 -PurgeCache
```

*(注册关联脚本仅写入 `OpenWithProgids`、`SupportedTypes` 与 `Capabilities\FileAssociations`，把 Pragtical 加入合法的“打开方式/默认应用”候选列表，不会强行抢占你当前的默认 Word/PDF 程序；想设成系统默认时只需在 Windows 右键“打开方式 → 始终”或在系统设置中选择 Pragtical 即可。)*

### 方式三：手动安装

将本仓库中的 `plugins/doclens/` 复制到 `<USERDIR>/plugins/doclens/` 后重启 Pragtical。

---

## 已知限制与后续路线（Roadmap）

- **文本提取限制**：选字与搜索依赖 PDF 内嵌文字的编码。Word 文档或演示文稿若导出后没有可用的文本层，可按 `Ctrl+Shift+M` 切换到阅读模式。
- **分屏双镜预览（Split Preview）规划**：在顶部工具栏提供一键分屏对照开关，同一 Word / 演示文稿可左右并排同时打开 **阅读模式**（快速流式阅读、划词复制、搜索与演讲者备注）与 **准确格式模式**（原版排版、公式与合并单元格核对），并复用现有标题/幻灯片锚点实现双栏联动滚动与一键收起。

---

## 许可证

[MIT License](LICENSE)
