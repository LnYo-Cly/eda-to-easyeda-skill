# eda-to-easyeda-skill

[English](README.md) | **简体中文**

[![CI](https://github.com/LnYo-Cly/eda-to-easyeda-skill/actions/workflows/ci.yml/badge.svg)](https://github.com/LnYo-Cly/eda-to-easyeda-skill/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform: Windows | macOS | Linux](https://img.shields.io/badge/Platform-Windows%20%7C%20macOS%20%7C%20Linux-lightgrey.svg)](#环境要求)
[![Dependencies: Zero Python / Zero Node](https://img.shields.io/badge/Runtime-Zero%20Python%20%7C%20Zero%20Node-brightgreen.svg)](#环境要求)

面向 AI Agent 与硬件工程师的 **外部 EDA → 嘉立创EDA专业版（EasyEDA Pro）/ CBB 复用模块** 零依赖批量转化 Skill。支持自动识别并转换 **Altium Designer、Protel、KiCad、EAGLE、PADS、LTspice、OrCAD/Allegro ASCII** 等格式，内置自动修复原理图与 PCB 的 Board 绑定、自动关联原理图↔PCB 封装、自动同步未修改的 AD 默认过孔规则、生成 `cbb_project: true` 复用模块、可选运行原理图/PCB DRC 体检，并一键输出 `REPORT.md`、JSON 日志与离线可视化 `dashboard.html` 看板。

---

## 安装方式

### 方式一：一行命令安装（推荐，支持 `skills.sh`）

自动识别并安装到 **Claude Code、Codex CLI、Cursor、Antigravity、OpenCode** 等主流 AI 工具：

```bash
npx skills add LnYo-Cly/eda-to-easyeda-skill
```

### 方式二：交给 AI Agent 自己安装（复制即用）

把下面这段话直接发给你的 AI 助手（Claude Code / Cursor / Codex / Antigravity 等），它会自动完成安装和环境体检：

```text
请帮我从 https://github.com/LnYo-Cly/eda-to-easyeda-skill 安装 eda-to-easyeda skill：
优先执行 `npx skills add LnYo-Cly/eda-to-easyeda-skill`；如果本机没有 npx，就直接 git clone 到我的 skills 目录（命名为 eda-to-easyeda）。
安装完成后，请运行它的 `-Doctor` / `--doctor` 检查，帮我确认本机嘉立创EDA专业版 CLI 环境是否就绪。
```

### 方式三：手动 `git clone` 或下载 ZIP

```bash
# 通用 Agent 目录（Antigravity / Codex / OpenCode 等）
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.agents/skills/eda-to-easyeda

# Claude Code
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.claude/skills/eda-to-easyeda

# Cursor（项目级）
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git .cursor/skills/eda-to-easyeda
```

也可以直接下载仓库压缩包（<https://github.com/LnYo-Cly/eda-to-easyeda-skill/archive/refs/heads/main.zip>），解压后放入对应 AI 工具的 `skills/eda-to-easyeda` 目录。

---

## 快速上手（直接对 AI 说话）

装好后无需记任何命令，直接用自然语言让 AI 执行：

- **批量把压缩包/目录转成嘉立创 CBB 复用模块：**
  > 「帮我把 `./boards.zip` 里的 EDA 工程全部转成嘉立创EDA专业版 CBB 复用模块，并生成验收报告和可视化看板。」
- **转化 + 自动跑 DRC 电气规则体检：**
  > 「把 `./my-altium-board` 转成嘉立创 CBB，顺便开启 `--drc` 检查并帮我汇总原理图和 PCB 的 DRC 报错。」
- **已有 `.epro2` 极速批量转 CBB（不启动客户端）：**
  > 「用 `--cbb-only` 把 `./exports` 目录里所有的 `.epro2` 批量改造成 CBB 复用模块（`cbb_project: true`）。」

---

## 命令行独立运行（无需 AI Agent）

**Windows（PowerShell 5.1 与 PowerShell 7+ 通用，无需 Python / Node）：**

```powershell
# 1. 1 秒环境体检
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" -Doctor

# 2. 全量批量转化 + 生成 CBB + DRC 体检明细 + 断点续传 + 一键打包 deliverable.zip
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -InputPath "D:\boards.zip" `
  -OutputDir "D:\out" `
  -Cbb -RunDrc -Resume -Pack

# 3. 已有 .epro2 极速批量转 CBB（无需启动客户端；同样自动修复默认过孔规则与原理图封装关联）
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -CbbOnly -InputPath "D:\epro2_dir" -OutputDir "D:\out"

# 如需关闭某项自动修复，可追加：-NoSyncViaRules -NoLinkFootprints
```

**macOS / Linux（兼容 macOS 自带 Bash 3.2+）：**

```bash
# 1. 1 秒环境体检
bash ./scripts/convert.sh --doctor

# 2. 全量批量转化 + 生成 CBB + DRC 体检明细 + 断点续传 + 一键打包 deliverable.zip
bash ./scripts/convert.sh \
  --input "/path/to/boards.zip" \
  --output "/path/to/out" \
  --cbb --drc --resume --pack

# 3. 已有 .epro2 极速批量转 CBB（无需启动客户端；同样自动修复默认过孔规则与原理图封装关联）
bash ./scripts/convert.sh \
  --cbb-only --input "/path/to/epro2_dir" --output "/path/to/out"

# 如需关闭某项自动修复，可追加：--no-sync-via-rules --no-link-footprints
```

---

## 支持的外部 EDA 格式

| 源 EDA 软件 | 自动识别的后缀 | 处理方式 |
| :--- | :--- | :--- |
| **Altium Designer** | `.SchDoc`、`.PcbDoc`、旧版 OLE2 `.Sch` | 支持多页原理图依次合并导入同一工程，并自动修复同一 `Board` 绑定 |
| **Protel** | 旧版 ASCII `.Sch`、`.Pcb` | 按 `Protel` 模式导入 |
| **KiCad** | `.kicad_pro`、`.kicad_sch`、`.kicad_pcb` | 自动整理打包后按 `KiCad` 模式导入 |
| **EAGLE** | `.sch`、`.brd` | 通过文件魔数与 Cadence Allegro `.brd` 自动区分后导入 |
| **PADS** | `.asc`、`.pcb` | 按 `PADS` 模式导入 |
| **LTspice** | `.asc`（含 `Version 4` 文件头） | 自动与 PADS `.asc` 区分后按 `LTspice` 模式导入 |
| **OrCAD / Allegro（ASCII）** | `.edf`、`.edif`、`.xml`、`.ebrd`、`.edra`、`.alg` | 打包后按 `OrCAD` / `Allegro` 模式导入 |
| **OrCAD / Allegro（二进制）** | 私有二进制 `.DSN`、`.brd` | 自动安全拦截并标为 `BLOCKED_CADENCE_BINARY`，给出官方前置导出指引 |
| **EasyEDA / 嘉立创EDA** | `.epro`、`.epro2` | 支持重新导出，或用 `--cbb-only` 毫秒级直转 CBB |

---

## 已内置解决的真实工程坑点

如果直接让大模型调用通用 CLI 去批量转几十块板子，既费 Token 又容易反复踩坑。本 Skill 将确定性流程全部固化到脚本里（0 Token、高稳定）：

1. **客户端连接快速检测与读文件白名单**：启动前自动通过 `doctor` 检测客户端桥接状态（未打开客户端时秒级给出中文/英文提示并退出，避免干等超时）；导入文件自动暂存到客户端 `projects/` 临时子目录并剔除路径斜杠，结束后自动清理，0 残留。
2. **多页原理图支持 + 修复 PCB 未绑定到同一 Board**：支持将工程内所有 `.SchDoc` / `.Sch` 原理图分页全部导入同一工程，并自动同步修复 `.eprj3`、`.epcb2` 与 `.epro2`（`.epru`）中的 Board 绑定，通过回导接口验真。
3. **自动关联原理图 ↔ PCB 封装（消除 `MISSFOOTPRINT` 报错）**：顺序导入后原理图器件的封装字段往往为空，脚本通过 `Unique ID` 与位号（`Designator`）无歧义匹配 PCB 实际封装并自动回填（同一原理图符号对应多个不同 PCB 封装时自动克隆器件定义），且绝不覆盖已有封装（可用 `-NoLinkFootprints` / `--no-link-footprints` 关闭）。
4. **精准同步未修改的 AD 出厂默认过孔规则（消除海量误报）**：许多原厂 Altium 工程保留了出厂默认的 `50/28 mil` 锁死过孔规则，但板子上实际使用的是更小过孔（如 `14–30 mil`），导致导入后瞬间报出上千条过孔违规。脚本**仅在确认默认规则严格等于 AD 出厂锁死的 `50/28 mil` 时**，才按板子实际过孔范围扩展规则并将推荐值设为板子最常用过孔尺寸；**绝不修改任何物理过孔，也绝不放宽电气间距（Clearance）、网络表（Netlist）等安全规则**（可用 `-NoSyncViaRules` / `--no-sync-via-rules` 关闭）。
5. **自动 CBB 化并验真**：自动修改 `.epro2` 内 `project2.json` 的 `cbb_project: true`，并调用客户端 `extractProjectInfo` 校验 `cbbProject === true`。
6. **Windows 260 字符 `MAX_PATH` 防护**：超长工程名自动生成带哈希后缀的短名，中转路径极短，彻底避开长路径复制失败。
7. **无头会话卫生**：全程复用单个 `--headless` 会话并在 `finally`/`trap` 中销毁，绝不干扰用户已打开的客户端窗口。

---

## 环境要求

| 项目 | 说明 |
| :--- | :--- |
| **嘉立创EDA专业版 / EasyEDA Pro 桌面客户端** | **V4.1.70+**（推荐 **V4.1.118+**），半离线或全离线模式运行。自动探测国内版 `lceda-pro`（[lceda.cn](https://lceda.cn/page/download)）与海外版 `easyeda-pro`（[easyeda.com](https://easyeda.com/page/download)）。 |
| **脚本运行环境** | **Windows**：系统自带 PowerShell 5.1 或 PowerShell 7+（**无需 Python、无需 Node.js**）。**macOS / Linux**：Bash + `zip` / `unzip` + `python3` / `node` / `jq`。 |
| **可选增强** | `7z`（仅直接传入 `.7z` 压缩包时需要）；本地 [easyeda-viewer](https://github.com/easyeda/easyeda-viewer) + Node.js（仅需离屏批量渲染 PNG 预览图时配合 `--viewer-dir` 使用）。 |

---

## 输出目录结构

```text
<output_dir>/
├── REPORT.md                 # Markdown 转化、CBB 校验与 DRC 报错明细分类报告
├── dashboard.html            # 离线单文件可视化验收看板（支持搜索、筛选、DRC 明细展开、缩略图放大）
├── conversion_report.json    # 结构化日志（同时作为 --resume 断点续传缓存）
├── deliverable.zip           # 可选一键交付压缩包（加 -Pack / --pack 参数生成，解压即可看看板）
├── sources/                  # 规范递归解压后的源文件目录
└── output/
    ├── eprj3/<分类>/<工程ID>/   # 嘉立创EDA专业版文件夹工程（已完成 Board 绑定）
    ├── epro2/<分类>/<工程ID>.epro2
    ├── cbb/<分类>/<工程ID>_CBB.epro2   # CBB 复用模块（cbb_project: true）
    └── preview/<分类>/         # 可选 PNG 原理图/PCB 预览图
```

任意 `.epro2` / `_CBB.epro2` 均可在浏览器中拖入 [easyeda.github.io/easyeda-viewer](https://easyeda.github.io/easyeda-viewer/) 纯本地离线查看（不上传任何文件）。

## 相关官方项目

- [easyeda/easyeda-cli-skill](https://github.com/easyeda/easyeda-cli-skill) — 官方 EasyEDA Pro CLI 通用 Skill
- [easyeda/easyeda-viewer](https://github.com/easyeda/easyeda-viewer) — 官方离线单文件工程查看器

## 开源协议

[Apache License 2.0](LICENSE)
