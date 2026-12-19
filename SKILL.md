---
name: eda-to-easyeda
description: >-
  Batch convert external EDA schematics and PCBs (Altium Designer, Protel,
  KiCad, EAGLE, PADS, LTspice, OrCAD/Allegro ASCII) into EasyEDA Pro /
  JLCEDA Pro (嘉立创EDA专业版) formats (.eprj3 folder projects, .epro2 archives,
  and optional CBB reuse-module .epro2 with cbb_project: true and paired
  Schematic+PCB Board binding). Zero Python/Node required: uses native Windows
  PowerShell (5.1 & 7 compatible) or macOS/Linux Bash to drive the desktop
  client CLI, verify outputs via JLCEDA/EasyEDA APIs, and generate REPORT.md
  plus an offline dashboard.html. Trigger on: "convert to EasyEDA", "convert
  Altium/KiCad/EAGLE/OrCAD to JLCEDA", "batch convert EVB", "转成嘉立创格式",
  "EDA工程转化", "转成CBB复用模块", "epro2 cbb_project", "Altium转立创EDA".
---

# EDA to EasyEDA Pro / CBB Converter (`eda-to-easyeda`)

Convert single or batched external EDA projects into **EasyEDA Pro / JLCEDA Pro (嘉立创EDA专业版)** `.eprj3`, `.epro2`, and **CBB (Common Building Block / 复用模块)** `.epro2` archives — automatically verified against the installed desktop client.

> **Design philosophy:** Deterministic steps (recursive extraction, format detection, safe short-path staging, CLI import/export, Board binding, SCH↔PCB footprint linking, untouched AD default via-rule sync, CBB patching, verification, reporting) run inside zero-dependency scripts (**0 tokens, repeatable, fast**). The AI agent handles user intent, pre-flight checks, exception guidance, and optional post-processing (visual inspection, LCSC part matching, CBB ports, DRC).

## Resuming a local import

If a conversion reports `NEEDS_OFFLINE_MODE`, pause and ask the user to save their work and switch the desktop client to Offline mode. Preserve their sessions and never change the mode on their behalf. After confirmation, run the platform's doctor command, then retry the original command with the same input and options once the client is connected. If still blocked, report the new error. Half-Offline mode and file-only CBB processing remain supported.

Treat a failed DRC call (`ok: false`) as an unavailable check. Report the error instead of counting it as zero violations. For detailed PCB results, use `violationTypes` for counts by type and `topGroups` for the editor's group hierarchy.

## Prerequisites

- **EasyEDA Pro** (international: `easyeda-pro`) or **JLCEDA Pro** (mainland China: `lceda-pro`) **desktop client v4.1.70+** (v4.1.118+ recommended), running in **Half-Offline** or **Offline** mode.
- **No Python or Node.js required.**
  - Windows: built-in Windows PowerShell 5.1 (`powershell.exe`) or PowerShell 7 (`pwsh.exe`).
  - macOS / Linux: Bash + standard utilities (`zip`, `unzip`, `awk`, `sed`, `perl`/`python3` for JSON).
- **Optional:**
  - `7z` / `7za` only when directly feeding `.7z` archives (otherwise pass `.zip` or an extracted directory).
  - Local [easyeda-viewer](https://github.com/easyeda/easyeda-viewer) checkout + Node.js only when rendering headless PNG previews; otherwise open any `.epro2` directly in [easyeda.github.io/easyeda-viewer](https://easyeda.github.io/easyeda-viewer/) (100% local in-browser, zero uploads).

## Supported Input Formats

| Source EDA | Detected Extensions | Mode | Notes |
| :--- | :--- | :--- | :--- |
| **Altium Designer** | `.SchDoc`, `.PcbDoc`, legacy OLE2 `.Sch` | Auto (paired multi-sheet SCH → PCB) | Imports all `.SchDoc` sheets into one project; legacy `.Sch` with OLE2 header is auto-staged as `.SchDoc`; uppercase `.PCBDOC` normalized |
| **Protel** | ASCII `.Sch` / `.Pcb` | Auto (`Protel`) | Non-OLE2 legacy Protel files |
| **KiCad** | `.kicad_pro`, `.kicad_sch`, `.kicad_pcb` | Auto (`KiCad`) | Bundled cleanly into a single import zip |
| **EAGLE** | XML/binary EAGLE `.sch` + `.brd` | Auto (`EAGLE`) | Magic-byte check disambiguates EAGLE `.brd` vs Cadence Allegro `.brd` |
| **PADS** | `.asc`, `.pcb` | Auto (`PADS`) | ASCII PADS Logic / Layout |
| **LTspice** | `.asc` (Version 4 header) | Auto (`LTspice`) | Auto-distinguished from PADS `.asc` by file header |
| **OrCAD / Allegro (ASCII)** | `.edf`, `.edif`, `.xml`, `.ebrd`, `.edra`, `.alg` | Auto (`OrCAD` / `Allegro`) | Packaged as `.zip` for combined import |
| **OrCAD / Allegro (Binary)** | Raw binary `.DSN` + `.brd` | Flagged `BLOCKED_CADENCE_BINARY` | EasyEDA Pro cannot parse proprietary binary `.dsn`/`.brd`; script reports exact official pre-export steps |
| **EasyEDA / JLCEDA** | `.epro`, `.epro2` | Auto (`EasyEDA Pro` / `JLCEDA Pro`) | Useful for batch re-export or CBB conversion |

## Workflow (Always Follow This Order)

### Step 1: Pre-Flight Environment Check (1-Second Doctor)

Run `--doctor` / `-Doctor` first when starting a new session to verify client edition, version, bridge connection, and run mode:

```powershell
# Windows (PowerShell 5.1 & 7)
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\convert.ps1" -Doctor
```

```bash
# macOS / Linux
bash "<skill-dir>/scripts/convert.sh" --doctor
```

Confirm with the user (only ask what is not already clear from their prompt):
1. **Input path**: a single project folder, a batch parent folder, a `.zip`, `.7z`, or existing `.epro2` file(s) (for `-CbbOnly` / `--cbb-only`).
2. **Output directory**: a short ASCII path (avoid long paths on Windows).
3. **Options**: `-Cbb` / `--cbb` (default on), `-RunDrc` / `--drc` (optional SCH+PCB DRC audit), `-Resume` / `--resume` (skip already-`SUCCESS` items from previous runs).
4. **Client edition** (only if both `lceda-pro` and `easyeda-pro` are installed): ask which edition to drive.

### Step 2: Run the Single-Command Conversion Pipeline

Let `<skill-dir>` be the directory containing this `SKILL.md`.

**Windows (works identically on PowerShell 5.1 and PowerShell 7):**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\convert.ps1" `
  -InputPath "<input_file_or_dir>" `
  -OutputDir "<output_dir>" `
  -Cbb
```

Optional Windows flags:
- `-Doctor` — 1-second read-only environment diagnostics (JSON output)
- `-CbbOnly` — directly patch existing `.epro2` file(s) into CBB `.epro2` (`cbb_project: true`, Board binding, untouched AD default via-rule sync, and SCH↔PCB footprint linking — zero client launch)
- `-Resume` — skip already-`SUCCESS` projects recorded in `<output_dir>\conversion_report.json`
- `-RunDrc` — run Schematic & PCB DRC audit and include error/warning counts plus violation breakdowns in reports & dashboard
- `-Pack` — bundle a shareable `deliverable.zip` (dashboard, reports, CBB/epro2, and previews)
- `-NoSyncViaRules` — disable automatic sync of untouched Altium factory-default `RoutingVias` rule (`50/28 mil` locked)
- `-NoLinkFootprints` — disable automatic SCH↔PCB footprint linking for empty SCH `DEVICE` records
- `-Edition lceda-pro|easyeda-pro` — select edition when both are installed
- `-Executable "<path>"` — override auto-detected client binary
- `-ViewerDir "<path-to-easyeda-viewer>"` — enable headless PNG preview rendering (requires built `easyeda-viewer` + Node.js)
- `-SkipReimportVerify` — skip temp re-import Board check (ignored when `-RunDrc` is set)
- `-Only "<project_id>"` — convert only one matching project

**macOS / Linux:**

```bash
bash "<skill-dir>/scripts/convert.sh" \
  --input "<input_file_or_dir>" \
  --output "<output_dir>" \
  --cbb
```

Optional macOS / Linux flags:
- `--doctor`
- `--cbb-only`
- `--resume`
- `--drc`
- `--pack`
- `--no-sync-via-rules`
- `--no-link-footprints`
- `--edition lceda-pro|easyeda-pro`
- `--executable "<path>"`
- `--viewer-dir "<path-to-easyeda-viewer>"`
- `--skip-reimport-verify`
- `--only "<project_id>"`

> **Announce long runs** when converting a batch of multiple projects (roughly 10–20 seconds per project including verification).

### Step 3: Inspect Output & Report Concisely

Read `<output_dir>/REPORT.md` and `<output_dir>/conversion_report.json`, then report to the user:
1. Client edition and version used.
2. Totals: full `SUCCESS` (SCH+PCB), `PARTIAL_SCH_ONLY` / `PARTIAL_PCB_ONLY`, `BLOCKED_CADENCE_BINARY`, and `FAILED`.
3. Clickable paths to:
   - `<output_dir>/REPORT.md`
   - `<output_dir>/dashboard.html` (offline visual review page)
   - `<output_dir>/output/cbb/` (CBB `.epro2` files, if `-Cbb` / `--cbb` enabled)
   - `<output_dir>/output/epro2/` and `<output_dir>/output/eprj3/`
4. Actionable explanation for any `PARTIAL_*`, `BLOCKED_*`, or `FAILED` project.

### Step 4: Optional AI-Driven Post-Processing (Only When Requested)

Once the deterministic baseline conversion succeeds, the agent can optionally assist with higher-level hardware tasks (using `lceda-pro` / `easyeda-pro` CLI or `easyeda-cli` skill):
- **Visual QA:** inspect rendered previews in `<output_dir>/output/preview/` against source PDFs to flag rotated/overlapping text or missing board outlines.
- **LCSC Part Matching:** read project BOM spreadsheets and suggest/bind LCSC part numbers (`Supplier Part`).
- **CBB Standardization:** add explicit schematic Ports (`VIN`, `VOUT`, `GND`, control signals) and run schematic/PCB DRC checks.

## Key Engineering Pitfalls Already Handled by the Scripts

1. **Client file-read whitelist & fail-fast bridge check:** `SYS_FileSystem.readFileFromFileSystem` only reads inside the client's `projects/` root, and `importProjectByProjectFile` requires a clean basename (no slashes) in `File.name`. The script verifies desktop bridge connectivity up front (exiting cleanly with code `3` if the client is closed), stages files cleanly into a temporary subfolder under the client's `projects/` directory, and always removes it in `finally`.
2. **Paired multi-sheet SCH + PCB Board binding:** Imports all schematic sheets sequentially into one project, then imports the PCB and automatically binds it to the project's primary `Board` UUID across `.eprj3`, `.epcb2`, and `.epro2` (`.epru`), verified via re-import.
3. **Automatic SCH ↔ PCB footprint linking (eliminates `MISSFOOTPRINT`):** Sequential import leaves schematic `DEVICE` records with empty `Footprint: ""` while PCB components already carry the real footprint UUIDs. The script matches SCH and PCB components unambiguously (`Unique ID` + `Designator`), links empty SCH `DEVICE` footprints (cloning shared `DEVICE` definitions cleanly when one schematic symbol maps to multiple distinct PCB footprints), and syncs the repaired `.eprj3` from verified re-import. Never overwrites existing footprints (opt-out: `-NoLinkFootprints` / `--no-link-footprints`).
4. **Surgical sync of untouched Altium default `RoutingVias` rule:** Many vendor Altium PCBs leave Altium's factory-default `RoutingVias` rule locked at `50/28 mil` (`min=pref=max`) while placing smaller vias (`14–30 mil`), triggering hundreds or thousands of false via DRC violations. **Strictly and only** when the default `RADIUS` rule is untouched factory `50/28 mil` (`minRadius=defRadius=maxRadius=25`, `minInner=defInner=maxInner=14`), the script expands the rule bounds to cover the board's actual vias and sets the preferred size to the board's most common via size. It **never** modifies physical vias or relaxes `Clearance`, `Netlist`, or other electrical safety rules (opt-out: `-NoSyncViaRules` / `--no-sync-via-rules`).
5. **Windows `MAX_PATH` (260-char) guard:** Long project names repeated across `.eprj3` nested directories break copy/import on Windows. The script uses ultra-short staging paths and trims overly long identifiers cleanly.
6. **Session hygiene:** Opens one headless CLI session per run and always closes it with `session close --session <id> --destroy`; never touches user-opened GUI windows (`origin: user`).
7. **EAGLE vs. Allegro `.brd` disambiguation:** Inspects file magic bytes (`<?xml` / `<eagle` / EAGLE binary signature vs. Cadence Allegro binary) before choosing the import route.
