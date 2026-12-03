# pragtical-doclens（文档双镜）

[English](README.md) | **简体中文**

[![Pragtical mod-version](https://img.shields.io/badge/Pragtical-mod--version%203-3574F0.svg)](https://pragtical.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**DocLens（文档双镜）** 是为 [Pragtical](https://pragtical.dev/) 打造的双模式文档阅读插件，支持直接在编辑器标签页内查看 **Word（`.docx` / `.doc`）** 与 **PDF（`.pdf`）** 文档，免去内置浏览器/CEF 上百兆体积，兼顾毫秒级护眼流式阅读、跨模式锚点定位同步与原版打印版式核对：

1. **阅读模式（纯 Lua + 原生 `MarkdownView`）**：
   - 秒级打开、零浏览器内核开销、自动匹配当前编辑器暗色/亮色主题、窄屏分栏自动换行、直接划词复制，并支持大纲标题（含 `w:outlineLvl` 与样式 `basedOn` 继承链）、列表、表格、嵌入/浮动图片与 **修订痕迹及批注** 切换（`{++新增++}`、`{--删除--}`、`[cN]`、`[fn:N]`）。
   - **安全解包与 XML 容错**：解压 `.docx` 前先执行纯 Lua Central Directory + Local File Header 双重一致性校验（拦截路径穿越 / ZIP Slip、符号链接/重解析点、解压炸弹）以及解包目录落地审计；支持基于 `mc:Choice Requires` 命名空间严格校验的 `mc:AlternateContent` 分支选择，对合并单元格/嵌套表格、OMML 公式（`m:oMath`）与复杂图表对象给出明确切换提示。
2. **准确格式模式（原版打印版式预览）**：
   - 自动通过**全局 FIFO 串行队列**调度本机 Microsoft Word COM / WPS COM / LibreOffice 生成原版 PDF（开启顶部 **Revisions** 时可按 Word 原生修订批注模式 `Item = 7` 导出），随后极速读取总页数与每页真实宽高建立无跳动占位布局，并**仅优先光栅化当前视口及前后 1–2 页**。
   - **常驻 Worker、高清重绘与内存预算**：Windows 10/11 复用空闲自动退出的 `Windows.Data.Pdf` 常驻 Worker（异常退出自动重建），放大视图直接重绘原版 PDF；按字节预算执行 **Page Canvas LRU 淘汰**（默认 `128 MiB`）并在累计淘汰每 `32 MiB` 及关闭标签页时主动回收底层 C++ Canvas 像素缓存。
   - **跨模式标题与页码锚点同步（`Ctrl+Shift+M`）**：随 Office PDF 导出提取 Word 原生标题 `(page, y_ratio)` 锚点（并保留 OOXML `page_hint` 回退），结合 `MarkdownView` 标题纵坐标做分段线性插值，解决稀疏/密集混排文档下按纯百分比跳转偏移数页的问题。
   - 采用“零 I/O `mtime:size` 快速轮询 + 全量流式内容哈希指纹 + 版本号（`schema_version = 2`）原子写入”，安全防止误命中陈旧缓存。

*(注：插件自身保持纯 Lua 轻量分发；`.docx`/`.doc` 的准确格式导出依赖本机已安装的 Office 套件及系统 PDF 渲染能力。)*

---

## 支持与暂不支持的文档格式

| 扩展名 | 阅读模式 | 准确格式模式 | 依赖与已知边界 |
| :--- | :--- | :--- | :--- |
| **`.docx`** | ✅ 纯 Lua 原生解析（无需安装 Office） | ✅ Office 导出 PDF → 按需光栅化 | 加密/密码保护（OLE 容器）`.docx` 会被提前识别并给出中文提示；阅读模式遇到公式/复杂图表或合并嵌套表格会提示按 `Ctrl+Shift+M` 切换准确模式。 |
| **`.doc`** | ✅ 先经本机 Office 转为缓存 `.docx`，再走 Lua 解析 | ✅ 经本机 Office 导出 PDF → 按需光栅化 | 旧版二进制 `.doc` **两种模式都依赖**本机已安装 Word / WPS / LibreOffice 之一。 |
| **`.pdf`** | ❌ 不适用（直达原版视图） | ✅ 直连 WinRT / `pdftoppm` / `mutool`（无需 Office） | 默认接管；可在设置中通过 `handle_pdf` 关闭。 |

**暂未支持**：`.rtf`、`.odt`、`.wps`、`.xlsx`/`.xls`、`.pptx`/`.ppt`、`.epub`、`.djvu`（保持 Pragtical 默认行为）。

---

## 转换与渲染引擎兼容矩阵

| 运行环境与后端 | 当前验证状态 | 说明与已知限制 |
| :--- | :--- | :--- |
| **Windows 10/11 — Microsoft Word COM (`Word.Application`) + WinRT `Windows.Data.Pdf`** | **✅ 已完成真机全链路验证** | 实测通过：无批注（`print_fast`）与带修订批注（`print_markup`）导出、标题锚点提取、全局串行排队、导出中途取消、加密文档拦截、高倍高清重绘、300 页长 PDF / 300 页长 DOCX 压测与 Worker 强杀自动重启。 |
| **Windows 10/11 — WPS Office COM (`KWPS.Application`) + WinRT `Windows.Data.Pdf`** | **⚠️ 已实现回退路径 — 待 WPS 真机实测** | 代码通过 `KWPS.Application` / `Kwps.Application` 调用同一套 COM 包装并自带 `ExportAsFixedFormat` / `SaveAs2` 降级，但当前测试机未安装 WPS，修订参数与 COM 行为兼容性仍需 WPS 真机验证。 |
| **Windows / Linux / macOS — LibreOffice (`soffice --headless`)** | **⚠️ 已实现回退路径 — 待 LibreOffice 真机实测** | 使用 `--headless --convert-to pdf`（Linux/macOS 配合 `pdftoppm` 或 `mutool`）；中文字体回退和分页细节可能与 Word 有差异，且不支持 Word 原生批注气泡导出。 |

---

## 自定义默认启动模式（含 Windows「打开方式」）

打开 **工具 > 设置 > 插件 > DocLens（文档双镜）**，可自由决定启动与打开方式：

- **默认打开模式 (`default_mode`)**：**阅读模式** *（默认）* / **准确格式模式** / **记住上次使用的模式**
- **从系统打开方式 / 双击启动时的默认模式 (`os_open_mode`)**：**跟随默认打开模式** *（默认）* / 可单独固定从资源管理器「打开方式」或命令行打开文档时直接进入阅读或准确格式模式。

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
| `F5` | 刷新当前文档并重建缓存 |

---

## 安装与 Windows 关联设置

```powershell
# 安装插件到 Pragtical USERDIR
.\install.ps1

# 安装并同时向 Windows 注册 .docx / .doc / .pdf 到“打开方式 / 默认应用”候选列表
.\install.ps1 -RegisterAssociations
```

*(注册关联脚本仅把 Pragtical 写入合法的“打开方式/默认应用”可选列表，不会强行抢占你当前的默认 Word/PDF 程序；想设成系统默认时只需在 Windows 右键“打开方式 → 始终”或在系统设置中选择 Pragtical 即可。)*

---

## 已知限制与后续路线（Roadmap）

- **已知限制**：准确格式模式目前为基于 Page Canvas 的图像化版式预览，尚不支持直接在 PDF 页面图像内进行鼠标划词复制与 `Ctrl+F` 文内高亮搜索（如需复制 `.docx`/`.doc` 正文，请按 `Ctrl+Shift+M` 切换至阅读模式）。
- **下一阶段（V2）规划**：在**保留 WinRT 渲染管线不变**的前提下，于 Canvas 之上叠加透明交互文本层（首选按需探测可选 `pdfium.dll` + LuaJIT FFI，其次复用 `pdftotext -bbox-layout` 作为零二进制依赖回退），支持准确格式模式下的划词高亮、复制与 `Ctrl+F` 全文定位。

---

## 许可证

[MIT License](LICENSE)
