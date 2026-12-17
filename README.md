# eda-to-easyeda-skill

**English** | [简体中文](README.zh-CN.md)

[![CI](https://github.com/LnYo-Cly/eda-to-easyeda-skill/actions/workflows/ci.yml/badge.svg)](https://github.com/LnYo-Cly/eda-to-easyeda-skill/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform: Windows | macOS | Linux](https://img.shields.io/badge/Platform-Windows%20%7C%20macOS%20%7C%20Linux-lightgrey.svg)](#requirements)
[![Dependencies: Zero Python / Zero Node](https://img.shields.io/badge/Runtime-Zero%20Python%20%7C%20Zero%20Node-brightgreen.svg)](#requirements)

An AI Agent Skill and zero-dependency batch conversion pipeline that converts external EDA schematics & PCBs (**Altium Designer, Protel, KiCad, EAGLE, PADS, LTspice, OrCAD/Allegro ASCII**) into **EasyEDA Pro / JLCEDA Pro** projects (`.eprj3`, `.epro2`) and **CBB reuse modules** (`cbb_project: true`), complete with automated Board-binding repair, SCH↔PCB footprint linking, untouched Altium default via-rule sync, optional DRC auditing, and an offline HTML review dashboard.

---

## Installation

### Option 1: One-Command Install via `skills` CLI (Recommended)

Works automatically with **Claude Code, Codex CLI, Cursor, Antigravity, OpenCode**, and any Agent Skills-compatible client:

```bash
npx skills add LnYo-Cly/eda-to-easyeda-skill
```

### Option 2: Let Your AI Agent Install It Automatically

Copy and paste this prompt directly to your AI coding agent (Claude Code, Cursor, Codex, Antigravity, etc.):

```text
Install the eda-to-easyeda skill from https://github.com/LnYo-Cly/eda-to-easyeda-skill
by running `npx skills add LnYo-Cly/eda-to-easyeda-skill` (if npx is unavailable, git clone
the repository into my agent's skills directory as `eda-to-easyeda`). Once installed, run its
`-Doctor` / `--doctor` check to verify my local EasyEDA Pro / JLCEDA Pro CLI setup.
```

### Option 3: Manual Install (`git clone` or Download ZIP)

```bash
# Universal (.agents — Antigravity, Codex, OpenCode, etc.)
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.agents/skills/eda-to-easyeda

# Claude Code
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git ~/.claude/skills/eda-to-easyeda

# Cursor (project-level)
git clone https://github.com/LnYo-Cly/eda-to-easyeda-skill.git .cursor/skills/eda-to-easyeda
```

Or download the ZIP directly from GitHub (<https://github.com/LnYo-Cly/eda-to-easyeda-skill/archive/refs/heads/main.zip>) and extract it into your agent's `skills/eda-to-easyeda` folder.

---

## Quick Start (Prompting Your AI Agent)

Once installed, talk to your AI agent naturally:

- **Batch convert a zip / 7z / folder into CBB modules:**
  > *"Convert all EDA projects inside `./boards.zip` to EasyEDA Pro CBB modules and generate a verification report and dashboard."*
- **Convert + run DRC audit:**
  > *"Convert `./my-altium-board` to EasyEDA Pro CBB with `--drc` enabled and summarize any schematic or PCB DRC errors."*
- **Patch existing `.epro2` files into CBB modules (instant, no client launch):**
  > *"Batch convert all `.epro2` files in `./exports` to CBB modules (`cbb_project: true`) using `--cbb-only`."*

---

## Standalone CLI Usage (Without an AI Agent)

**Windows (compatible with both PowerShell 5.1 and PowerShell 7+):**

```powershell
# 1. 1-second environment diagnostics
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" -Doctor

# 2. Batch convert + CBB + optional DRC breakdown + resume + deliverable.zip pack
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -InputPath "C:\path\to\boards.zip" `
  -OutputDir "C:\path\to\out" `
  -Cbb -RunDrc -Resume -Pack

# 3. Direct .epro2 -> CBB .epro2 batch patcher (no client launch; also syncs AD default via rules & SCH-PCB footprints)
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\convert.ps1" `
  -CbbOnly -InputPath "C:\path\to\existing_epro2_dir" -OutputDir "C:\path\to\out"

# Optional opt-out flags for automatic repairs: -NoSyncViaRules -NoLinkFootprints
```

**macOS / Linux (Bash 3.2+):**

```bash
# 1. 1-second environment diagnostics
bash ./scripts/convert.sh --doctor

# 2. Batch convert + CBB + optional DRC breakdown + resume + deliverable.zip pack
bash ./scripts/convert.sh \
  --input "/path/to/boards.zip" \
  --output "/path/to/out" \
  --cbb --drc --resume --pack

# 3. Direct .epro2 -> CBB .epro2 batch patcher (no client launch; also syncs AD default via rules & SCH-PCB footprints)
bash ./scripts/convert.sh \
  --cbb-only --input "/path/to/existing_epro2_dir" --output "/path/to/out"

# Optional opt-out flags for automatic repairs: --no-sync-via-rules --no-link-footprints
```

---

## Supported External EDA Formats

| External EDA | File Extensions | Behavior |
| :--- | :--- | :--- |
| **Altium Designer** | `.SchDoc`, `.PcbDoc`, legacy OLE2 `.Sch` | Imports all SCH sheets + PCB into one project & binds both to the same Board |
| **Protel** | Legacy ASCII `.Sch`, `.Pcb` | Imported via `Protel` |
| **KiCad** | `.kicad_pro`, `.kicad_sch`, `.kicad_pcb` | Packaged cleanly and imported via `KiCad` |
| **EAGLE** | `.sch`, `.brd` | Magic-byte verified as EAGLE (disambiguated from Allegro `.brd`) |
| **PADS** | `.asc`, `.pcb` | Imported via `PADS` |
| **LTspice** | `.asc` (`Version 4` header) | Auto-distinguished from PADS `.asc` and imported via `LTspice` |
| **OrCAD / Allegro (ASCII)** | `.edf`, `.edif`, `.xml`, `.ebrd`, `.edra`, `.alg` | Packaged and imported via `OrCAD` / `Allegro` |
| **OrCAD / Allegro (Binary)** | Raw binary `.DSN`, `.brd` | Safely flagged `BLOCKED_CADENCE_BINARY` with official ASCII pre-export steps |
| **EasyEDA / JLCEDA** | `.epro`, `.epro2` | Re-imported or patched directly into CBB (`--cbb-only`) |

---

## Why This Skill Exists

Driving raw EDA CLI commands from scratch with an LLM on a batch of 20+ boards wastes tokens and repeatedly hits subtle pitfalls. This skill follows **Deterministic Spine + AI at the Edges**:

- **Zero-token deterministic scripts** handle recursive extraction, format/magic-byte detection, fail-fast client bridge check, client read-whitelist staging, Windows 260-char `MAX_PATH` protection, multi-sheet SCH + PCB import & Board binding repair, automatic **SCH↔PCB footprint linking** (eliminating `MISSFOOTPRINT` errors after sequential import, with deterministic cloning for shared symbols), surgical **Altium factory-default `RoutingVias` (`50/28 mil`) rule sync** (eliminating false via DRC floods without touching physical vias or relaxing safety clearances), `project2.json` CBB patching (`cbb_project: true`), client-side re-import verification, optional SCH/PCB DRC audits with per-rule violation breakdowns, HTML dashboard generation, and one-flag `deliverable.zip` packaging (`--pack`).
- **Your AI Agent** handles intent confirmation, exception diagnosis (missing PCBs, Cadence binaries, DRC findings), and optional hardware follow-up tasks.

---

## Requirements

| Item | Requirement |
| :--- | :--- |
| **EasyEDA Pro / JLCEDA Pro desktop client** | **v4.1.70+** (v4.1.118+ recommended), running in Half-Offline or Offline mode. Auto-detects both `easyeda-pro` ([easyeda.com](https://easyeda.com/page/download)) and `lceda-pro` ([lceda.cn](https://lceda.cn/page/download)). |
| **Shell runtime** | **Windows**: built-in PowerShell 5.1 or PowerShell 7+ (no Python/Node needed). **macOS / Linux**: Bash + `zip` / `unzip` + `python3` / `node` / `jq`. |
| **Optional** | `7z` (only when passing `.7z` archives directly); local [easyeda-viewer](https://github.com/easyeda/easyeda-viewer) + Node.js (only for headless PNG preview rendering via `-ViewerDir` / `--viewer-dir`). |

---

## Output Structure

```text
<output_dir>/
├── REPORT.md                 # Markdown conversion, CBB, and DRC breakdown report
├── dashboard.html            # Self-contained offline visual review dashboard (with expandable DRC details)
├── conversion_report.json    # Machine-readable audit log (also powers --resume)
├── deliverable.zip           # Optional shareable bundle (when -Pack / --pack is set)
├── sources/                  # Normalized extracted source tree
└── output/
    ├── eprj3/<group>/<id>/   # EasyEDA Pro folder projects (PCB bound to Board)
    ├── epro2/<group>/<id>.epro2
    ├── cbb/<group>/<id>_CBB.epro2   # CBB reuse modules (cbb_project: true)
    └── preview/<group>/      # Optional PNG previews (when --viewer-dir is set)
```

Preview any `.epro2` or `_CBB.epro2` locally in your browser (zero uploads) with [easyeda.github.io/easyeda-viewer](https://easyeda.github.io/easyeda-viewer/).

## Related Official Projects

- [easyeda/easyeda-cli-skill](https://github.com/easyeda/easyeda-cli-skill) — Official EasyEDA Pro CLI agent skill
- [easyeda/easyeda-viewer](https://github.com/easyeda/easyeda-viewer) — Official offline single-file EasyEDA Pro viewer

## License

[Apache License 2.0](LICENSE)
