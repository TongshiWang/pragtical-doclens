# pragtical-doclens（文档双镜）

[English](README.md) | **简体中文**

[![Pragtical mod-version](https://img.shields.io/badge/Pragtical-mod--version%203-3574F0.svg)](https://pragtical.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**DocLens** 是为 [Pragtical](https://pragtical.dev/) 打造的双模式文档阅读插件，支持直接在编辑器标签页内查看 **Word（`.docx` / `.doc`）** 与 **PDF（`.pdf`）** 文档，彻底告别内置 browser/CEF 上百兆体积，兼顾极速护眼阅读与 100% 原版排版核对：

1. **阅读模式（纯 Lua + 原生 `MarkdownView`）**：
   - 毫秒级秒开（~150–200 ms）、零浏览器内核开销、完美适配当前编辑器暗色/亮色主题、窄屏分栏自动换行、直接划词复制。
   - 完整支持多级标题大纲（含 `w:outlineLvl` 与 `w:basedOn` 继承链）、有序/无序列表、标准表格、内嵌图片，以及可选的**显示修订与批注**开关（`{++新增++}`、`{--删除--}`、`[cN]`、`[fn:N]`）。
   - 遇到合并单元格/嵌套复杂表格时主动给出提示，方便一键切到精确版式核对。
2. **准确格式模式（零 CEF 高保真分页视图）**：
   - 自动调用本机 Microsoft Word COM / WPS COM / LibreOffice 生成原版 PDF（按 `路径 + mtime + size` 智能缓存，二次切换毫秒秒开），Windows 10/11 直接使用系统原生 `Windows.Data.Pdf` 渲染高清多页图像，支持自适应宽度、缩放与滚轮平滑浏览。

---

## 自定义默认启动模式（含 Windows「打开方式」）

打开 **工具 > 设置 > 插件 > DocLens（文档双镜）**，可自由决定启动与打开方式：

- **默认打开模式 (`default_mode`)**：
  - **阅读模式（Reading Mode）** *（默认）*
  - **准确格式模式（Exact Layout Mode）**
  - **记住上次使用的模式（Remember Last）**
- **从系统打开方式 / 双击启动时的默认模式 (`os_open_mode`)**：
  - **跟随默认打开模式** *（默认）*
  - 可单独指定从 Windows 资源管理器「打开方式」或命令行打开文档时直接进入 **阅读模式**、**准确格式模式** 或 **记住上次模式**。

---

## 快捷键与操作

| 快捷键 | 功能 |
| :--- | :--- |
| `Ctrl+Shift+M` | 一键切换 **阅读模式 ↔ 准确格式模式** |
| `Ctrl+Alt+R` | 阅读模式下切换显示/隐藏 **修订痕迹与批注** |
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

## 许可证

[MIT License](LICENSE)
