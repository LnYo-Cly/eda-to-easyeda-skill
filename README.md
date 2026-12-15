# eda-to-easyeda-skill

**English** | [简体中文](#简体中文)

An AI Agent Skill and zero-dependency conversion pipeline that batch-converts external EDA schematics & PCBs (**Altium Designer, Protel, KiCad, EAGLE, PADS, LTspice, OrCAD/Allegro ASCII**) into **EasyEDA Pro / JLCEDA Pro (嘉立创EDA专业版)** projects (`.eprj3`, `.epro2`) and **CBB reuse modules** (`cbb_project: true`) — complete with automated verification and an offline HTML review dashboard.

- **Zero Python, Zero Node.js required** — native Windows PowerShell (compatible with both **PowerShell 5.1** and **PowerShell 7**) and macOS/Linux **Bash**.
- **Works with both editions** — auto-detects `easyeda-pro` (international) and `lceda-pro` (mainland China).
- **Production-hardened against real conversion pitfalls** — solves client read-whitelist staging, paired Schematic↔PCB Board binding, Windows 260-char `MAX_PATH` limits, legacy `.Sch` OLE2 auto-upgrade, and EAGLE vs. Allegro `.brd` disambiguation.
- **Agent-ready (`SKILL.md`)** — works with Claude Code, Codex CLI, Cursor, Antigravity, OpenCode, and any `SKILL.md`-compatible agent, or directly from the terminal.

---

## English

### Why This Skill Exists

Asking an LLM to drive raw EDA CLI commands from scratch on a batch of 20+ boards burns tokens and repeatedly hits subtle pitfalls (filesystem whitelists, unbound PCBs after sequential import, `MAX_PATH` failures on Windows, unclosed headless windows).

This skill follows **Deterministic Spine + AI at the Edges**:
1. **Deterministic scripts (`0 tokens`)** handle extraction, format detection, conversion, Board binding, CBB packaging (`cbb_project: true`), client-side verification, and reporting.
2. **The AI Agent** handles intent confirmation, exception diagnosis (e.g., Cadence binary files or missing PCBs), and optional value-add tasks (visual QA, LCSC BOM matching, CBB ports, DRC).

### Supported Formats

| External EDA | File Extensions | Behavior |
| :--- | :--- | :--- |
| **Altium Designer** | `.SchDoc`, `.PcbDoc`, legacy OLE2 `.Sch` | Auto-imports SCH + PCB into one project & binds them to the same Board |
| **Protel** | Legacy ASCII `.Sch`, `.Pcb` | Imported via `Protel` |
| **KiCad** | `.kicad_pro`, `.kicad_sch`, `.kicad_pcb` | Zipped cleanly and imported via `KiCad` |
| **EAGLE** | `.sch`, `.brd` | Magic-byte verified as EAGLE (not Allegro) and imported via `EAGLE` |
| **PADS** | `.asc`, `.pcb` | Imported via `PADS` |
| **LTspice** | `.asc` (`Version 4` header) | Auto-distinguished from PADS `.asc` and imported via `LTspice` |
| **OrCAD / Allegro (ASCII)** | `.edf`, `.edif`, `.xml`, `.ebrd`, `.edra`, `.alg` | Packaged and imported via `OrCAD` / `Allegro` |
| **OrCAD / Allegro (Binary)** | Raw `.DSN`, `.brd` | Safely flagged `BLOCKED_CADENCE_BINARY` with official ASCII pre-export instructions |
| **EasyEDA / JLCEDA** | `.epro`, `.epro2` | Re-imported / converted to CBB |

### Requirements

| Requirement | Details |
| :--- | :--- |
| **EasyEDA Pro / JLCEDA Pro desktop client** | **v4.1.70+** (v4.1.118+ recommended), running in Half-Offline or Offline mode. Download: [easyeda.com](https://easyeda.com/page/download) / [lceda.cn](https://lceda.cn/page/download) |
| **Shell runtime** | **Windows**: built-in PowerShell 5.1 or PowerShell 7 (no Python/Node needed). **macOS/Linux**: Bash + `zip`/`unzip` + `python3` or `perl` |
| **Optional** | `7z` (only for `.7z` archives); local [easyeda-viewer](https://github.com/easyeda/easyeda-viewer) + Node.js (only for headless PNG preview rendering) |

### Installation

Copy or clone this repository into your AI agent's skills directory:

```bash
# Claude Code
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.claude/skills/eda-to-easyeda

# Universal / Antigravity / Codex (.agents)
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.agents/skills/eda-to-easyeda
```

Then simply tell your AI agent:
> *"Convert all EDA projects inside `./my-boards.zip` into EasyEDA Pro CBB modules and generate a verification report."*

### Standalone CLI Usage (Without an AI Agent)

**Windows (PowerShell 5.1 or PowerShell 7):**

```powershell
# 1-second environment check
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" -Doctor

# Full batch conversion + CBB + optional DRC audit + resume
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -InputPath "C:\path\to\boards.zip" `
  -OutputDir "C:\path\to\out" `
  -Cbb -RunDrc -Resume

# Ultra-fast direct .epro2 -> CBB .epro2 patcher (no client launch needed)
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -CbbOnly -InputPath "C:\path\to\existing_epro2_dir" -OutputDir "C:\path\to\out"
```

**macOS / Linux:**

```bash
# 1-second environment check
bash ./scripts/convert.sh --doctor

# Full batch conversion + CBB + optional DRC audit + resume
bash ./scripts/convert.sh \
  --input "/path/to/boards.zip" \
  --output "/path/to/out" \
  --cbb --drc --resume

# Ultra-fast direct .epro2 -> CBB .epro2 patcher (no client launch needed)
bash ./scripts/convert.sh \
  --cbb-only --input "/path/to/existing_epro2_dir" --output "/path/to/out"
```

### Output Structure

```text
<output_dir>/
├── REPORT.md                 # Markdown conversion & verification summary table
├── dashboard.html            # Self-contained offline review dashboard
├── conversion_report.json    # Machine-readable audit log
├── sources/                  # Normalized extracted source tree
└── output/
    ├── eprj3/<group>/<id>/   # EasyEDA Pro folder projects (PCB bound to Board)
    ├── epro2/<group>/<id>.epro2
    ├── cbb/<group>/<id>_CBB.epro2   # CBB reuse modules (cbb_project: true)
    └── preview/<group>/      # Optional PNG previews (when --viewer-dir is provided)
```

To inspect any `.epro2` or `_CBB.epro2` in your browser with zero uploads, drag it into [easyeda.github.io/easyeda-viewer](https://easyeda.github.io/easyeda-viewer/) or a local build of [easyeda/easyeda-viewer](https://github.com/easyeda/easyeda-viewer).

---

## 简体中文

面向 AI Agent 与硬件工程师的 **外部 EDA → 嘉立创EDA专业版 / CBB 复用模块** 零依赖批量转化 Skill。支持自动识别并转换 **Altium Designer、Protel、KiCad、EAGLE、PADS、LTspice、OrCAD/Allegro ASCII** 等格式，输出 `.eprj3`、`.epro2`、CBB `.epro2`（`cbb_project: true`）以及完整验收报告与离线 HTML 看板。

### 核心特点

- **真正零依赖（无需 Python、无需 Node.js）**：Windows 使用系统自带 PowerShell（同时兼容 **PS 5.1** 与 **PS 7**），macOS / Linux 使用 Bash；只需本机安装嘉立创EDA专业版（`lceda-pro`）或海外版（`easyeda-pro`）桌面客户端（≥ V4.1.70）。
- **已内置解决全部实测工程坑点**：
  - 自动处理客户端 `projects/` 读文件白名单与纯文件名约束，结束后自动清理临时目录；
  - 自动修复顺序导入 `.SchDoc` + `.PcbDoc` 后 PCB 未绑定到同一 `Board` 的问题（同步修正 `.eprj3`、`.epcb2` 与 `.epro2` 内的 `.epru`）；
  - 自动生成 CBB（修改 `project2.json` 中 `cbb_project: true`）并通过客户端 `extractProjectInfo` 与回导接口双重校验；
  - 自动规避 Windows 260 字符 `MAX_PATH` 限制、自动将旧版二进制 `.Sch` 按 `.SchDoc` 导入、自动通过文件魔数区分 EAGLE `.brd` 与 Cadence Allegro `.brd`；
  - 全程复用单个无头 CLI 会话并在结束时自动销毁，绝不干扰用户已打开的客户端窗口。

### 安装为 AI Skill

将本仓库克隆到对应 AI 工具的技能目录即可：

```bash
# 通用路径（Antigravity / Codex 等）
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.agents/skills/eda-to-easyeda

# Claude Code
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.claude/skills/eda-to-easyeda
```

安装后直接对 AI 说：
> “帮我把这个压缩包/目录里的工程批量转成嘉立创EDA专业版 CBB 复用模块，并出验收报告。”

### 命令行直接运行

**Windows（PowerShell 5.1 / 7 通用）：**

```powershell
# 1 秒环境体检
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" -Doctor

# 全量批量转换 + CBB + 可选 DRC 体检 + 断点续传
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -InputPath "D:\boards.zip" -OutputDir "D:\out" -Cbb -RunDrc -Resume

# 已有 .epro2 极速批量转 CBB（无需启动客户端）
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -CbbOnly -InputPath "D:\epro2_dir" -OutputDir "D:\out"
```

**macOS / Linux：**

```bash
bash ./scripts/convert.sh --doctor
bash ./scripts/convert.sh --input /path/to/boards.zip --output /path/to/out --cbb --drc --resume
bash ./scripts/convert.sh --cbb-only --input /path/to/epro2_dir --output /path/to/out
```

### 相关官方项目

- [easyeda/easyeda-cli-skill](https://github.com/easyeda/easyeda-cli-skill) — 官方 EasyEDA Pro CLI 通用技能包
- [easyeda/easyeda-viewer](https://github.com/easyeda/easyeda-viewer) — 官方离线单文件工程预览器（在线本地渲染版：[easyeda.github.io/easyeda-viewer](https://easyeda.github.io/easyeda-viewer/)）

## License

[Apache License 2.0](LICENSE)
