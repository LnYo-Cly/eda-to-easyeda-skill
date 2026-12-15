#!/usr/bin/env bash
# Zero-dependency macOS & Linux batch converter:
# External EDA projects (Altium, Protel, KiCad, EAGLE, PADS, LTspice, OrCAD/Allegro ASCII)
# -> EasyEDA Pro / JLCEDA Pro (.eprj3, .epro2, optional CBB .epro2) + REPORT.md +
# conversion_report.json + offline dashboard.html.
#
# Compatible with macOS default Bash 3.2+ and Linux Bash.
# Requires EasyEDA Pro / JLCEDA Pro desktop client v4.1.70+ and standard OS tools (zip, unzip).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONVERT_JS="${SCRIPT_DIR}/convert_one.js"

if [ ! -f "$CONVERT_JS" ]; then
  echo "[ERROR] Missing companion script: $CONVERT_JS" >&2
  exit 1
fi

INPUT_PATH=""
OUTPUT_DIR=""
CBB_MODE="false"
DOCTOR_MODE="false"
CBB_ONLY="false"
RESUME_MODE="false"
RUN_DRC="false"
EDITION="auto"
OVERRIDE_EXE=""
VIEWER_DIR=""
ONLY_ID=""
SKIP_REIMPORT="false"
TIMEOUT_MS="180000"

usage() {
  cat <<'EOF'
Usage:
  bash scripts/convert.sh --doctor [--edition auto|lceda-pro|easyeda-pro]
  bash scripts/convert.sh --cbb-only --input <epro2_or_dir> --output <out_dir>
  bash scripts/convert.sh --input <file_or_dir> --output <out_dir> [options]

Options:
  --input <path>            Source project folder, batch folder, .zip, .7z (or .epro2 with --cbb-only)
  --output <dir>            Output directory
  --cbb                     Also produce CBB .epro2 modules (cbb_project: true + Board binding)
  --doctor                  Run read-only environment diagnostics (JSON output) and exit
  --cbb-only                Directly patch existing .epro2 file(s) into CBB .epro2 (no client launch)
  --resume                  Skip already-SUCCESS projects in existing conversion_report.json
  --drc                     Run Schematic & PCB DRC audit on verified projects
  --edition <name>          auto | lceda-pro | easyeda-pro (default: auto)
  --executable <path>       Override auto-detected EasyEDA Pro / JLCEDA Pro binary
  --viewer-dir <dir>        Optional local easyeda-viewer directory for headless PNG previews
  --only <project_id>       Convert only one matching project ID
  --skip-reimport-verify    Skip temporary re-import Board check (ignored when --drc is set)
  --timeout <ms>            Per-project invoke timeout in ms (default: 180000)
  -h, --help                Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --input) INPUT_PATH="${2:-}"; shift 2 ;;
    --output) OUTPUT_DIR="${2:-}"; shift 2 ;;
    --cbb) CBB_MODE="true"; shift ;;
    --doctor) DOCTOR_MODE="true"; shift ;;
    --cbb-only) CBB_ONLY="true"; shift ;;
    --resume) RESUME_MODE="true"; shift ;;
    --drc) RUN_DRC="true"; shift ;;
    --edition) EDITION="${2:-auto}"; shift 2 ;;
    --executable) OVERRIDE_EXE="${2:-}"; shift 2 ;;
    --viewer-dir) VIEWER_DIR="${2:-}"; shift 2 ;;
    --only) ONLY_ID="${2:-}"; shift 2 ;;
    --skip-reimport-verify) SKIP_REIMPORT="true"; shift ;;
    --timeout) TIMEOUT_MS="${2:-180000}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ERROR] Unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

# Detect JSON helper (prefer python3 -> node -> jq)
JSON_TOOL=""
if command -v python3 >/dev/null 2>&1; then
  JSON_TOOL="python3"
elif command -v node >/dev/null 2>&1; then
  JSON_TOOL="node"
elif command -v jq >/dev/null 2>&1; then
  JSON_TOOL="jq"
else
  echo "[ERROR] Requires python3, node, or jq (standard on macOS/Linux) for JSON parsing." >&2
  exit 1
fi

# Detect optional 7z
SEVEN_Z=""
for zc in 7z 7za 7zr; do
  if command -v "$zc" >/dev/null 2>&1; then
    SEVEN_Z="$(command -v "$zc")"
    break
  fi
done

to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

json_get() {
  local json_str="$1"
  local expr="$2"
  case "$JSON_TOOL" in
    python3)
      python3 -c '
import sys, json
d = json.loads(sys.argv[1])
for k in sys.argv[2].split("."):
    if isinstance(d, dict):
        d = d.get(k)
    elif isinstance(d, list) and k.isdigit():
        idx = int(k)
        d = d[idx] if idx < len(d) else None
    else:
        d = None
        break
if isinstance(d, bool):
    print("true" if d else "false")
elif d is None:
    print("")
elif isinstance(d, (dict, list)):
    print(json.dumps(d, ensure_ascii=False))
else:
    print(str(d))
' "$json_str" "$expr"
      ;;
    node)
      node -e '
let d = JSON.parse(process.argv[1]);
for (const k of process.argv[2].split(".")) {
  d = (d && typeof d === "object") ? d[k] : undefined;
}
if (d === undefined || d === null) console.log("");
else if (typeof d === "object") console.log(JSON.stringify(d));
else console.log(String(d));
' "$json_str" "$expr"
      ;;
    jq)
      printf '%s' "$json_str" | jq -r ".${expr} // empty"
      ;;
  esac
}

detect_cli() {
  local cand_exe=""
  local cand_dist=""

  try_candidate() {
    local p="$1"
    local dist="$2"
    if [ -n "$cand_exe" ] || [ ! -x "$p" ]; then return; fi
    if [ "$EDITION" != "auto" ] && [ "$EDITION" != "$dist" ]; then return; fi
    local help_out
    help_out="$("$p" --help 2>/dev/null || true)"
    if printf '%s' "$help_out" | grep -q "doctor"; then
      cand_exe="$p"
      cand_dist="$dist"
      CLIENT_VERSION="$(printf '%s\n' "$help_out" | head -n 1 | sed -E 's/.* ([0-9]+\.[0-9]+\.[0-9]+(\.[0-9a-fA-F]+)?).*/\1/')"
    fi
  }

  if [ -n "$OVERRIDE_EXE" ]; then
    local g="lceda-pro"
    case "$(basename "$OVERRIDE_EXE")" in *easyeda*) g="easyeda-pro" ;; esac
    try_candidate "$OVERRIDE_EXE" "$g"
  else
    for dist in lceda-pro easyeda-pro; do
      if command -v "$dist" >/dev/null 2>&1; then
        try_candidate "$(command -v "$dist")" "$dist"
      fi
    done
    for p in \
      "/Applications/JLCEDA Pro.app/Contents/MacOS/lceda-pro" \
      "/Applications/lceda-pro.app/Contents/MacOS/lceda-pro" \
      "$HOME/Applications/JLCEDA Pro.app/Contents/MacOS/lceda-pro"; do
      try_candidate "$p" "lceda-pro"
    done
    for p in \
      "/Applications/EasyEDA Pro.app/Contents/MacOS/easyeda-pro" \
      "/Applications/easyeda-pro.app/Contents/MacOS/easyeda-pro" \
      "$HOME/Applications/EasyEDA Pro.app/Contents/MacOS/easyeda-pro"; do
      try_candidate "$p" "easyeda-pro"
    done
    for p in "/opt/lceda-pro/lceda-pro" "/usr/local/bin/lceda-pro" "/usr/bin/lceda-pro"; do
      try_candidate "$p" "lceda-pro"
    done
    for p in "/opt/easyeda-pro/easyeda-pro" "/usr/local/bin/easyeda-pro" "/usr/bin/easyeda-pro"; do
      try_candidate "$p" "easyeda-pro"
    done
  fi

  CLIENT_EXE="$cand_exe"
  CLIENT_DIST="$cand_dist"
}

safe_slug() {
  local raw="$1"
  raw="$(printf '%s' "$raw" | sed -E 's/\.(zip|7z)$//I')"
  raw="$(printf '%s' "$raw" | sed -E 's/[^A-Za-z0-9._-]+/_/g; s/^_+//; s/_+$//')"
  [ -z "$raw" ] && raw="project"
  printf '%s' "$raw"
}

short_id() {
  local s="$1"
  s="$(printf '%s' "$s" | sed -E 's/_IEEE802\.3[a-z]+_/_/I; s/_PoE-PD_Reference_Design$/_PoE/I; s/_Reference_Design$/_Ref/I')"
  if [ "${#s}" -gt 28 ]; then
    local h
    if command -v shasum >/dev/null 2>&1; then
      h="$(printf '%s' "$1" | shasum -a 256 | cut -c1-4)"
    elif command -v sha256sum >/dev/null 2>&1; then
      h="$(printf '%s' "$1" | sha256sum | cut -c1-4)"
    else
      h="$(printf '%s' "$1" | cksum | awk '{print substr($1,1,4)}')"
    fi
    s="$(printf '%s' "$s" | cut -c1-23 | sed -E 's/[_-]+$//')_${h}"
  fi
  printf '%s' "$s"
}

extract_archive() {
  local src="$1"
  local dst="$2"
  mkdir -p "$dst"
  local low
  low="$(to_lower "$src")"
  case "$low" in
    *.zip) unzip -qo "$src" -d "$dst" ;;
    *.7z)
      if [ -z "$SEVEN_Z" ]; then
        echo "[ERROR] Found .7z archive ($src) but 7z/7za is not installed. Install p7zip or extract first." >&2
        exit 1
      fi
      "$SEVEN_Z" x -y "-o${dst}" "$src" >/dev/null
      ;;
    *) echo "[ERROR] Unsupported archive: $src" >&2; exit 1 ;;
  esac
}

expand_nested_archives() {
  local root="$1"
  local pass=0
  while [ "$pass" -lt 6 ]; do
    pass=$((pass + 1))
    local found_any="false"
    while IFS= read -r -d '' f; do
      case "$f" in */History/*|*/history/*) continue ;; esac
      local low
      low="$(to_lower "$(basename "$f")")"
      case "$low" in *.pcbdoc.zip|*.schdoc.zip) continue ;; esac
      local sub_dir
      sub_dir="$(dirname "$f")/_n_$(short_id "$(safe_slug "$(basename "$f")")")"
      extract_archive "$f" "$sub_dir"
      rm -f "$f"
      found_any="true"
    done < <(find "$root" -type f \( -iname '*.zip' -o -iname '*.7z' \) -print0 2>/dev/null)
    [ "$found_any" = "false" ] && break
  done
}

is_ole2_file() {
  local hex
  hex="$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n' | tr '[:upper:]' '[:lower:]')"
  [ "$hex" = "d0cf11e0" ]
}

is_eagle_brd() {
  if head -c 128 "$1" 2>/dev/null | LC_ALL=C grep -qE '<\?xml|<eagle'; then
    return 0
  fi
  local hex2
  hex2="$(od -An -tx1 -N2 "$1" 2>/dev/null | tr -d ' \n' | tr '[:upper:]' '[:lower:]')"
  [ "$hex2" = "1000" ]
}

is_ltspice_asc() {
  head -c 32 "$1" 2>/dev/null | LC_ALL=C grep -qE '^Version[[:space:]]+4'
}

has_eda_files_directly() {
  local dir="$1"
  if find "$dir" -maxdepth 1 -type f \( \
    -iname '*.schdoc' -o -iname '*.pcbdoc' -o -iname '*.sch' -o -iname '*.pcb' \
    -o -iname '*.dsn' -o -iname '*.brd' -o -iname '*.kicad_pro' -o -iname '*.kicad_sch' \
    -o -iname '*.kicad_pcb' -o -iname '*.asc' -o -iname '*.edf' -o -iname '*.edif' \
    -o -iname '*.ebrd' -o -iname '*.alg' -o -iname '*.epro' -o -iname '*.epro2' \
  \) | grep -q .; then
    return 0
  fi
  if find "$dir" -maxdepth 1 -mindepth 1 -type d | while IFS= read -r sd; do
    local bn
    bn="$(basename "$sd")"
    if printf '%s' "$bn" | grep -qiE '^([0-9]+\.[[:space:]]*)?(sch|pcb|bom|schematic|layout|_nested_|_n_)'; then
      echo "YES"
      break
    fi
  done | grep -q "YES"; then
    return 0
  fi
  local sub_cnt
  sub_cnt="$(find "$dir" -maxdepth 1 -mindepth 1 -type d | wc -l | tr -d ' ')"
  if [ "$sub_cnt" = "1" ]; then
    local only_sub
    only_sub="$(find "$dir" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
    if find "$only_sub" -maxdepth 1 -type f \( \
      -iname '*.schdoc' -o -iname '*.pcbdoc' -o -iname '*.sch' -o -iname '*.pcb' \
      -o -iname '*.dsn' -o -iname '*.brd' -o -iname '*.kicad_pro' -o -iname '*.kicad_sch' \
      -o -iname '*.kicad_pcb' -o -iname '*.asc' -o -iname '*.edf' -o -iname '*.edif' \
      -o -iname '*.ebrd' -o -iname '*.alg' -o -iname '*.epro' -o -iname '*.epro2' \
    \) | grep -q .; then
      return 0
    fi
  fi
  return 1
}

patch_eprj3_board() {
  local eprj3_dir="$1"
  local eprj3_file
  eprj3_file="$(find "$eprj3_dir" -maxdepth 1 -type f -iname '*.eprj3' | head -n 1)"
  [ -z "$eprj3_file" ] && return 0

  if [ "$JSON_TOOL" = "python3" ]; then
    python3 -c '
import json, os, sys
eprj3_dir, eprj3_file = sys.argv[1], sys.argv[2]
d = json.load(open(eprj3_file, encoding="utf-8"))
boards = d.get("profile", {}).get("boards", {})
pcbs = d.get("profile", {}).get("pcbs", {})
if not boards or not pcbs:
    sys.exit(0)
bu = next(iter(boards.keys()))
changed = False
for p in pcbs.values():
    if not p.get("board"):
        p["board"] = bu
        changed = True
if changed:
    json.dump(d, open(eprj3_file, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
pcb_dir = os.path.join(eprj3_dir, "pcb")
if os.path.isdir(pcb_dir):
    for fn in os.listdir(pcb_dir):
        if fn.lower().endswith(".epcb2"):
            fp = os.path.join(pcb_dir, fn)
            lines = open(fp, encoding="utf-8", errors="replace").read().splitlines()
            c2 = False
            for i, l in enumerate(lines):
                if "\"type\":\"META\"" in l[:60] and "\"board\":\"\"" in l:
                    lines[i] = l.replace("\"board\":\"\"", f"\"board\":\"{bu}\"")
                    c2 = True
            if c2:
                open(fp, "w", encoding="utf-8").write("\n".join(lines))
' "$eprj3_dir" "$eprj3_file"
  fi
}

patch_epro2_and_cbb() {
  # Usage: patch_epro2_and_cbb <src_epro2> <norm_out_or_empty> <cbb_out_or_empty>
  local src_epro2="$1"
  local norm_out="$2"
  local cbb_out="$3"
  local tmp_work
  tmp_work="$(mktemp -d)"
  unzip -qo "$src_epro2" -d "$tmp_work"

  local epru_file
  epru_file="$(find "$tmp_work" -maxdepth 2 -type f -iname '*.epru' | head -n 1)"
  if [ -n "$epru_file" ]; then
    local board_uuid=""
    board_uuid="$(grep -m1 '"docType":"BOARD"' "$epru_file" | sed -E 's/.*"uuid":"([^"]+)".*/\1/' || true)"
    if [ -n "$board_uuid" ]; then
      awk -v bu="$board_uuid" '
        BEGIN { in_pcb = 0 }
        /"docType":"PCB"/ { in_pcb = 1 }
        /"docType":/ && !/"docType":"PCB"/ { in_pcb = 0 }
        in_pcb && substr($0, 1, 60) ~ /"type":"META"/ {
          sub(/"board":""/, "\"board\":\"" bu "\"")
        }
        { print }
      ' "$epru_file" > "${epru_file}.new"
      mv "${epru_file}.new" "$epru_file"
    fi
  fi

  if [ -n "$norm_out" ]; then
    mkdir -p "$(dirname "$norm_out")"
    local norm_tmp="${norm_out}.tmp.zip"
    rm -f "$norm_tmp"
    (cd "$tmp_work" && zip -qr "$norm_tmp" .)
    mv "$norm_tmp" "$norm_out"
  fi

  if [ -n "$cbb_out" ]; then
    local pjson
    pjson="$(find "$tmp_work" -maxdepth 2 -type f -iname '*.json' | head -n 1)"
    if [ -z "$pjson" ] || ! grep -q '"cbb_project"' "$pjson"; then
      rm -rf "$tmp_work"
      echo "[ERROR] cbb_project key not found in $src_epro2" >&2
      return 1
    fi
    sed -E 's/"cbb_project"[[:space:]]*:[[:space:]]*false/"cbb_project": true/g' "$pjson" > "${pjson}.new"
    mv "${pjson}.new" "$pjson"
    mkdir -p "$(dirname "$cbb_out")"
    local cbb_tmp="${cbb_out}.tmp.zip"
    rm -f "$cbb_tmp"
    (cd "$tmp_work" && zip -qr "$cbb_tmp" .)
    mv "$cbb_tmp" "$cbb_out"
  fi

  rm -rf "$tmp_work"
}

write_all_reports() {
  # Generates conversion_report.json, REPORT.md, and offline dashboard.html from JSONL records
  local jsonl_file="$1"
  local out_dir="$2"
  local dist="$3"
  local ver="$4"
  local exe="$5"
  local elapsed="$6"

  if [ "$JSON_TOOL" = "python3" ]; then
    python3 - "$jsonl_file" "$out_dir" "$dist" "$ver" "$exe" "$elapsed" "$BASH_VERSION" <<'PYEOF'
import sys, os, json, html
from datetime import datetime

jsonl_path, out_dir, dist, ver, exe, elapsed, bash_ver = sys.argv[1:8]
results = []
with open(jsonl_path, encoding='utf-8') as f:
    for line in f:
        line = line.strip()
        if line:
            results.append(json.loads(line))

summary = {
    'total': len(results),
    'success_full': sum(1 for r in results if r.get('status') == 'SUCCESS'),
    'partial': sum(1 for r in results if str(r.get('status', '')).startswith('PARTIAL')),
    'blocked_cadence': sum(1 for r in results if r.get('status') == 'BLOCKED_CADENCE_BINARY'),
    'failed': sum(1 for r in results if r.get('status') == 'FAILED'),
    'cbb_verified': sum(1 for r in results if r.get('cbb_verified') is True),
}

report = {
    'generated_at': datetime.now().strftime('%Y-%m-%d %H:%M:%S'),
    'client_distribution': dist,
    'client_version': ver,
    'client_executable': exe,
    'shell_version': f'Bash {bash_ver}',
    'elapsed_sec': float(elapsed),
    'summary': summary,
    'results': results,
}

with open(os.path.join(out_dir, 'conversion_report.json'), 'w', encoding='utf-8') as f:
    json.dump(report, f, ensure_ascii=False, indent=2)

# REPORT.md
md = [
    '# EDA to EasyEDA Pro Conversion & Verification Report',
    '',
    f"- **Generated at**: `{report['generated_at']}`",
    f"- **Client**: `{dist} {ver}` (`{exe}`)",
    f"- **Runtime**: `Bash {bash_ver}`",
    f"- **Summary**: Total **{summary['total']}** | Full Success **{summary['success_full']}** | Partial **{summary['partial']}** | Cadence Binary Blocked **{summary['blocked_cadence']}** | Failed **{summary['failed']}** | CBB Verified **{summary['cbb_verified']}**",
    f"- **Elapsed**: {elapsed} s",
    '',
    '| # | Group | Project ID | Format | Status | Board (SCH/PCB) | CBB | DRC (SCH/PCB) | Note |',
    '| :---: | :---: | :--- | :---: | :---: | :---: | :---: | :---: | :--- |',
]
for idx, r in enumerate(results, 1):
    rb = r.get('reimport_board')
    if rb:
        btxt = f"SCH:{'Y' if rb.get('hasSchematic') else 'N'} / PCB:{'Y' if rb.get('hasPcb') else 'N'}"
    elif r.get('status') == 'SUCCESS':
        btxt = 'Bound'
    else:
        btxt = '-'
    cbb_txt = 'true' if r.get('cbb_verified') else '-'
    drc = r.get('drc') or {}
    dparts = []
    if (drc.get('sch') or {}).get('ok'):
        sv = drc['sch']['value']
        dparts.append(f"S:{sv.get('fatal',0)+sv.get('errors',0)}E/{sv.get('warnings',0)}W")
    if (drc.get('pcb') or {}).get('ok'):
        pv = drc['pcb']['value']
        dparts.append(f"P:{pv.get('totalCount',0)}")
    drc_txt = ' '.join(dparts) if dparts else '-'
    md.append(f"| {idx} | `{r.get('category','')}` | `{r.get('short_id','')}` | {r.get('eda_format','')} | {r.get('status','')} | {btxt} | {cbb_txt} | {drc_txt} | {r.get('note','')} |")

with open(os.path.join(out_dir, 'REPORT.md'), 'w', encoding='utf-8') as f:
    f.write('\n'.join(md) + '\n')

# dashboard.html
cards = []
for r in results:
    st = r.get('status', 'FAILED')
    bcls = 'st-ok' if st == 'SUCCESS' else ('st-warn' if st.startswith('PARTIAL') else ('st-block' if st.startswith('BLOCKED') else 'st-fail'))
    pills = [f'<span class="pill">{html.escape(str(r.get("eda_format","")))}</span>']
    rb = r.get('reimport_board')
    if rb:
        pills.append(f'<span class="pill">SCH{"&#10003;" if rb.get("hasSchematic") else "&#10007;"} PCB{"&#10003;" if rb.get("hasPcb") else "&#10007;"}</span>')
    if r.get('cbb_verified'):
        pills.append('<span class="pill pill-cbb">CBB verified</span>')
    drc = r.get('drc') or {}
    if (drc.get('sch') or {}).get('ok'):
        sv = drc['sch']['value']
        se = sv.get('fatal', 0) + sv.get('errors', 0)
        pcls = 'pill pill-cbb' if se == 0 else 'pill pill-warn'
        pills.append(f'<span class="{pcls}">SCH DRC: {se}E/{sv.get("warnings",0)}W</span>')
    if (drc.get('pcb') or {}).get('ok'):
        pv = drc['pcb']['value']
        pc = pv.get('totalCount', 0)
        pcls = 'pill pill-cbb' if pc == 0 else 'pill pill-warn'
        pills.append(f'<span class="{pcls}">PCB DRC: {pc}</span>')
    thumbs = ''
    if r.get('previews'):
        thumbs = '<div class="thumbs">' + ''.join(
            f'<img src="{html.escape(p)}" loading="lazy" onclick="openModal(this.src)" alt="{html.escape(r.get("short_id",""))}" />'
            for p in r['previews']
        ) + '</div>'
    note = r.get('note', '')
    q = f"{r.get('short_id','')} {r.get('category','')} {r.get('eda_format','')}".lower()
    cards.append(
        f'<div class="card" data-status="{html.escape(st)}" data-q="{html.escape(q)}">'
        f'<div class="card-head"><div><span class="cat">{html.escape(r.get("category",""))}</span><h3>{html.escape(r.get("short_id",""))}</h3></div>'
        f'<span class="badge {bcls}">{html.escape(st)}</span></div>'
        f'<div class="meta">{"".join(pills)}</div>'
        + (f'<p class="note">{html.escape(note)}</p>' if note else '')
        + thumbs
        + '</div>'
    )

dash_html = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>EDA to EasyEDA Pro Conversion Dashboard</title>
<style>
  :root {{ --bg:#0f172a; --card:#1e293b; --muted:#94a3b8; --text:#f1f5f9; --border:#334155; --ok:#22c55e; --warn:#f59e0b; --block:#a855f7; --fail:#ef4444; }}
  * {{ box-sizing:border-box; }}
  body {{ margin:0; font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif; background:var(--bg); color:var(--text); padding:24px; }}
  header {{ max-width:1400px; margin:0 auto 20px; }}
  h1 {{ margin:0; font-size:22px; }}
  .sub {{ color:var(--muted); font-size:13px; margin-top:4px; }}
  .kpis {{ max-width:1400px; margin:0 auto 20px; display:grid; grid-template-columns:repeat(auto-fit,minmax(160px,1fr)); gap:12px; }}
  .kpi {{ background:var(--card); border:1px solid var(--border); border-radius:10px; padding:14px 16px; }}
  .kpi .num {{ font-size:26px; font-weight:700; }}
  .kpi .lbl {{ font-size:12px; color:var(--muted); margin-top:4px; }}
  .toolbar {{ max-width:1400px; margin:0 auto 18px; display:flex; flex-wrap:wrap; gap:10px; align-items:center; }}
  .toolbar input {{ background:var(--card); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:8px 12px; min-width:260px; }}
  .toolbar button {{ background:var(--card); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:8px 12px; cursor:pointer; font-size:13px; }}
  .toolbar button.active {{ background:#2563eb; border-color:#2563eb; }}
  .toolbar a {{ margin-left:auto; color:#60a5fa; font-size:13px; text-decoration:none; }}
  .grid {{ max-width:1400px; margin:0 auto; display:grid; grid-template-columns:repeat(auto-fill,minmax(340px,1fr)); gap:14px; }}
  .card {{ background:var(--card); border:1px solid var(--border); border-radius:12px; padding:14px; display:flex; flex-direction:column; gap:10px; }}
  .card-head {{ display:flex; justify-content:space-between; align-items:flex-start; gap:8px; }}
  .card h3 {{ margin:2px 0 0; font-size:15px; word-break:break-all; }}
  .cat {{ font-size:11px; color:#60a5fa; text-transform:uppercase; letter-spacing:.05em; }}
  .badge {{ font-size:11px; font-weight:600; padding:3px 8px; border-radius:999px; white-space:nowrap; }}
  .st-ok {{ background:rgba(34,197,94,.18); color:#86efac; }}
  .st-warn {{ background:rgba(245,158,11,.18); color:#fcd34d; }}
  .st-block {{ background:rgba(168,85,247,.18); color:#d8b4fe; }}
  .st-fail {{ background:rgba(239,68,68,.18); color:#fca5a5; }}
  .meta {{ display:flex; flex-wrap:wrap; gap:6px; }}
  .pill {{ font-size:11px; background:#0f172a; border:1px solid var(--border); padding:2px 8px; border-radius:6px; color:#cbd5e1; }}
  .pill-cbb {{ border-color:#22c55e; color:#86efac; }}
  .pill-warn {{ border-color:#f59e0b; color:#fcd34d; }}
  .note {{ margin:0; font-size:12px; color:var(--muted); line-height:1.45; }}
  .thumbs {{ display:grid; grid-template-columns:1fr 1fr; gap:8px; }}
  .thumbs img {{ width:100%; height:130px; object-fit:contain; background:#0b1120; border:1px solid var(--border); border-radius:8px; cursor:zoom-in; }}
  #modal {{ display:none; position:fixed; inset:0; background:rgba(0,0,0,.85); align-items:center; justify-content:center; z-index:999; padding:24px; }}
  #modal img {{ max-width:95vw; max-height:92vh; border-radius:8px; background:#fff; }}
</style>
</head>
<body>
<header>
  <h1>EDA &rarr; EasyEDA Pro / CBB Conversion Dashboard</h1>
  <div class="sub">Generated: {html.escape(report['generated_at'])} &middot; Client: {html.escape(dist)} {html.escape(ver)} &middot; Elapsed: {elapsed}s</div>
</header>
<section class="kpis">
  <div class="kpi"><div class="num">{summary['total']}</div><div class="lbl">Total Projects</div></div>
  <div class="kpi"><div class="num" style="color:var(--ok)">{summary['success_full']}</div><div class="lbl">Full Success (SCH+PCB)</div></div>
  <div class="kpi"><div class="num" style="color:var(--warn)">{summary['partial']}</div><div class="lbl">Partial (SCH/PCB only)</div></div>
  <div class="kpi"><div class="num" style="color:var(--block)">{summary['blocked_cadence']}</div><div class="lbl">Cadence Binary</div></div>
  <div class="kpi"><div class="num" style="color:var(--fail)">{summary['failed']}</div><div class="lbl">Failed</div></div>
  <div class="kpi"><div class="num" style="color:#38bdf8">{summary['cbb_verified']}</div><div class="lbl">CBB Verified</div></div>
</section>
<div class="toolbar">
  <input id="q" type="search" placeholder="Search project / category / format..." oninput="applyFilter()" />
  <button class="active" onclick="setFilter('ALL',this)">All</button>
  <button onclick="setFilter('SUCCESS',this)">Success</button>
  <button onclick="setFilter('PARTIAL',this)">Partial</button>
  <button onclick="setFilter('BLOCKED',this)">Blocked</button>
  <button onclick="setFilter('FAILED',this)">Failed</button>
  <a href="https://easyeda.github.io/easyeda-viewer/" target="_blank" rel="noopener">Open EasyEDA Online Local Viewer &nearr;</a>
</div>
<main class="grid" id="grid">{''.join(cards)}</main>
<div id="modal" onclick="this.style.display='none'"><img id="mimg" src="" /></div>
<script>
let cur='ALL';
function setFilter(f,b){{cur=f;document.querySelectorAll('.toolbar button').forEach(x=>x.classList.remove('active'));b.classList.add('active');applyFilter();}}
function applyFilter(){{const q=document.getElementById('q').value.trim().toLowerCase();document.querySelectorAll('.card').forEach(c=>{{const st=c.dataset.status||'';c.style.display=((cur==='ALL'||st.startsWith(cur))&&(!q||(c.dataset.q||'').includes(q)))?'':'none';}});}}
function openModal(s){{document.getElementById('mimg').src=s;document.getElementById('modal').style.display='flex';}}
</script>
</body>
</html>
"""
with open(os.path.join(out_dir, 'dashboard.html'), 'w', encoding='utf-8') as f:
    f.write(dash_html)
print(json.dumps(summary, ensure_ascii=False, indent=2))
PYEOF
  elif [ "$JSON_TOOL" = "node" ]; then
    node - "$jsonl_file" "$out_dir" "$dist" "$ver" "$exe" "$elapsed" "$BASH_VERSION" <<'NODEEOF'
const fs = require('fs');
const path = require('path');
const [jsonlPath, outDir, dist, ver, exe, elapsed, bashVer] = process.argv.slice(2);
const results = fs.readFileSync(jsonlPath, 'utf8').split(/\r?\n/).filter(Boolean).map(JSON.parse);
const summary = {
  total: results.length,
  success_full: results.filter(r => r.status === 'SUCCESS').length,
  partial: results.filter(r => String(r.status || '').startsWith('PARTIAL')).length,
  blocked_cadence: results.filter(r => r.status === 'BLOCKED_CADENCE_BINARY').length,
  failed: results.filter(r => r.status === 'FAILED').length,
  cbb_verified: results.filter(r => r.cbb_verified === true).length,
};
const report = {
  generated_at: new Date().toISOString().replace('T', ' ').slice(0, 19),
  client_distribution: dist,
  client_version: ver,
  client_executable: exe,
  shell_version: `Bash ${bashVer}`,
  elapsed_sec: Number(elapsed),
  summary,
  results,
};
fs.writeFileSync(path.join(outDir, 'conversion_report.json'), JSON.stringify(report, null, 2));
const esc = s => String(s || '').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const md = [
  '# EDA to EasyEDA Pro Conversion & Verification Report', '',
  `- **Generated at**: \`${report.generated_at}\``,
  `- **Client**: \`${dist} ${ver}\` (\`${exe}\`)`,
  `- **Summary**: Total **${summary.total}** | Full Success **${summary.success_full}** | Partial **${summary.partial}** | Cadence Binary Blocked **${summary.blocked_cadence}** | Failed **${summary.failed}** | CBB Verified **${summary.cbb_verified}**`,
  `- **Elapsed**: ${elapsed} s`, '',
  '| # | Group | Project ID | Format | Status | Board (SCH/PCB) | CBB | DRC (SCH/PCB) | Note |',
  '| :---: | :---: | :--- | :---: | :---: | :---: | :---: | :---: | :--- |',
];
results.forEach((r, i) => {
  const rb = r.reimport_board;
  const btxt = rb ? `SCH:${rb.hasSchematic?'Y':'N'} / PCB:${rb.hasPcb?'Y':'N'}` : (r.status === 'SUCCESS' ? 'Bound' : '-');
  const dparts = [];
  if (r.drc && r.drc.sch && r.drc.sch.ok) dparts.push(`S:${(r.drc.sch.value.fatal||0)+(r.drc.sch.value.errors||0)}E/${r.drc.sch.value.warnings||0}W`);
  if (r.drc && r.drc.pcb && r.drc.pcb.ok) dparts.push(`P:${r.drc.pcb.value.totalCount||0}`);
  md.push(`| ${i+1} | \`${r.category}\` | \`${r.short_id}\` | ${r.eda_format} | ${r.status} | ${btxt} | ${r.cbb_verified?'true':'-'} | ${dparts.join(' ')||'-'} | ${r.note||''} |`);
});
fs.writeFileSync(path.join(outDir, 'REPORT.md'), md.join('\n') + '\n');
const cards = results.map(r => `<div class="card"><b>${esc(r.short_id)}</b> [${esc(r.status)}] (${esc(r.eda_format)}) ${r.note ? '<p>'+esc(r.note)+'</p>' : ''}</div>`).join('\n');
fs.writeFileSync(path.join(outDir, 'dashboard.html'), `<!doctype html><html><head><meta charset="utf-8"><title>Dashboard</title><style>body{font-family:sans-serif;background:#0f172a;color:#f1f5f9;padding:24px}.card{background:#1e293b;padding:12px;margin:8px 0;border-radius:8px}</style></head><body><h1>EDA &rarr; EasyEDA Pro Dashboard</h1>${cards}</body></html>`);
console.log(JSON.stringify(summary, null, 2));
NODEEOF
  fi
}

append_record_json() {
  # Safely append one result object as JSON line
  local jsonl_file="$1"
  local id="$2" short_id_v="$3" cat="$4" fmt="$5" st="$6" cbb_v="$7" board_json="$8" drc_json="$9" note="${10}" previews_csv="${11}"
  if [ "$JSON_TOOL" = "python3" ]; then
    python3 -c '
import sys, json
p, idv, sid, cat, fmt, st, cbb, bjson, djson, note, prevs = sys.argv[1:12]
rec = {
    "id": idv,
    "short_id": sid,
    "category": cat,
    "eda_format": fmt,
    "status": st,
    "cbb_verified": (cbb == "true"),
    "reimport_board": json.loads(bjson) if bjson and bjson != "null" else None,
    "drc": json.loads(djson) if djson and djson != "null" else None,
    "note": note,
    "previews": [x for x in prevs.split("|") if x],
}
with open(p, "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
' "$jsonl_file" "$id" "$short_id_v" "$cat" "$fmt" "$st" "$cbb_v" "$board_json" "$drc_json" "$note" "$previews_csv"
  elif [ "$JSON_TOOL" = "node" ]; then
    node -e '
const fs = require("fs");
const [p, idv, sid, cat, fmt, st, cbb, bjson, djson, note, prevs] = process.argv.slice(1);
const rec = {
  id: idv, short_id: sid, category: cat, eda_format: fmt, status: st,
  cbb_verified: cbb === "true",
  reimport_board: bjson && bjson !== "null" ? JSON.parse(bjson) : null,
  drc: djson && djson !== "null" ? JSON.parse(djson) : null,
  note, previews: prevs ? prevs.split("|").filter(Boolean) : []
};
fs.appendFileSync(p, JSON.stringify(rec) + "\n");
' "$jsonl_file" "$id" "$short_id_v" "$cat" "$fmt" "$st" "$cbb_v" "$board_json" "$drc_json" "$note" "$previews_csv"
  fi
}

# ==================== MAIN ====================
START_TS="$(date +%s)"
CLIENT_EXE=""
CLIENT_DIST=""
CLIENT_VERSION="unknown"

# Mode 1: --doctor (read-only environment diagnostics)
if [ "$DOCTOR_MODE" = "true" ]; then
  detect_cli
  FOUND="false"; CONNECTED="false"; MODE_VAL=""
  if [ -n "$CLIENT_EXE" ]; then
    FOUND="true"
    DR="$("$CLIENT_EXE" doctor 2>/dev/null || true)"
    [ "$(json_get "$DR" "value.connected" 2>/dev/null || true)" = "true" ] && CONNECTED="true"
    MR="$("$CLIENT_EXE" mode query 2>/dev/null || true)"
    MODE_VAL="$(json_get "$MR" "value.mode" 2>/dev/null || true)"
  fi
  NODE_BIN="$(command -v node 2>/dev/null || true)"
  VIEWER_OK="false"
  [ -n "$VIEWER_DIR" ] && [ -n "$NODE_BIN" ] && [ -f "${VIEWER_DIR}/scripts/export.mjs" ] && VIEWER_OK="true"
  OK_FLAG="false"
  [ "$FOUND" = "true" ] && [ "$CONNECTED" = "true" ] && OK_FLAG="true"
  printf '{"ok":%s,"os":"%s","shell":"Bash %s","client":{"found":%s,"distribution":"%s","version":"%s","executable":"%s","connected":%s,"mode":"%s"},"tools":{"sevenZip":"%s","node":"%s","jsonTool":"%s","viewerExport":%s}}\n' \
    "$OK_FLAG" "$(uname -s)" "$BASH_VERSION" "$FOUND" "$CLIENT_DIST" "$CLIENT_VERSION" "$CLIENT_EXE" "$CONNECTED" "$MODE_VAL" "$SEVEN_Z" "$NODE_BIN" "$JSON_TOOL" "$VIEWER_OK"
  [ "$FOUND" = "true" ] && exit 0 || exit 1
fi

if [ -z "$INPUT_PATH" ] || [ -z "$OUTPUT_DIR" ]; then
  echo "[ERROR] Both --input and --output are required (unless --doctor is specified)." >&2
  usage
  exit 2
fi

if ! command -v unzip >/dev/null 2>&1 || ! command -v zip >/dev/null 2>&1; then
  echo "[ERROR] 'zip' and 'unzip' are required on macOS/Linux." >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR"
OUT_ABS="$(cd "$OUTPUT_DIR" && pwd)"
OUT_SUB="${OUT_ABS}/output"
JSONL_FILE="${OUT_ABS}/.results.jsonl"
: > "$JSONL_FILE"

# Mode 2: --cbb-only (fast offline .epro2 -> CBB .epro2 batch patcher)
if [ "$CBB_ONLY" = "true" ]; then
  mkdir -p "${OUT_SUB}/cbb"
  EPRO2_LIST="$(mktemp)"
  if [ -f "$INPUT_PATH" ]; then
    printf '%s\n' "$INPUT_PATH" > "$EPRO2_LIST"
  elif [ -d "$INPUT_PATH" ]; then
    find "$INPUT_PATH" -type f -iname '*.epro2' | sort > "$EPRO2_LIST"
  else
    rm -f "$EPRO2_LIST"
    echo "[ERROR] InputPath not found: $INPUT_PATH" >&2
    exit 1
  fi
  while IFS= read -r ef; do
    [ -z "$ef" ] && continue
    bn="$(basename "$ef" .epro2)"
    clean_base="$(printf '%s' "$bn" | sed -E 's/_CBB$//I')"
    if [ -n "$ONLY_ID" ] && [ "$bn" != "$ONLY_ID" ] && [ "$clean_base" != "$ONLY_ID" ]; then continue; fi
    cat_name="default"
    dst_cbb="${OUT_SUB}/cbb/${cat_name}/${clean_base}_CBB.epro2"
    if patch_epro2_and_cbb "$ef" "" "$dst_cbb"; then
      echo "[CBB] ${cat_name}/${clean_base} -> ${dst_cbb}"
      append_record_json "$JSONL_FILE" "$clean_base" "$clean_base" "$cat_name" "EasyEDA Pro (.epro2)" "SUCCESS" "true" "null" "null" "patched cbb_project=true" ""
    else
      append_record_json "$JSONL_FILE" "$clean_base" "$clean_base" "$cat_name" "EasyEDA Pro (.epro2)" "FAILED" "false" "null" "null" "cbb_project key not found" ""
    fi
  done < "$EPRO2_LIST"
  rm -f "$EPRO2_LIST"
  ELAPSED="$(( $(date +%s) - START_TS ))"
  echo ""
  echo "=== SUMMARY (--cbb-only) ==="
  write_all_reports "$JSONL_FILE" "$OUT_ABS" "cbb-only-patcher" "offline" "none" "$ELAPSED"
  rm -f "$JSONL_FILE"
  exit 0
fi

detect_cli
if [ -z "$CLIENT_EXE" ]; then
  echo "[ERROR] No CLI-capable EasyEDA Pro / JLCEDA Pro desktop client (v4.1.70+) found." >&2
  exit 1
fi
echo "[INFO] Detected ${CLIENT_DIST} ${CLIENT_VERSION} at ${CLIENT_EXE}"

SOURCES_ROOT="${OUT_ABS}/sources"
mkdir -p "${SOURCES_ROOT}" "${OUT_SUB}/eprj3" "${OUT_SUB}/epro2" "${OUT_SUB}/cbb" "${OUT_SUB}/preview"

# Optional --resume snapshot from previous conversion_report.json
PREV_JSON_FILE="${OUT_ABS}/conversion_report.json"
PREV_CACHE_DIR="$(mktemp -d)"
if [ "$RESUME_MODE" = "true" ] && [ -f "$PREV_JSON_FILE" ] && [ "$JSON_TOOL" = "python3" ]; then
  python3 - "$PREV_JSON_FILE" "$PREV_CACHE_DIR" <<'PYRES'
import sys, os, json
rep = json.load(open(sys.argv[1], encoding='utf-8'))
cache_dir = sys.argv[2]
cnt = 0
for r in rep.get('results', []):
    key = f"{r.get('category','')}__{r.get('short_id','')}".replace('/', '_')
    open(os.path.join(cache_dir, key + '.json'), 'w', encoding='utf-8').write(json.dumps(r, ensure_ascii=False))
    cnt += 1
print(f"[INFO] --resume loaded {cnt} existing record(s)")
PYRES
fi

RAW_STAGE="$(mktemp -d)"
STAGE_ROOT=""
SESSION_ID=""

cleanup() {
  if [ -n "$SESSION_ID" ] && [ -n "$CLIENT_EXE" ]; then
    "$CLIENT_EXE" session close --session "$SESSION_ID" --destroy >/dev/null 2>&1 || true
    echo "[INFO] Closed headless session ${SESSION_ID}"
  fi
  [ -n "$RAW_STAGE" ] && rm -rf "$RAW_STAGE"
  [ -n "$STAGE_ROOT" ] && rm -rf "$STAGE_ROOT"
  [ -n "$PREV_CACHE_DIR" ] && rm -rf "$PREV_CACHE_DIR"
  rm -f "$JSONL_FILE"
}
trap cleanup EXIT

if [ -f "$INPUT_PATH" ]; then
  low_in="$(to_lower "$INPUT_PATH")"
  case "$low_in" in
    *.zip|*.7z) extract_archive "$INPUT_PATH" "$RAW_STAGE" ;;
    *)
      s="$(safe_slug "$(basename "$INPUT_PATH")")"
      mkdir -p "${RAW_STAGE}/${s}"
      cp "$INPUT_PATH" "${RAW_STAGE}/${s}/"
      ;;
  esac
elif [ -d "$INPUT_PATH" ]; then
  cp -R "${INPUT_PATH}/." "$RAW_STAGE/"
else
  echo "[ERROR] InputPath not found: $INPUT_PATH" >&2
  exit 1
fi

SCAN_ROOT="$RAW_STAGE"
for _ in 1 2 3; do
  if ! has_eda_files_directly "$SCAN_ROOT"; then
    dir_cnt="$(find "$SCAN_ROOT" -maxdepth 1 -mindepth 1 -type d | wc -l | tr -d ' ')"
    arc_cnt="$(find "$SCAN_ROOT" -maxdepth 1 -type f \( -iname '*.zip' -o -iname '*.7z' \) | wc -l | tr -d ' ')"
    if [ "$dir_cnt" = "1" ] && [ "$arc_cnt" = "0" ]; then
      SCAN_ROOT="$(find "$SCAN_ROOT" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
    else
      break
    fi
  else
    break
  fi
done

ENTRY_LIST="${RAW_STAGE}/.entries.tsv"
: > "$ENTRY_LIST"

if has_eda_files_directly "$SCAN_ROOT"; then
  printf '%s\t%s\t%s\t%s\n' "default" "$(basename "$INPUT_PATH")" "$SCAN_ROOT" "false" >> "$ENTRY_LIST"
else
  while IFS= read -r child; do
    bn="$(basename "$child")"
    if [ -d "$child" ]; then
      if has_eda_files_directly "$child"; then
        printf '%s\t%s\t%s\t%s\n' "default" "$bn" "$child" "false" >> "$ENTRY_LIST"
      else
        cat_slug="$(safe_slug "$bn")"
        while IFS= read -r sub; do
          sbn="$(basename "$sub")"
          if [ -d "$sub" ]; then
            printf '%s\t%s\t%s\t%s\n' "$cat_slug" "$sbn" "$sub" "false" >> "$ENTRY_LIST"
          else
            low_s="$(to_lower "$sbn")"
            case "$low_s" in
              *.zip|*.7z) printf '%s\t%s\t%s\t%s\n' "$cat_slug" "$sbn" "$sub" "true" >> "$ENTRY_LIST" ;;
            esac
          fi
        done < <(find "$child" -maxdepth 1 -mindepth 1 | sort)
      fi
    else
      low_c="$(to_lower "$bn")"
      case "$low_c" in
        *.zip|*.7z) printf '%s\t%s\t%s\t%s\n' "default" "$bn" "$child" "true" >> "$ENTRY_LIST" ;;
      esac
    fi
  done < <(find "$SCAN_ROOT" -maxdepth 1 -mindepth 1 | sort)
fi

TOTAL_FOUND="$(wc -l < "$ENTRY_LIST" | tr -d ' ')"
if [ "$TOTAL_FOUND" = "0" ]; then
  echo "[ERROR] No EDA projects discovered under: $INPUT_PATH" >&2
  exit 1
fi
echo "[INFO] Discovered ${TOTAL_FOUND} project(s)"

OPEN_JSON="$("$CLIENT_EXE" open --headless true)"
if [ "$(json_get "$OPEN_JSON" "ok")" != "true" ]; then
  echo "[ERROR] Failed to open headless session: $OPEN_JSON" >&2
  exit 1
fi
SESSION_ID="$(json_get "$OPEN_JSON" "value.sessionId")"
echo "[INFO] Opened headless session: ${SESSION_ID}"

ENV_JSON="$("$CLIENT_EXE" invoke --session "$SESSION_ID" --timeout 30000 --args '{"action":"env"}' --code-file "$CONVERT_JS")"
CLIENT_PROJECTS_ROOT="$(json_get "$ENV_JSON" "value.projectsPaths.value.0")"
if [ -z "$CLIENT_PROJECTS_ROOT" ]; then
  if [ "$CLIENT_DIST" = "easyeda-pro" ]; then
    CLIENT_PROJECTS_ROOT="${HOME}/Documents/EasyEDA-Pro/projects"
  else
    CLIENT_PROJECTS_ROOT="${HOME}/Documents/LCEDA-Pro/projects"
  fi
fi
PRO_FILE_TYPE="JLCEDA Pro"
[ "$CLIENT_DIST" = "easyeda-pro" ] && PRO_FILE_TYPE="EasyEDA Pro"

STAGE_ROOT="${CLIENT_PROJECTS_ROOT}/_e2e"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE_ROOT"

IDX=0
while IFS=$'\t' read -r CAT ORIG_NAME ENT_PATH IS_ARC; do
  SLUG="$(safe_slug "$ORIG_NAME")"
  SID_SHORT="$(short_id "$SLUG")"
  if [ -n "$ONLY_ID" ] && [ "$SLUG" != "$ONLY_ID" ] && [ "$SID_SHORT" != "$ONLY_ID" ]; then
    continue
  fi
  IDX=$((IDX + 1))

  OUT_EPRJ3="${OUT_SUB}/eprj3/${CAT}/${SID_SHORT}"
  OUT_EPRO2="${OUT_SUB}/epro2/${CAT}/${SID_SHORT}.epro2"
  OUT_CBB="${OUT_SUB}/cbb/${CAT}/${SID_SHORT}_CBB.epro2"

  # Check --resume cache
  CACHE_FILE="${PREV_CACHE_DIR}/${CAT}__${SID_SHORT}.json"
  if [ "$RESUME_MODE" = "true" ] && [ -f "$CACHE_FILE" ]; then
    PREV_LINE="$(cat "$CACHE_FILE")"
    PREV_ST="$(json_get "$PREV_LINE" "status")"
    PREV_DRC="$(json_get "$PREV_LINE" "drc")"
    FILES_OK="false"
    if [ -f "$OUT_EPRO2" ] && { [ "$CBB_MODE" != "true" ] || [ -f "$OUT_CBB" ]; }; then
      FILES_OK="true"
    fi
    DRC_OK="true"
    [ "$RUN_DRC" = "true" ] && [ -z "$PREV_DRC" ] && DRC_OK="false"
    if [ "$PREV_ST" = "SUCCESS" ] && [ "$FILES_OK" = "true" ] && [ "$DRC_OK" = "true" ]; then
      echo ""
      echo "[${IDX}/${TOTAL_FOUND}] ${CAT}/${SID_SHORT} -> RESUME SKIP (already SUCCESS)"
      printf '%s\n' "$PREV_LINE" >> "$JSONL_FILE"
      continue
    fi
  fi

  DEST_SRC="${SOURCES_ROOT}/${CAT}/${SID_SHORT}"
  rm -rf "$DEST_SRC"
  mkdir -p "$DEST_SRC"
  if [ "$IS_ARC" = "true" ]; then
    extract_archive "$ENT_PATH" "$DEST_SRC"
  else
    cp -R "${ENT_PATH}/." "$DEST_SRC/"
  fi
  expand_nested_archives "$DEST_SRC"

  SCHDOC="$(find "$DEST_SRC" -type f -iname '*.schdoc' ! -path '*/History/*' ! -path '*/history/*' | sort | head -n 1 || true)"
  PCBDOC="$(find "$DEST_SRC" -type f -iname '*.pcbdoc' ! -path '*/History/*' ! -path '*/history/*' | sort | head -n 1 || true)"
  OLDSCH="$(find "$DEST_SRC" -type f -iname '*.sch' ! -path '*/History/*' ! -path '*/history/*' | sort | head -n 1 || true)"
  OLDPCB="$(find "$DEST_SRC" -type f -iname '*.pcb' ! -path '*/History/*' ! -path '*/history/*' | sort | head -n 1 || true)"
  KICAD_ANY="$(find "$DEST_SRC" -type f \( -iname '*.kicad_pro' -o -iname '*.kicad_sch' -o -iname '*.kicad_pcb' \) ! -path '*/History/*' | head -n 1 || true)"
  DSN_FILE="$(find "$DEST_SRC" -type f -iname '*.dsn' ! -path '*/History/*' | head -n 1 || true)"
  BRD_FILE="$(find "$DEST_SRC" -type f -iname '*.brd' ! -path '*/History/*' | head -n 1 || true)"
  CAD_ASCII="$(find "$DEST_SRC" -type f \( -iname '*.edf' -o -iname '*.edif' -o -iname '*.ebrd' -o -iname '*.edra' -o -iname '*.alg' \) | head -n 1 || true)"
  ASC_FILE="$(find "$DEST_SRC" -type f -iname '*.asc' | head -n 1 || true)"
  EPRO_FILE="$(find "$DEST_SRC" -type f \( -iname '*.epro' -o -iname '*.epro2' \) | head -n 1 || true)"

  EDA_FMT="Unknown"; IMP_MODE="paired"; API_TYPE=""; SCH_PICK=""; PCB_PICK=""; SINGLE_ZIP_PATTERN=""; NOTE=""

  if [ -n "$KICAD_ANY" ]; then
    EDA_FMT="KiCad"; IMP_MODE="single"; API_TYPE="KiCad"; SINGLE_ZIP_PATTERN="kicad"
  elif [ -n "$SCHDOC" ] || [ -n "$PCBDOC" ]; then
    EDA_FMT="Altium Designer"; IMP_MODE="paired"; API_TYPE="Altium Designer"
    if [ -n "$SCHDOC" ]; then SCH_PICK="$SCHDOC"
    elif [ -n "$OLDSCH" ]; then SCH_PICK="$OLDSCH"; NOTE="legacy .Sch staged as .SchDoc"
    fi
    PCB_PICK="$PCBDOC"
  elif [ -n "$EPRO_FILE" ]; then
    EDA_FMT="EasyEDA Pro"; IMP_MODE="single"; API_TYPE="$PRO_FILE_TYPE"; SINGLE_ZIP_PATTERN="epro"
  elif [ -n "$CAD_ASCII" ]; then
    EDA_FMT="OrCAD/Allegro ASCII"; IMP_MODE="single"; API_TYPE="Allegro"; SINGLE_ZIP_PATTERN="cadence_ascii"
  elif [ -n "$BRD_FILE" ] && is_eagle_brd "$BRD_FILE"; then
    EDA_FMT="EAGLE"; IMP_MODE="paired"; API_TYPE="EAGLE"; SCH_PICK="$OLDSCH"; PCB_PICK="$BRD_FILE"
  elif [ -n "$DSN_FILE" ] || [ -n "$BRD_FILE" ]; then
    EDA_FMT="OrCAD/Allegro Binary"; IMP_MODE="blocked"
  elif [ -n "$OLDSCH" ] || [ -n "$OLDPCB" ]; then
    if [ -n "$OLDSCH" ] && is_ole2_file "$OLDSCH"; then
      EDA_FMT="Altium Designer"; API_TYPE="Altium Designer"; NOTE="legacy .Sch staged as .SchDoc"
    else
      EDA_FMT="Protel"; API_TYPE="Protel"
    fi
    IMP_MODE="paired"; SCH_PICK="$OLDSCH"; PCB_PICK="$OLDPCB"
  elif [ -n "$ASC_FILE" ]; then
    if is_ltspice_asc "$ASC_FILE"; then EDA_FMT="LTspice"; API_TYPE="LTspice"
    else EDA_FMT="PADS"; API_TYPE="PADS"
    fi
    IMP_MODE="single"; SINGLE_ZIP_PATTERN="asc"
  fi

  echo ""
  echo "[${IDX}/${TOTAL_FOUND}] ${CAT}/${SID_SHORT} (${EDA_FMT})"

  if [ "$IMP_MODE" = "blocked" ]; then
    echo "  -> BLOCKED_CADENCE_BINARY"
    append_record_json "$JSONL_FILE" "$SLUG" "$SID_SHORT" "$CAT" "$EDA_FMT" "BLOCKED_CADENCE_BINARY" "false" "null" "null" "Cadence binary .DSN/.brd requires ASCII pre-export (.edf/.ebrd)" ""
    continue
  fi
  if [ "$EDA_FMT" = "Unknown" ]; then
    echo "  -> FAILED (no recognized EDA files)"
    append_record_json "$JSONL_FILE" "$SLUG" "$SID_SHORT" "$CAT" "$EDA_FMT" "FAILED" "false" "null" "null" "No recognized EDA files" ""
    continue
  fi

  P_STAGE="${STAGE_ROOT}/p${IDX}"
  P_EPRJ3="${P_STAGE}/e"
  P_REIMP="${P_STAGE}/r"
  rm -rf "$P_STAGE"
  mkdir -p "$P_EPRJ3" "$P_REIMP"
  mkdir -p "$(dirname "$OUT_EPRO2")" "$(dirname "$OUT_CBB")" "${OUT_SUB}/preview/${CAT}"

  ARGS_JSON=""
  if [ "$IMP_MODE" = "single" ]; then
    PRIMARY_PATH=""; PRIMARY_NAME=""
    if [ "$SINGLE_ZIP_PATTERN" = "epro" ]; then
      PRIMARY_NAME="${SID_SHORT}.${EPRO_FILE##*.}"
      PRIMARY_PATH="${P_STAGE}/${PRIMARY_NAME}"
      cp "$EPRO_FILE" "$PRIMARY_PATH"
    elif [ "$SINGLE_ZIP_PATTERN" = "asc" ]; then
      PRIMARY_NAME="${SID_SHORT}.asc"
      PRIMARY_PATH="${P_STAGE}/${PRIMARY_NAME}"
      cp "$ASC_FILE" "$PRIMARY_PATH"
    else
      PRIMARY_NAME="${SID_SHORT}.zip"
      PRIMARY_PATH="${P_STAGE}/${PRIMARY_NAME}"
      (cd "$DEST_SRC" && zip -qr "$PRIMARY_PATH" .)
    fi
    ARGS_JSON="$(printf '{"action":"import_and_export","projectId":"%s","importMode":"single","fileType":"%s","primaryPath":"%s","primaryName":"%s","eprj3ParentFolder":"%s","outputEpro2":"%s"}' \
      "$SID_SHORT" "$API_TYPE" "$PRIMARY_PATH" "$PRIMARY_NAME" "$P_EPRJ3" "$OUT_EPRO2")"
  else
    SCH_ST_PATH=""; SCH_ST_NAME=""
    PCB_ST_PATH=""; PCB_ST_NAME=""
    if [ -n "$SCH_PICK" ]; then
      SCH_EXT=".${SCH_PICK##*.}"
      [ "$API_TYPE" = "Altium Designer" ] && SCH_EXT=".SchDoc"
      SCH_ST_NAME="${SID_SHORT}${SCH_EXT}"
      SCH_ST_PATH="${P_STAGE}/${SCH_ST_NAME}"
      cp "$SCH_PICK" "$SCH_ST_PATH"
    fi
    if [ -n "$PCB_PICK" ]; then
      PCB_EXT=".${PCB_PICK##*.}"
      [ "$API_TYPE" = "Altium Designer" ] && PCB_EXT=".PcbDoc"
      PCB_ST_NAME="${SID_SHORT}${PCB_EXT}"
      PCB_ST_PATH="${P_STAGE}/${PCB_ST_NAME}"
      cp "$PCB_PICK" "$PCB_ST_PATH"
    fi
    ARGS_JSON="$(printf '{"action":"import_and_export","projectId":"%s","importMode":"paired","fileType":"%s","schPath":"%s","schName":"%s","pcbPath":"%s","pcbName":"%s","eprj3ParentFolder":"%s","outputEpro2":"%s"}' \
      "$SID_SHORT" "$API_TYPE" "$SCH_ST_PATH" "$SCH_ST_NAME" "$PCB_ST_PATH" "$PCB_ST_NAME" "$P_EPRJ3" "$OUT_EPRO2")"
  fi

  IMP_OUT="$("$CLIENT_EXE" invoke --session "$SESSION_ID" --timeout "$TIMEOUT_MS" --args "$ARGS_JSON" --code-file "$CONVERT_JS" || true)"
  if [ "$(json_get "$IMP_OUT" "ok")" != "true" ]; then
    ERR_MSG="$(json_get "$IMP_OUT" "error.message")"
    echo "  -> FAILED: ${ERR_MSG}"
    append_record_json "$JSONL_FILE" "$SLUG" "$SID_SHORT" "$CAT" "$EDA_FMT" "FAILED" "false" "null" "null" "$ERR_MSG" ""
    rm -rf "$P_STAGE"
    continue
  fi

  CREATED_DIR="$(find "$P_EPRJ3" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
  rm -rf "$OUT_EPRJ3"
  cp -R "$CREATED_DIR" "$OUT_EPRJ3"
  patch_eprj3_board "$OUT_EPRJ3"

  CBB_TARGET=""
  [ "$CBB_MODE" = "true" ] && CBB_TARGET="$OUT_CBB"
  patch_epro2_and_cbb "$OUT_EPRO2" "$OUT_EPRO2" "$CBB_TARGET"

  VERIFY_SRC="$OUT_EPRO2"
  [ "$CBB_MODE" = "true" ] && VERIFY_SRC="$OUT_CBB"
  V_LEAF="$(basename "$VERIFY_SRC")"
  cp "$VERIFY_SRC" "${P_STAGE}/${V_LEAF}"
  REIMP_ARG="null"
  if [ "$SKIP_REIMPORT" = "false" ] || [ "$RUN_DRC" = "true" ]; then
    REIMP_ARG="\"${P_REIMP}\""
  fi
  VER_TIMEOUT="120000"
  [ "$RUN_DRC" = "true" ] && VER_TIMEOUT="240000"
  VER_ARGS="$(printf '{"action":"verify_cbb","cbbPath":"%s","cbbName":"%s","proFileType":"%s","reimpFolder":%s,"runDrc":%s}' \
    "${P_STAGE}/${V_LEAF}" "$V_LEAF" "$PRO_FILE_TYPE" "$REIMP_ARG" "$RUN_DRC")"
  VER_OUT="$("$CLIENT_EXE" invoke --session "$SESSION_ID" --timeout "$VER_TIMEOUT" --args "$VER_ARGS" --code-file "$CONVERT_JS" || true)"

  CBB_OK="false"
  [ "$(json_get "$VER_OUT" "value.extractProjectInfo.cbbProject")" = "true" ] && CBB_OK="true"
  BOARD_JSON="$(json_get "$VER_OUT" "value.boards.0")"
  [ -z "$BOARD_JSON" ] && BOARD_JSON="null"
  DRC_JSON="$(json_get "$VER_OUT" "value.drc")"
  [ -z "$DRC_JSON" ] && DRC_JSON="null"

  STATUS="SUCCESS"
  if [ "$IMP_MODE" = "paired" ] && [ -z "$PCB_PICK" ]; then
    STATUS="PARTIAL_SCH_ONLY"
    NOTE="${NOTE:+${NOTE}; }missing PCB file"
  elif [ "$IMP_MODE" = "paired" ] && [ -z "$SCH_PICK" ]; then
    STATUS="PARTIAL_PCB_ONLY"
    NOTE="${NOTE:+${NOTE}; }missing SCH file"
  fi

  PREV_CSV=""
  if [ -n "$VIEWER_DIR" ] && [ -f "${VIEWER_DIR}/scripts/export.mjs" ] && command -v node >/dev/null 2>&1; then
    P1="${OUT_SUB}/preview/${CAT}/${SID_SHORT}_SCH.png"
    if node "${VIEWER_DIR}/scripts/export.mjs" "$VERIFY_SRC" --doc 1 -o "$P1" --width 1600 >/dev/null 2>&1 && [ -f "$P1" ]; then
      PREV_CSV="output/preview/${CAT}/${SID_SHORT}_SCH.png"
    fi
    if [ "$STATUS" = "SUCCESS" ]; then
      P2="${OUT_SUB}/preview/${CAT}/${SID_SHORT}_PCB.png"
      if node "${VIEWER_DIR}/scripts/export.mjs" "$VERIFY_SRC" --doc 2 -o "$P2" --width 1600 >/dev/null 2>&1 && [ -f "$P2" ]; then
        PREV_CSV="${PREV_CSV:+${PREV_CSV}|}output/preview/${CAT}/${SID_SHORT}_PCB.png"
      fi
    fi
  fi

  echo "  -> ${STATUS} | cbbVerified=${CBB_OK}"
  append_record_json "$JSONL_FILE" "$SLUG" "$SID_SHORT" "$CAT" "$EDA_FMT" "$STATUS" "$CBB_OK" "$BOARD_JSON" "$DRC_JSON" "$NOTE" "$PREV_CSV"
  rm -rf "$P_STAGE"
done < "$ENTRY_LIST"

ELAPSED="$(( $(date +%s) - START_TS ))"
echo ""
echo "=== SUMMARY ==="
write_all_reports "$JSONL_FILE" "$OUT_ABS" "$CLIENT_DIST" "$CLIENT_VERSION" "$CLIENT_EXE" "$ELAPSED"
echo "Report   : ${OUT_ABS}/REPORT.md"
echo "Dashboard: ${OUT_ABS}/dashboard.html"
