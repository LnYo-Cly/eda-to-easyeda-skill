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
SYNC_VIA_RULES="true"
LINK_FOOTPRINTS="true"
PACK_MODE="false"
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
  --no-sync-via-rules       Disable automatic sync of untouched AD default 50/28 mil RoutingVias rule
  --no-link-footprints      Disable automatic SCH-to-PCB footprint linking for empty SCH devices
  --pack                    Bundle deliverable.zip (dashboard, reports, CBB/epro2, previews)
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
    --no-sync-via-rules) SYNC_VIA_RULES="false"; shift ;;
    --no-link-footprints) LINK_FOOTPRINTS="false"; shift ;;
    --pack) PACK_MODE="true"; shift ;;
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
    python3 - "$eprj3_dir" "$eprj3_file" "$SYNC_VIA_RULES" <<'PYEPRJ'
import json, os, sys
from collections import Counter

eprj3_dir, eprj3_file, sync_via_str = sys.argv[1:4]
sync_via = (sync_via_str == "true")
d = json.load(open(eprj3_file, encoding="utf-8"))
boards = d.get("profile", {}).get("boards", {})
pcbs = d.get("profile", {}).get("pcbs", {})
bu = next(iter(boards.keys())) if boards else ""
if bu and pcbs:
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
        if not fn.lower().endswith(".epcb2"):
            continue
        fp = os.path.join(pcb_dir, fn)
        lines = open(fp, encoding="utf-8", errors="replace").read().splitlines()
        c2 = False
        vias = []
        via_rule_idx = -1
        for i, l in enumerate(lines):
            if bu and '"type":"META"' in l[:60] and '"board":""' in l:
                lines[i] = l.replace('"board":""', f'"board":"{bu}"')
                c2 = True
            elif sync_via and '||' in l:
                hp = l[:90]
                if '"type":"VIA"' in hp:
                    try:
                        b = json.loads(l.split('||', 1)[1].rstrip('|'))
                        od = float(b.get('viaDiameter', 0) or 0)
                        hd = float(b.get('holeDiameter', 0) or 0)
                        if od > 0 and hd > 0:
                            vias.append((round(od, 4), round(hd, 4)))
                    except Exception:
                        pass
                elif via_rule_idx < 0 and '"type":"RULE"' in hp and 'RADIUS' in l and '"DEFAULT"' in l:
                    via_rule_idx = i
        if sync_via and via_rule_idx >= 0 and vias:
            rl = lines[via_rule_idx]
            rh, rb = rl.split('||', 1)
            tail = '|' if rb.endswith('|') else ''
            try:
                robj = json.loads(rb.rstrip('|'))
                rc = robj.get('ruleContext') or {}
                if (robj.get('ruleState') == 'DEFAULT' and
                    abs(float(rc.get('minRadius', 0)) - 25.0) < 0.05 and
                    abs(float(rc.get('defRadius', 0)) - 25.0) < 0.05 and
                    abs(float(rc.get('maxRadius', 0)) - 25.0) < 0.05 and
                    abs(float(rc.get('minInner', 0)) - 14.0) < 0.05 and
                    abs(float(rc.get('defInner', 0)) - 14.0) < 0.05 and
                    abs(float(rc.get('maxInner', 0)) - 14.0) < 0.05):
                    min_r = round(min(min(v[0] for v in vias) / 2.0, 25.0), 4)
                    max_r = round(max(max(v[0] for v in vias) / 2.0, 25.0), 4)
                    min_i = round(min(min(v[1] for v in vias) / 2.0, 14.0), 4)
                    max_i = round(max(max(v[1] for v in vias) / 2.0, 14.0), 4)
                    if not (abs(min_r - 25.0) < 0.05 and abs(max_r - 25.0) < 0.05 and abs(min_i - 14.0) < 0.05 and abs(max_i - 14.0) < 0.05):
                        mode_od, mode_hd = Counter(vias).most_common(1)[0][0]
                        rc['minRadius'] = min_r
                        rc['defRadius'] = round(mode_od / 2.0, 4)
                        rc['maxRadius'] = max_r
                        rc['minInner'] = min_i
                        rc['defInner'] = round(mode_hd / 2.0, 4)
                        rc['maxInner'] = max_i
                        lines[via_rule_idx] = rh + '||' + json.dumps(robj, ensure_ascii=False, separators=(',', ':')) + tail
                        c2 = True
            except Exception:
                pass
        if c2:
            open(fp, "w", encoding="utf-8").write("\n".join(lines))
PYEPRJ
  elif [ "$JSON_TOOL" = "node" ]; then
    node - "$eprj3_dir" "$eprj3_file" "$SYNC_VIA_RULES" <<'NODEEPRJ'
const fs = require('fs');
const path = require('path');
const [eprj3Dir, eprj3File, syncViaStr] = process.argv.slice(2);
const syncVia = syncViaStr === 'true';
const d = JSON.parse(fs.readFileSync(eprj3File, 'utf8'));
const boards = (d.profile && d.profile.boards) || {};
const pcbs = (d.profile && d.profile.pcbs) || {};
const bu = Object.keys(boards)[0] || '';
if (bu && Object.keys(pcbs).length > 0) {
  let changed = false;
  for (const p of Object.values(pcbs)) {
    if (!p.board) { p.board = bu; changed = true; }
  }
  if (changed) fs.writeFileSync(eprj3File, JSON.stringify(d, null, 2));
}
const pcbDir = path.join(eprj3Dir, 'pcb');
if (fs.existsSync(pcbDir)) {
  for (const fn of fs.readdirSync(pcbDir)) {
    if (!fn.toLowerCase().endsWith('.epcb2')) continue;
    const fp = path.join(pcbDir, fn);
    const lines = fs.readFileSync(fp, 'utf8').split(/\r?\n/);
    let c2 = false;
    const vias = [];
    let viaRuleIdx = -1;
    for (let i = 0; i < lines.length; i++) {
      const l = lines[i];
      if (bu && l.slice(0, 60).includes('"type":"META"') && l.includes('"board":""')) {
        lines[i] = l.replace('"board":""', `"board":"${bu}"`);
        c2 = true;
      } else if (syncVia && l.includes('||')) {
        const hp = l.slice(0, 90);
        if (hp.includes('"type":"VIA"')) {
          try {
            const b = JSON.parse(l.slice(l.indexOf('||') + 2).replace(/\|$/, ''));
            const od = Number(b.viaDiameter || 0), hd = Number(b.holeDiameter || 0);
            if (od > 0 && hd > 0) vias.push([Number(od.toFixed(4)), Number(hd.toFixed(4))]);
          } catch {}
        } else if (viaRuleIdx < 0 && hp.includes('"type":"RULE"') && l.includes('RADIUS') && l.includes('"DEFAULT"')) {
          viaRuleIdx = i;
        }
      }
    }
    if (syncVia && viaRuleIdx >= 0 && vias.length > 0) {
      const rl = lines[viaRuleIdx];
      const sep = rl.indexOf('||');
      const rh = rl.slice(0, sep), rb = rl.slice(sep + 2);
      const tail = rb.endsWith('|') ? '|' : '';
      try {
        const robj = JSON.parse(rb.replace(/\|$/, ''));
        const rc = robj.ruleContext || {};
        if (robj.ruleState === 'DEFAULT' &&
            Math.abs(Number(rc.minRadius || 0) - 25) < 0.05 &&
            Math.abs(Number(rc.defRadius || 0) - 25) < 0.05 &&
            Math.abs(Number(rc.maxRadius || 0) - 25) < 0.05 &&
            Math.abs(Number(rc.minInner || 0) - 14) < 0.05 &&
            Math.abs(Number(rc.defInner || 0) - 14) < 0.05 &&
            Math.abs(Number(rc.maxInner || 0) - 14) < 0.05) {
          const minR = Number(Math.min(Math.min(...vias.map(v => v[0])) / 2, 25).toFixed(4));
          const maxR = Number(Math.max(Math.max(...vias.map(v => v[0])) / 2, 25).toFixed(4));
          const minI = Number(Math.min(Math.min(...vias.map(v => v[1])) / 2, 14).toFixed(4));
          const maxI = Number(Math.max(Math.max(...vias.map(v => v[1])) / 2, 14).toFixed(4));
          if (!(Math.abs(minR - 25) < 0.05 && Math.abs(maxR - 25) < 0.05 && Math.abs(minI - 14) < 0.05 && Math.abs(maxI - 14) < 0.05)) {
            const cnt = new Map();
            let bestK = '', bestC = -1;
            for (const v of vias) {
              const k = `${v[0]}|${v[1]}`;
              const c = (cnt.get(k) || 0) + 1;
              cnt.set(k, c);
              if (c > bestC) { bestC = c; bestK = k; }
            }
            const [modeOd, modeHd] = bestK.split('|').map(Number);
            rc.minRadius = minR; rc.defRadius = Number((modeOd / 2).toFixed(4)); rc.maxRadius = maxR;
            rc.minInner = minI; rc.defInner = Number((modeHd / 2).toFixed(4)); rc.maxInner = maxI;
            lines[viaRuleIdx] = rh + '||' + JSON.stringify(robj) + tail;
            c2 = true;
          }
        }
      } catch {}
    }
    if (c2) fs.writeFileSync(fp, lines.join('\n'));
  }
}
NODEEPRJ
  fi
}

reset_eprj3_cbb_flag() {
  local eprj3_dir="$1"
  local eprj3_file
  eprj3_file="$(find "$eprj3_dir" -maxdepth 1 -type f -iname '*.eprj3' | head -n 1)"
  [ -z "$eprj3_file" ] && return 0
  if [ "$JSON_TOOL" = "python3" ]; then
    python3 -c '
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
if d.get("cbb_project") in (1, True):
    d["cbb_project"] = 0
    json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
' "$eprj3_file" 2>/dev/null || true
  elif [ "$JSON_TOOL" = "node" ]; then
    node -e '
const fs = require("fs");
const p = process.argv[1];
const d = JSON.parse(fs.readFileSync(p, "utf8"));
if (d.cbb_project === 1 || d.cbb_project === true) {
  d.cbb_project = 0;
  fs.writeFileSync(p, JSON.stringify(d, null, 2));
}
' "$eprj3_file" 2>/dev/null || true
  fi
}

patch_epro2_and_cbb() {
  # Usage: patch_epro2_and_cbb <src_epro2> <norm_out_or_empty> <cbb_out_or_empty> [repairs_json_out]
  local src_epro2="$1"
  local norm_out="$2"
  local cbb_out="$3"
  local rep_out="${4:-}"
  local tmp_work
  tmp_work="$(mktemp -d)"
  unzip -qo "$src_epro2" -d "$tmp_work"

  local default_rep='{"board_bound":0,"via_rule_synced":false,"via_rule_summary":"","footprints_linked":0,"footprints_total":0,"devices_cloned":0}'
  [ -n "$rep_out" ] && printf '%s' "$default_rep" > "$rep_out"

  local epru_file
  epru_file="$(find "$tmp_work" -maxdepth 2 -type f -iname '*.epru' | head -n 1)"
  if [ -n "$epru_file" ]; then
    if [ "$JSON_TOOL" = "python3" ]; then
      python3 - "$epru_file" "$SYNC_VIA_RULES" "$LINK_FOOTPRINTS" "${rep_out:-}" <<'PYEPRU'
import hashlib, json, sys
from collections import Counter

epru_path, sync_via_s, link_fp_s, rep_out = sys.argv[1:5]
sync_via = (sync_via_s == 'true')
link_fp = (link_fp_s == 'true')

lines = open(epru_path, encoding='utf-8', errors='replace').read().splitlines()
changed = False
board_uuid = None
bound_count = 0

cur_doc = None
pcb_dev_fp = {}
pcb_comps = {}
sch_devs_empty = {}
sch_comps = {}
pcb_meta_bind = []
board_uuids = []
sch_uuids = []
sch_page_metas = []
pcb_doc_count = 0
vias = []
via_rule_idx = -1

for i, line in enumerate(lines):
    if '||' not in line or len(line) < 15:
        continue
    hp = line[:90]
    if '"type":"DOCHEAD"' in hp:
        try:
            b = json.loads(line.split('||', 1)[1].rstrip('|'))
            dt = b.get('docType') or ''
            du = b.get('uuid') or ''
            cur_doc = (dt, du, i)
            if dt == 'BOARD' and du:
                if not board_uuid:
                    board_uuid = du
                if du not in board_uuids:
                    board_uuids.append(du)
            elif dt == 'SCH' and du:
                if du not in sch_uuids:
                    sch_uuids.append(du)
            elif dt == 'PCB':
                pcb_doc_count += 1
        except Exception:
            cur_doc = None
        continue
    if not cur_doc:
        continue
    dt, du, dhi = cur_doc
    if dt == 'SCH_PAGE' and '"type":"META"' in hp:
        sch_page_metas.append(i)
        continue
    if dt == 'PCB' and '"type":"META"' in hp and '"board":""' in line:
        pcb_meta_bind.append(i)
        continue
    if dt == 'PCB' and sync_via:
        if '"type":"VIA"' in hp:
            try:
                b = json.loads(line.split('||', 1)[1].rstrip('|'))
                od = float(b.get('viaDiameter', 0) or 0)
                hd = float(b.get('holeDiameter', 0) or 0)
                if od > 0 and hd > 0:
                    vias.append((round(od, 4), round(hd, 4)))
            except Exception:
                pass
            continue
        elif via_rule_idx < 0 and '"type":"RULE"' in hp and 'RADIUS' in line and '"DEFAULT"' in line:
            via_rule_idx = i
            continue
    if not link_fp:
        continue
    if dt == 'DEVICE' and '"type":"META"' in hp:
        try:
            b = json.loads(line.split('||', 1)[1].rstrip('|'))
            attrs = b.get('attributes') or {}
            fpv = str(attrs.get('Footprint') or '').strip()
            if fpv:
                pcb_dev_fp[du] = fpv
            else:
                sch_devs_empty[du] = (dhi, i)
        except Exception:
            pass
    elif dt == 'PCB':
        if '"type":"COMPONENT"' in hp:
            try:
                hs, bs = line.split('||', 1)
                h = json.loads(hs)
                b = json.loads(bs.rstrip('|'))
                cid = h.get('id')
                attrs = b.get('attrs') or {}
                if cid:
                    pcb_comps[(du, cid)] = {'des': attrs.get('Designator'), 'uid': attrs.get('Unique ID'), 'dev': attrs.get('Device')}
            except Exception:
                pass
        elif '"type":"ATTR"' in hp and ('"Designator"' in line or '"Unique ID"' in line or '"Device"' in line):
            try:
                b = json.loads(line.split('||', 1)[1].rstrip('|'))
                pkey = (du, b.get('parentId'))
                if pkey in pcb_comps:
                    k = b.get('key')
                    if k == 'Designator': pcb_comps[pkey]['des'] = b.get('value')
                    elif k == 'Unique ID': pcb_comps[pkey]['uid'] = b.get('value')
                    elif k == 'Device': pcb_comps[pkey]['dev'] = b.get('value')
            except Exception:
                pass
    elif dt == 'SCH_PAGE':
        if '"type":"COMPONENT"' in hp:
            try:
                hs, bs = line.split('||', 1)
                h = json.loads(hs)
                b = json.loads(bs.rstrip('|'))
                cid = h.get('id')
                attrs = b.get('attrs') or {}
                if cid:
                    sch_comps[(du, cid)] = {'des': attrs.get('Designator'), 'uid': attrs.get('Unique ID'), 'dev': attrs.get('Device'), 'dev_attr_idx': -1}
            except Exception:
                pass
        elif '"type":"ATTR"' in hp and ('"Designator"' in line or '"Unique ID"' in line or '"Device"' in line):
            try:
                b = json.loads(line.split('||', 1)[1].rstrip('|'))
                pkey = (du, b.get('parentId'))
                if pkey in sch_comps:
                    k = b.get('key')
                    if k == 'Designator': sch_comps[pkey]['des'] = b.get('value')
                    elif k == 'Unique ID': sch_comps[pkey]['uid'] = b.get('value')
                    elif k == 'Device':
                        sch_comps[pkey]['dev'] = b.get('value')
                        sch_comps[pkey]['dev_attr_idx'] = i
            except Exception:
                pass

# Repair 1: Board binding
if board_uuid and pcb_meta_bind:
    for mi in pcb_meta_bind:
        lines[mi] = lines[mi].replace('"board":""', f'"board":"{board_uuid}"')
        bound_count += 1
        changed = True

# Repair 1b: Consolidate multi-sheet SCH imports into one unified SCH (single-PCB projects)
drop_doc_uuids = set()
if pcb_doc_count <= 1 and len(sch_uuids) > 1:
    primary_sch = sch_uuids[0]
    drop_doc_uuids.update(sch_uuids[1:])
    drop_doc_uuids.update(board_uuids[1:])
    for page_order, pmi in enumerate(sch_page_metas, 1):
        ph, pb = lines[pmi].split('||', 1)
        ptail = '|' if pb.endswith('|') else ''
        try:
            pobj = json.loads(pb.rstrip('|'))
            if pobj.get('schematic') in drop_doc_uuids:
                pobj['schematic'] = primary_sch
                pobj['zIndex'] = page_order
                lines[pmi] = ph + '||' + json.dumps(pobj, ensure_ascii=False, separators=(',', ':')) + ptail
                changed = True
        except Exception:
            pass

# Repair 2: AD untouched factory default RoutingVias (50/28 mil locked)
via_synced = False
via_summary = ''
if sync_via and via_rule_idx >= 0 and vias:
    rl = lines[via_rule_idx]
    rh, rb = rl.split('||', 1)
    tail = '|' if rb.endswith('|') else ''
    try:
        robj = json.loads(rb.rstrip('|'))
        rc = robj.get('ruleContext') or {}
        if (robj.get('ruleState') == 'DEFAULT' and
            abs(float(rc.get('minRadius', 0)) - 25.0) < 0.05 and
            abs(float(rc.get('defRadius', 0)) - 25.0) < 0.05 and
            abs(float(rc.get('maxRadius', 0)) - 25.0) < 0.05 and
            abs(float(rc.get('minInner', 0)) - 14.0) < 0.05 and
            abs(float(rc.get('defInner', 0)) - 14.0) < 0.05 and
            abs(float(rc.get('maxInner', 0)) - 14.0) < 0.05):
            min_r = round(min(min(v[0] for v in vias) / 2.0, 25.0), 4)
            max_r = round(max(max(v[0] for v in vias) / 2.0, 25.0), 4)
            min_i = round(min(min(v[1] for v in vias) / 2.0, 14.0), 4)
            max_i = round(max(max(v[1] for v in vias) / 2.0, 14.0), 4)
            if not (abs(min_r - 25.0) < 0.05 and abs(max_r - 25.0) < 0.05 and abs(min_i - 14.0) < 0.05 and abs(max_i - 14.0) < 0.05):
                mode_od, mode_hd = Counter(vias).most_common(1)[0][0]
                rc['minRadius'] = min_r
                rc['defRadius'] = round(mode_od / 2.0, 4)
                rc['maxRadius'] = max_r
                rc['minInner'] = min_i
                rc['defInner'] = round(mode_hd / 2.0, 4)
                rc['maxInner'] = max_i
                lines[via_rule_idx] = rh + '||' + json.dumps(robj, ensure_ascii=False, separators=(',', ':')) + tail
                via_synced = True
                via_summary = f"OD {round(min_r*2,2):g}..{round(max_r*2,2):g} / HD {round(min_i*2,2):g}..{round(max_i*2,2):g} mil (def {round(mode_od,2):g}/{round(mode_hd,2):g})"
                changed = True
    except Exception:
        pass

# Repair 3: SCH -> PCB footprint linking
fp_linked = 0
fp_total = 0
dev_cloned = 0
if link_fp and pcb_comps and sch_devs_empty:
    pair_fps, uid_fps, des_fps = {}, {}, {}
    for c in pcb_comps.values():
        fp = pcb_dev_fp.get(c.get('dev'))
        if not fp:
            continue
        u, d = c.get('uid'), c.get('des')
        if u and d: pair_fps.setdefault((u, d), set()).add(fp)
        if u: uid_fps.setdefault(u, set()).add(fp)
        if d: des_fps.setdefault(d, set()).add(fp)

    dev_to_fps = {}
    comp_to_fp = {}
    for cid, c in sch_comps.items():
        if not c.get('des') or c.get('dev') not in sch_devs_empty:
            continue
        fp_total += 1
        u, d = c.get('uid'), c.get('des')
        fp = None
        if u and d and len(pair_fps.get((u, d), ())) == 1:
            fp = next(iter(pair_fps[(u, d)]))
        elif u and len(uid_fps.get(u, ())) == 1:
            fp = next(iter(uid_fps[u]))
        elif d and len(des_fps.get(d, ())) == 1:
            fp = next(iter(des_fps[d]))
        if fp:
            fp_linked += 1
            comp_to_fp[cid] = fp
            dev_to_fps.setdefault(c['dev'], set()).add(fp)

    if fp_linked > 0:
        cloned_map = {}
        extra_ins = []
        for sdev, fps in dev_to_fps.items():
            fps_sorted = sorted(fps)
            primary_fp = fps_sorted[0]
            dhi, mi = sch_devs_empty[sdev]
            mh, mb = lines[mi].split('||', 1)
            mtail = '|' if mb.endswith('|') else ''
            mobj = json.loads(mb.rstrip('|'))
            mobj.setdefault('attributes', {})['Footprint'] = primary_fp
            lines[mi] = mh + '||' + json.dumps(mobj, ensure_ascii=False, separators=(',', ':')) + mtail
            cloned_map[(sdev, primary_fp)] = sdev
            changed = True

            if len(fps_sorted) > 1:
                dhh, dhb = lines[dhi].split('||', 1)
                dhtail = '|' if dhb.endswith('|') else ''
                for extra_fp in fps_sorted[1:]:
                    new_uuid = hashlib.sha256(f'{sdev}:{extra_fp}'.encode('utf-8')).hexdigest()[:16]
                    cloned_map[(sdev, extra_fp)] = new_uuid
                    dh2 = json.loads(dhb.rstrip('|'))
                    dh2['uuid'] = new_uuid
                    new_dh = dhh + '||' + json.dumps(dh2, ensure_ascii=False, separators=(',', ':')) + dhtail
                    m2 = json.loads(mb.rstrip('|'))
                    m2['title'] = (m2.get('title') or 'dev') + '_' + extra_fp[:4]
                    m2.setdefault('attributes', {})['Footprint'] = extra_fp
                    new_meta = mh + '||' + json.dumps(m2, ensure_ascii=False, separators=(',', ':')) + mtail
                    extra_ins.append((mi, new_dh, new_meta))
                    dev_cloned += 1

        for cid, fp in comp_to_fp.items():
            sc = sch_comps[cid]
            tdev = cloned_map.get((sc['dev'], fp))
            ai = sc.get('dev_attr_idx', -1)
            if tdev and tdev != sc['dev'] and ai >= 0:
                ah, ab = lines[ai].split('||', 1)
                atail = '|' if ab.endswith('|') else ''
                aobj = json.loads(ab.rstrip('|'))
                aobj['value'] = tdev
                lines[ai] = ah + '||' + json.dumps(aobj, ensure_ascii=False, separators=(',', ':')) + atail

        for ins_after, dh_l, m_l in sorted(extra_ins, key=lambda x: x[0], reverse=True):
            lines.insert(ins_after + 1, m_l)
            lines.insert(ins_after + 1, dh_l)

if drop_doc_uuids:
    filtered = []
    skipping = False
    for fl in lines:
        if len(fl) >= 15 and '"type":"DOCHEAD"' in fl[:90] and '||' in fl:
            skipping = False
            try:
                db = json.loads(fl.split('||', 1)[1].rstrip('|'))
                if db.get('docType') in ('BOARD', 'SCH') and db.get('uuid') in drop_doc_uuids:
                    skipping = True
            except Exception:
                pass
        if not skipping:
            filtered.append(fl)
    lines = filtered
    changed = True

if changed:
    open(epru_path, 'w', encoding='utf-8').write('\n'.join(lines))

if rep_out:
    rep = {
        'board_bound': bound_count,
        'via_rule_synced': via_synced,
        'via_rule_summary': via_summary,
        'footprints_linked': fp_linked,
        'footprints_total': fp_total,
        'devices_cloned': dev_cloned,
    }
    open(rep_out, 'w', encoding='utf-8').write(json.dumps(rep, ensure_ascii=False))
PYEPRU
    elif [ "$JSON_TOOL" = "node" ]; then
      node - "$epru_file" "$SYNC_VIA_RULES" "$LINK_FOOTPRINTS" "${rep_out:-}" <<'NODEEPRU'
const fs = require('fs');
const crypto = require('crypto');
const [epruPath, syncViaS, linkFpS, repOut] = process.argv.slice(2);
const syncVia = syncViaS === 'true';
const linkFp = linkFpS === 'true';

const lines = fs.readFileSync(epruPath, 'utf8').split(/\r?\n/);
let changed = false, boardUuid = null, boundCount = 0;
let curDoc = null;
const pcbDevFp = new Map(), pcbComps = new Map(), schDevsEmpty = new Map(), schComps = new Map();
const pcbMetaBind = [], boardUuids = [], schUuids = [], schPageMetas = [], vias = [];
let viaRuleIdx = -1, pcbDocCount = 0;

for (let i = 0; i < lines.length; i++) {
  const line = lines[i];
  if (line.length < 15 || !line.includes('||')) continue;
  const hp = line.slice(0, 90);
  const sep = line.indexOf('||');
  if (hp.includes('"type":"DOCHEAD"')) {
    try {
      const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
      curDoc = [b.docType || '', b.uuid || '', i];
      if (curDoc[0] === 'BOARD' && curDoc[1]) {
        if (!boardUuid) boardUuid = curDoc[1];
        if (!boardUuids.includes(curDoc[1])) boardUuids.push(curDoc[1]);
      } else if (curDoc[0] === 'SCH' && curDoc[1]) {
        if (!schUuids.includes(curDoc[1])) schUuids.push(curDoc[1]);
      } else if (curDoc[0] === 'PCB') {
        pcbDocCount++;
      }
    } catch { curDoc = null; }
    continue;
  }
  if (!curDoc) continue;
  const [dt, du, dhi] = curDoc;
  if (dt === 'SCH_PAGE' && hp.includes('"type":"META"')) { schPageMetas.push(i); continue; }
  if (dt === 'PCB' && hp.includes('"type":"META"') && line.includes('"board":""')) { pcbMetaBind.push(i); continue; }
  if (dt === 'PCB' && syncVia) {
    if (hp.includes('"type":"VIA"')) {
      try {
        const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
        const od = Number(b.viaDiameter || 0), hd = Number(b.holeDiameter || 0);
        if (od > 0 && hd > 0) vias.push([Number(od.toFixed(4)), Number(hd.toFixed(4))]);
      } catch {}
      continue;
    } else if (viaRuleIdx < 0 && hp.includes('"type":"RULE"') && line.includes('RADIUS') && line.includes('"DEFAULT"')) {
      viaRuleIdx = i; continue;
    }
  }
  if (!linkFp) continue;
  if (dt === 'DEVICE' && hp.includes('"type":"META"')) {
    try {
      const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
      const fpv = String((b.attributes && b.attributes.Footprint) || '').trim();
      if (fpv) pcbDevFp.set(du, fpv); else schDevsEmpty.set(du, [dhi, i]);
    } catch {}
  } else if (dt === 'PCB') {
    if (hp.includes('"type":"COMPONENT"')) {
      try {
        const h = JSON.parse(line.slice(0, sep));
        const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
        const a = b.attrs || {};
        if (h.id) pcbComps.set(`${du}|${h.id}`, { des: a.Designator, uid: a['Unique ID'], dev: a.Device });
      } catch {}
    } else if (hp.includes('"type":"ATTR"') && (line.includes('"Designator"') || line.includes('"Unique ID"') || line.includes('"Device"'))) {
      try {
        const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
        const c = pcbComps.get(`${du}|${b.parentId}`);
        if (c) {
          if (b.key === 'Designator') c.des = b.value;
          else if (b.key === 'Unique ID') c.uid = b.value;
          else if (b.key === 'Device') c.dev = b.value;
        }
      } catch {}
    }
  } else if (dt === 'SCH_PAGE') {
    if (hp.includes('"type":"COMPONENT"')) {
      try {
        const h = JSON.parse(line.slice(0, sep));
        const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
        const a = b.attrs || {};
        if (h.id) schComps.set(`${du}|${h.id}`, { des: a.Designator, uid: a['Unique ID'], dev: a.Device, devAttrIdx: -1 });
      } catch {}
    } else if (hp.includes('"type":"ATTR"') && (line.includes('"Designator"') || line.includes('"Unique ID"') || line.includes('"Device"'))) {
      try {
        const b = JSON.parse(line.slice(sep + 2).replace(/\|$/, ''));
        const c = schComps.get(`${du}|${b.parentId}`);
        if (c) {
          if (b.key === 'Designator') c.des = b.value;
          else if (b.key === 'Unique ID') c.uid = b.value;
          else if (b.key === 'Device') { c.dev = b.value; c.devAttrIdx = i; }
        }
      } catch {}
    }
  }
}

if (boardUuid && pcbMetaBind.length > 0) {
  for (const mi of pcbMetaBind) { lines[mi] = lines[mi].replace('"board":""', `"board":"${boardUuid}"`); boundCount++; changed = true; }
}

const dropDocUuids = new Set();
if (pcbDocCount <= 1 && schUuids.length > 1) {
  const primarySch = schUuids[0];
  for (let si = 1; si < schUuids.length; si++) dropDocUuids.add(schUuids[si]);
  for (let bi = 1; bi < boardUuids.length; bi++) dropDocUuids.add(boardUuids[bi]);
  let pageOrder = 0;
  for (const pmi of schPageMetas) {
    pageOrder++;
    const pLine = lines[pmi], pSep = pLine.indexOf('||');
    const ph = pLine.slice(0, pSep), pb = pLine.slice(pSep + 2);
    const pTail = pb.endsWith('|') ? '|' : '';
    try {
      const pObj = JSON.parse(pb.replace(/\|$/, ''));
      if (dropDocUuids.has(pObj.schematic)) {
        pObj.schematic = primarySch; pObj.zIndex = pageOrder;
        lines[pmi] = ph + '||' + JSON.stringify(pObj) + pTail;
        changed = true;
      }
    } catch {}
  }
}

let viaSynced = false, viaSummary = '';
if (syncVia && viaRuleIdx >= 0 && vias.length > 0) {
  const rl = lines[viaRuleIdx];
  const sep = rl.indexOf('||');
  const rh = rl.slice(0, sep), rb = rl.slice(sep + 2);
  const tail = rb.endsWith('|') ? '|' : '';
  try {
    const robj = JSON.parse(rb.replace(/\|$/, ''));
    const rc = robj.ruleContext || {};
    if (robj.ruleState === 'DEFAULT' &&
        Math.abs(Number(rc.minRadius || 0) - 25) < 0.05 && Math.abs(Number(rc.defRadius || 0) - 25) < 0.05 && Math.abs(Number(rc.maxRadius || 0) - 25) < 0.05 &&
        Math.abs(Number(rc.minInner || 0) - 14) < 0.05 && Math.abs(Number(rc.defInner || 0) - 14) < 0.05 && Math.abs(Number(rc.maxInner || 0) - 14) < 0.05) {
      const minR = Number(Math.min(Math.min(...vias.map(v => v[0])) / 2, 25).toFixed(4));
      const maxR = Number(Math.max(Math.max(...vias.map(v => v[0])) / 2, 25).toFixed(4));
      const minI = Number(Math.min(Math.min(...vias.map(v => v[1])) / 2, 14).toFixed(4));
      const maxI = Number(Math.max(Math.max(...vias.map(v => v[1])) / 2, 14).toFixed(4));
      if (!(Math.abs(minR - 25) < 0.05 && Math.abs(maxR - 25) < 0.05 && Math.abs(minI - 14) < 0.05 && Math.abs(maxI - 14) < 0.05)) {
        const cnt = new Map();
        let bestK = '', bestC = -1;
        for (const v of vias) {
          const k = `${v[0]}|${v[1]}`;
          const c = (cnt.get(k) || 0) + 1;
          cnt.set(k, c);
          if (c > bestC) { bestC = c; bestK = k; }
        }
        const [modeOd, modeHd] = bestK.split('|').map(Number);
        rc.minRadius = minR; rc.defRadius = Number((modeOd / 2).toFixed(4)); rc.maxRadius = maxR;
        rc.minInner = minI; rc.defInner = Number((modeHd / 2).toFixed(4)); rc.maxInner = maxI;
        lines[viaRuleIdx] = rh + '||' + JSON.stringify(robj) + tail;
        viaSynced = true;
        viaSummary = `OD ${Number((minR*2).toFixed(2))}..${Number((maxR*2).toFixed(2))} / HD ${Number((minI*2).toFixed(2))}..${Number((maxI*2).toFixed(2))} mil (def ${Number(modeOd.toFixed(2))}/${Number(modeHd.toFixed(2))})`;
        changed = true;
      }
    }
  } catch {}
}

let fpLinked = 0, fpTotal = 0, devCloned = 0;
if (linkFp && pcbComps.size > 0 && schDevsEmpty.size > 0) {
  const addSet = (m, k, v) => { if (!m.has(k)) m.set(k, new Set()); m.get(k).add(v); };
  const pairFps = new Map(), uidFps = new Map(), desFps = new Map();
  for (const c of pcbComps.values()) {
    const fp = pcbDevFp.get(c.dev);
    if (!fp) continue;
    if (c.uid && c.des) addSet(pairFps, `${c.uid}\t${c.des}`, fp);
    if (c.uid) addSet(uidFps, c.uid, fp);
    if (c.des) addSet(desFps, c.des, fp);
  }
  const devToFps = new Map(), compToFp = new Map();
  for (const [cid, c] of schComps.entries()) {
    if (!c.des || !schDevsEmpty.has(c.dev)) continue;
    fpTotal++;
    let fp = null;
    const ps = (c.uid && c.des) ? pairFps.get(`${c.uid}\t${c.des}`) : null;
    if (ps && ps.size === 1) fp = [...ps][0];
    else if (c.uid && uidFps.get(c.uid) && uidFps.get(c.uid).size === 1) fp = [...uidFps.get(c.uid)][0];
    else if (c.des && desFps.get(c.des) && desFps.get(c.des).size === 1) fp = [...desFps.get(c.des)][0];
    if (fp) { fpLinked++; compToFp.set(cid, fp); addSet(devToFps, c.dev, fp); }
  }
  if (fpLinked > 0) {
    const clonedMap = new Map(), extraIns = [];
    for (const [sdev, fps] of devToFps.entries()) {
      const sorted = [...fps].sort();
      const [dhi, mi] = schDevsEmpty.get(sdev);
      const mSep = lines[mi].indexOf('||');
      const mh = lines[mi].slice(0, mSep), mb = lines[mi].slice(mSep + 2);
      const mTail = mb.endsWith('|') ? '|' : '';
      const mObj = JSON.parse(mb.replace(/\|$/, ''));
      mObj.attributes = mObj.attributes || {};
      mObj.attributes.Footprint = sorted[0];
      lines[mi] = mh + '||' + JSON.stringify(mObj) + mTail;
      clonedMap.set(`${sdev}:${sorted[0]}`, sdev);
      changed = true;
      if (sorted.length > 1) {
        const dSep = lines[dhi].indexOf('||');
        const dhh = lines[dhi].slice(0, dSep), dhb = lines[dhi].slice(dSep + 2);
        const dhTail = dhb.endsWith('|') ? '|' : '';
        for (let fi = 1; fi < sorted.length; fi++) {
          const efp = sorted[fi];
          const nu = crypto.createHash('sha256').update(`${sdev}:${efp}`).digest('hex').slice(0, 16);
          clonedMap.set(`${sdev}:${efp}`, nu);
          const dh2 = JSON.parse(dhb.replace(/\|$/, '')); dh2.uuid = nu;
          const m2 = JSON.parse(mb.replace(/\|$/, ''));
          m2.title = `${m2.title || 'dev'}_${efp.slice(0, 4)}`;
          m2.attributes = m2.attributes || {}; m2.attributes.Footprint = efp;
          extraIns.push([mi, dhh + '||' + JSON.stringify(dh2) + dhTail, mh + '||' + JSON.stringify(m2) + mTail]);
          devCloned++;
        }
      }
    }
    for (const [cid, fp] of compToFp.entries()) {
      const sc = schComps.get(cid);
      const tdev = clonedMap.get(`${sc.dev}:${fp}`);
      if (tdev && tdev !== sc.dev && sc.devAttrIdx >= 0) {
        const ai = sc.devAttrIdx, aSep = lines[ai].indexOf('||');
        const ah = lines[ai].slice(0, aSep), ab = lines[ai].slice(aSep + 2);
        const aTail = ab.endsWith('|') ? '|' : '';
        const aObj = JSON.parse(ab.replace(/\|$/, ''));
        aObj.value = tdev;
        lines[ai] = ah + '||' + JSON.stringify(aObj) + aTail;
      }
    }
    extraIns.sort((a, b) => b[0] - a[0]);
    for (const [insAfter, dhL, mL] of extraIns) {
      lines.splice(insAfter + 1, 0, dhL, mL);
    }
  }
}

let outLines = lines;
if (dropDocUuids.size > 0) {
  outLines = [];
  let skipping = false;
  for (const fl of lines) {
    if (fl.length >= 15 && fl.slice(0, 90).includes('"type":"DOCHEAD"') && fl.includes('||')) {
      skipping = false;
      try {
        const db = JSON.parse(fl.slice(fl.indexOf('||') + 2).replace(/\|$/, ''));
        if ((db.docType === 'BOARD' || db.docType === 'SCH') && dropDocUuids.has(db.uuid)) skipping = true;
      } catch {}
    }
    if (!skipping) outLines.push(fl);
  }
  changed = true;
}

if (changed) fs.writeFileSync(epruPath, outLines.join('\n'));
if (repOut) {
  fs.writeFileSync(repOut, JSON.stringify({
    board_bound: boundCount, via_rule_synced: viaSynced, via_rule_summary: viaSummary,
    footprints_linked: fpLinked, footprints_total: fpTotal, devices_cloned: devCloned,
  }));
}
NODEEPRU
    else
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
    'via_rules_synced': sum(1 for r in results if (r.get('repairs') or {}).get('via_rule_synced') is True),
    'footprints_linked': sum(int((r.get('repairs') or {}).get('footprints_linked') or 0) for r in results),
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
    f"- **Summary**: Total **{summary['total']}** | Full Success **{summary['success_full']}** | Partial **{summary['partial']}** | Cadence Binary Blocked **{summary['blocked_cadence']}** | Failed **{summary['failed']}** | CBB Verified **{summary['cbb_verified']}** | AD Via Rules Synced **{summary['via_rules_synced']}** | SCH→PCB Footprints Linked **{summary['footprints_linked']}**",
    f"- **Elapsed**: {elapsed} s",
    '',
    '| # | Group | Project ID | Format | Status | Board (SCH/PCB) | CBB | DRC (SCH/PCB) | Note |',
    '| :---: | :---: | :--- | :---: | :---: | :---: | :---: | :---: | :--- |',
]
for idx, r in enumerate(results, 1):
    rb = r.get('reimport_board')
    if rb:
        sp = int(rb.get('schPages') or 0)
        sf = (f"{sp}p" if sp > 1 else 'Y') if rb.get('hasSchematic') else 'N'
        btxt = f"SCH:{sf} / PCB:{'Y' if rb.get('hasPcb') else 'N'}"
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

drc_md = []
for r in results:
    drc = r.get('drc') or {}
    segs = []
    if (drc.get('sch') or {}).get('ok'):
        tr = (drc['sch']['value'] or {}).get('topRules') or []
        if tr:
            segs.append('SCH: ' + ', '.join(f"{x.get('rule')} ({x.get('count')})" for x in tr))
    if (drc.get('pcb') or {}).get('ok'):
        pv = drc['pcb']['value'] or {}
        tb = pv.get('topBreakdown') or []
        if tb:
            segs.append('PCB: ' + ', '.join(f"{x.get('category')} ({x.get('count')})" for x in tb))
        else:
            tg = [g for g in (pv.get('topGroups') or []) if (g.get('count') or 0) > 0]
            if tg:
                segs.append('PCB groups: ' + ', '.join(f"{g.get('name')} ({g.get('count')})" for g in tg))
    if segs:
        drc_md.append(f"- **`{r.get('category','')}/{r.get('short_id','')}`** — {' | '.join(segs)}")
if drc_md:
    md.extend(['', '## DRC Breakdown', ''] + drc_md)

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
        sp = int(rb.get('schPages') or 0)
        sp_tag = f'({sp}p)' if sp > 1 else ''
        pills.append(f'<span class="pill">SCH{"&#10003;" + sp_tag if rb.get("hasSchematic") else "&#10007;"} PCB{"&#10003;" if rb.get("hasPcb") else "&#10007;"}</span>')
    if r.get('cbb_verified'):
        pills.append('<span class="pill pill-cbb">CBB verified</span>')
    rep = r.get('repairs') or {}
    if rep.get('via_rule_synced'):
        pills.append('<span class="pill pill-cbb">Via rule synced</span>')
    if rep.get('footprints_linked'):
        pills.append(f'<span class="pill pill-cbb">FP linked {rep.get("footprints_linked",0)}/{rep.get("footprints_total",0)}</span>')
    drc = r.get('drc') or {}
    detail_items = []
    if (drc.get('sch') or {}).get('ok'):
        sv = drc['sch']['value']
        se = sv.get('fatal', 0) + sv.get('errors', 0)
        pcls = 'pill pill-cbb' if se == 0 else 'pill pill-warn'
        pills.append(f'<span class="{pcls}">SCH DRC: {se}E/{sv.get("warnings",0)}W</span>')
        for tr in (sv.get('topRules') or []):
            detail_items.append(f'<li><span class="dt-tag">SCH</span> {html.escape(str(tr.get("rule","")))} <b>&times;{tr.get("count",0)}</b></li>')
    if (drc.get('pcb') or {}).get('ok'):
        pv = drc['pcb']['value']
        pc = pv.get('totalCount', 0)
        pcls = 'pill pill-cbb' if pc == 0 else 'pill pill-warn'
        pills.append(f'<span class="{pcls}">PCB DRC: {pc}</span>')
        tb = pv.get('topBreakdown') or []
        if tb:
            for item in tb:
                detail_items.append(f'<li><span class="dt-tag">PCB</span> {html.escape(str(item.get("category","")))} <b>&times;{item.get("count",0)}</b></li>')
        else:
            for g in (pv.get('topGroups') or []):
                if (g.get('count') or 0) > 0:
                    detail_items.append(f'<li><span class="dt-tag">PCB</span> {html.escape(str(g.get("name","")))} <b>&times;{g.get("count",0)}</b></li>')
    drc_box = f'<details class="drc-box"><summary>DRC Breakdown ({len(detail_items)})</summary><ul>{"".join(detail_items)}</ul></details>' if detail_items else ''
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
        + drc_box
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
  .drc-box {{ background:#0f172a; border:1px solid var(--border); border-radius:8px; padding:6px 10px; font-size:12px; }}
  .drc-box summary {{ cursor:pointer; color:#93c5fd; font-weight:600; user-select:none; }}
  .drc-box ul {{ margin:6px 0 2px; padding-left:16px; color:#cbd5e1; line-height:1.5; }}
  .dt-tag {{ display:inline-block; font-size:10px; padding:1px 5px; border-radius:4px; background:#1e293b; color:#94a3b8; margin-right:4px; }}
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
  via_rules_synced: results.filter(r => r.repairs && r.repairs.via_rule_synced === true).length,
  footprints_linked: results.reduce((acc, r) => acc + Number((r.repairs && r.repairs.footprints_linked) || 0), 0),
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
  `- **Summary**: Total **${summary.total}** | Full Success **${summary.success_full}** | Partial **${summary.partial}** | Cadence Binary Blocked **${summary.blocked_cadence}** | Failed **${summary.failed}** | CBB Verified **${summary.cbb_verified}** | AD Via Rules Synced **${summary.via_rules_synced}** | SCH→PCB Footprints Linked **${summary.footprints_linked}**`,
  `- **Elapsed**: ${elapsed} s`, '',
  '| # | Group | Project ID | Format | Status | Board (SCH/PCB) | CBB | DRC (SCH/PCB) | Note |',
  '| :---: | :---: | :--- | :---: | :---: | :---: | :---: | :---: | :--- |',
];
results.forEach((r, i) => {
  const rb = r.reimport_board;
  const sp = rb ? Number(rb.schPages || 0) : 0;
  const sf = rb ? (rb.hasSchematic ? (sp > 1 ? `${sp}p` : 'Y') : 'N') : '';
  const btxt = rb ? `SCH:${sf} / PCB:${rb.hasPcb?'Y':'N'}` : (r.status === 'SUCCESS' ? 'Bound' : '-');
  const dparts = [];
  if (r.drc && r.drc.sch && r.drc.sch.ok) dparts.push(`S:${(r.drc.sch.value.fatal||0)+(r.drc.sch.value.errors||0)}E/${r.drc.sch.value.warnings||0}W`);
  if (r.drc && r.drc.pcb && r.drc.pcb.ok) dparts.push(`P:${r.drc.pcb.value.totalCount||0}`);
  md.push(`| ${i+1} | \`${r.category}\` | \`${r.short_id}\` | ${r.eda_format} | ${r.status} | ${btxt} | ${r.cbb_verified?'true':'-'} | ${dparts.join(' ')||'-'} | ${r.note||''} |`);
});
const drcMd = [];
for (const r of results) {
  const drc = r.drc || {};
  const segs = [];
  if (drc.sch && drc.sch.ok && Array.isArray(drc.sch.value.topRules) && drc.sch.value.topRules.length > 0) {
    segs.push('SCH: ' + drc.sch.value.topRules.map(x => `${x.rule} (${x.count})`).join(', '));
  }
  if (drc.pcb && drc.pcb.ok) {
    const pv = drc.pcb.value || {};
    if (Array.isArray(pv.topBreakdown) && pv.topBreakdown.length > 0) {
      segs.push('PCB: ' + pv.topBreakdown.map(x => `${x.category} (${x.count})`).join(', '));
    } else if (Array.isArray(pv.topGroups)) {
      const nz = pv.topGroups.filter(g => (g.count || 0) > 0);
      if (nz.length > 0) segs.push('PCB groups: ' + nz.map(g => `${g.name} (${g.count})`).join(', '));
    }
  }
  if (segs.length > 0) drcMd.push(`- **\`${r.category}/${r.short_id}\`** — ${segs.join(' | ')}`);
}
if (drcMd.length > 0) md.push('', '## DRC Breakdown', '', ...drcMd);
fs.writeFileSync(path.join(outDir, 'REPORT.md'), md.join('\n') + '\n');

const cards = results.map(r => {
  const st = r.status || 'FAILED';
  const bcls = st === 'SUCCESS' ? 'st-ok' : (st.startsWith('PARTIAL') ? 'st-warn' : (st.startsWith('BLOCKED') ? 'st-block' : 'st-fail'));
  const pills = [`<span class="pill">${esc(r.eda_format)}</span>`];
  const rb = r.reimport_board;
  if (rb) {
    const sp = Number(rb.schPages || 0);
    const spTag = sp > 1 ? `(${sp}p)` : '';
    pills.push(`<span class="pill">SCH${rb.hasSchematic ? '&#10003;' + spTag : '&#10007;'} PCB${rb.hasPcb ? '&#10003;' : '&#10007;'}</span>`);
  }
  if (r.cbb_verified) pills.push('<span class="pill pill-cbb">CBB verified</span>');
  const rep = r.repairs || {};
  if (rep.via_rule_synced) pills.push('<span class="pill pill-cbb">Via rule synced</span>');
  if (rep.footprints_linked) pills.push(`<span class="pill pill-cbb">FP linked ${rep.footprints_linked}/${rep.footprints_total||0}</span>`);
  const drc = r.drc || {};
  const dItems = [];
  if (drc.sch && drc.sch.ok) {
    const sv = drc.sch.value;
    const se = (sv.fatal || 0) + (sv.errors || 0);
    pills.push(`<span class="${se === 0 ? 'pill pill-cbb' : 'pill pill-warn'}">SCH DRC: ${se}E/${sv.warnings||0}W</span>`);
    for (const tr of (sv.topRules || [])) dItems.push(`<li><span class="dt-tag">SCH</span> ${esc(tr.rule)} <b>&times;${tr.count}</b></li>`);
  }
  if (drc.pcb && drc.pcb.ok) {
    const pv = drc.pcb.value;
    const pc = pv.totalCount || 0;
    pills.push(`<span class="${pc === 0 ? 'pill pill-cbb' : 'pill pill-warn'}">PCB DRC: ${pc}</span>`);
    if (Array.isArray(pv.topBreakdown) && pv.topBreakdown.length > 0) {
      for (const tb of pv.topBreakdown) dItems.push(`<li><span class="dt-tag">PCB</span> ${esc(tb.category)} <b>&times;${tb.count}</b></li>`);
    } else {
      for (const g of (pv.topGroups || []).filter(x => (x.count || 0) > 0)) dItems.push(`<li><span class="dt-tag">PCB</span> ${esc(g.name)} <b>&times;${g.count}</b></li>`);
    }
  }
  const drcBox = dItems.length > 0 ? `<details class="drc-box"><summary>DRC Breakdown (${dItems.length})</summary><ul>${dItems.join('')}</ul></details>` : '';
  const thumbs = (r.previews && r.previews.length > 0)
    ? '<div class="thumbs">' + r.previews.map(p => `<img src="${esc(p)}" loading="lazy" onclick="openModal(this.src)" alt="${esc(r.short_id)}" />`).join('') + '</div>'
    : '';
  const q = `${r.short_id||''} ${r.category||''} ${r.eda_format||''}`.toLowerCase();
  return `<div class="card" data-status="${esc(st)}" data-q="${esc(q)}"><div class="card-head"><div><span class="cat">${esc(r.category)}</span><h3>${esc(r.short_id)}</h3></div><span class="badge ${bcls}">${esc(st)}</span></div><div class="meta">${pills.join('')}</div>${r.note ? '<p class="note">'+esc(r.note)+'</p>' : ''}${drcBox}${thumbs}</div>`;
}).join('\n');

const dashHtml = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>EDA to EasyEDA Pro Conversion Dashboard</title>
<style>
  :root { --bg:#0f172a; --card:#1e293b; --muted:#94a3b8; --text:#f1f5f9; --border:#334155; --ok:#22c55e; --warn:#f59e0b; --block:#a855f7; --fail:#ef4444; }
  * { box-sizing:border-box; }
  body { margin:0; font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif; background:var(--bg); color:var(--text); padding:24px; }
  header { max-width:1400px; margin:0 auto 20px; }
  h1 { margin:0; font-size:22px; }
  .sub { color:var(--muted); font-size:13px; margin-top:4px; }
  .kpis { max-width:1400px; margin:0 auto 20px; display:grid; grid-template-columns:repeat(auto-fit,minmax(160px,1fr)); gap:12px; }
  .kpi { background:var(--card); border:1px solid var(--border); border-radius:10px; padding:14px 16px; }
  .kpi .num { font-size:26px; font-weight:700; }
  .kpi .lbl { font-size:12px; color:var(--muted); margin-top:4px; }
  .toolbar { max-width:1400px; margin:0 auto 18px; display:flex; flex-wrap:wrap; gap:10px; align-items:center; }
  .toolbar input { background:var(--card); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:8px 12px; min-width:260px; }
  .toolbar button { background:var(--card); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:8px 12px; cursor:pointer; font-size:13px; }
  .toolbar button.active { background:#2563eb; border-color:#2563eb; }
  .toolbar a { margin-left:auto; color:#60a5fa; font-size:13px; text-decoration:none; }
  .grid { max-width:1400px; margin:0 auto; display:grid; grid-template-columns:repeat(auto-fill,minmax(340px,1fr)); gap:14px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:12px; padding:14px; display:flex; flex-direction:column; gap:10px; }
  .card-head { display:flex; justify-content:space-between; align-items:flex-start; gap:8px; }
  .card h3 { margin:2px 0 0; font-size:15px; word-break:break-all; }
  .cat { font-size:11px; color:#60a5fa; text-transform:uppercase; letter-spacing:.05em; }
  .badge { font-size:11px; font-weight:600; padding:3px 8px; border-radius:999px; white-space:nowrap; }
  .st-ok { background:rgba(34,197,94,.18); color:#86efac; }
  .st-warn { background:rgba(245,158,11,.18); color:#fcd34d; }
  .st-block { background:rgba(168,85,247,.18); color:#d8b4fe; }
  .st-fail { background:rgba(239,68,68,.18); color:#fca5a5; }
  .meta { display:flex; flex-wrap:wrap; gap:6px; }
  .pill { font-size:11px; background:#0f172a; border:1px solid var(--border); padding:2px 8px; border-radius:6px; color:#cbd5e1; }
  .pill-cbb { border-color:#22c55e; color:#86efac; }
  .pill-warn { border-color:#f59e0b; color:#fcd34d; }
  .note { margin:0; font-size:12px; color:var(--muted); line-height:1.45; }
  .drc-box { background:#0f172a; border:1px solid var(--border); border-radius:8px; padding:6px 10px; font-size:12px; }
  .drc-box summary { cursor:pointer; color:#93c5fd; font-weight:600; user-select:none; }
  .drc-box ul { margin:6px 0 2px; padding-left:16px; color:#cbd5e1; line-height:1.5; }
  .dt-tag { display:inline-block; font-size:10px; padding:1px 5px; border-radius:4px; background:#1e293b; color:#94a3b8; margin-right:4px; }
  .thumbs { display:grid; grid-template-columns:1fr 1fr; gap:8px; }
  .thumbs img { width:100%; height:130px; object-fit:contain; background:#0b1120; border:1px solid var(--border); border-radius:8px; cursor:zoom-in; }
  #modal { display:none; position:fixed; inset:0; background:rgba(0,0,0,.85); align-items:center; justify-content:center; z-index:999; padding:24px; }
  #modal img { max-width:95vw; max-height:92vh; border-radius:8px; background:#fff; }
</style>
</head>
<body>
<header>
  <h1>EDA &rarr; EasyEDA Pro / CBB Conversion Dashboard</h1>
  <div class="sub">Generated: ${esc(report.generated_at)} &middot; Client: ${esc(dist)} ${esc(ver)} &middot; Elapsed: ${esc(elapsed)}s</div>
</header>
<section class="kpis">
  <div class="kpi"><div class="num">${summary.total}</div><div class="lbl">Total Projects</div></div>
  <div class="kpi"><div class="num" style="color:var(--ok)">${summary.success_full}</div><div class="lbl">Full Success (SCH+PCB)</div></div>
  <div class="kpi"><div class="num" style="color:var(--warn)">${summary.partial}</div><div class="lbl">Partial (SCH/PCB only)</div></div>
  <div class="kpi"><div class="num" style="color:var(--block)">${summary.blocked_cadence}</div><div class="lbl">Cadence Binary</div></div>
  <div class="kpi"><div class="num" style="color:var(--fail)">${summary.failed}</div><div class="lbl">Failed</div></div>
  <div class="kpi"><div class="num" style="color:#38bdf8">${summary.cbb_verified}</div><div class="lbl">CBB Verified</div></div>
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
<main class="grid" id="grid">${cards}</main>
<div id="modal" onclick="this.style.display='none'"><img id="mimg" src="" /></div>
<script>
let cur='ALL';
function setFilter(f,b){cur=f;document.querySelectorAll('.toolbar button').forEach(x=>x.classList.remove('active'));b.classList.add('active');applyFilter();}
function applyFilter(){const q=document.getElementById('q').value.trim().toLowerCase();document.querySelectorAll('.card').forEach(c=>{const st=c.dataset.status||'';c.style.display=((cur==='ALL'||st.startsWith(cur))&&(!q||(c.dataset.q||'').includes(q)))?'':'none';});}
function openModal(s){document.getElementById('mimg').src=s;document.getElementById('modal').style.display='flex';}
</script>
</body>
</html>`;
fs.writeFileSync(path.join(outDir, 'dashboard.html'), dashHtml);
console.log(JSON.stringify(summary, null, 2));
NODEEOF
  fi
}

create_deliverable_pack() {
  local out_dir="$1"
  local prefer_cbb="$2"
  local zip_out="${out_dir}/deliverable.zip"
  local zip_tmp="${zip_out}.tmp"
  rm -f "$zip_tmp"
  local args=()
  for f in dashboard.html REPORT.md conversion_report.json; do
    [ -f "${out_dir}/${f}" ] && args+=("$f")
  done
  if [ "$prefer_cbb" = "true" ] && [ -d "${out_dir}/output/cbb" ] && find "${out_dir}/output/cbb" -type f | grep -q .; then
    args+=("output/cbb")
  elif [ -d "${out_dir}/output/epro2" ] && find "${out_dir}/output/epro2" -type f | grep -q .; then
    args+=("output/epro2")
  fi
  if [ -d "${out_dir}/output/preview" ] && find "${out_dir}/output/preview" -type f | grep -q .; then
    args+=("output/preview")
  fi
  if [ "${#args[@]}" -gt 0 ]; then
    (cd "$out_dir" && zip -qr "$zip_tmp" "${args[@]}")
    mv "$zip_tmp" "$zip_out"
    echo "Deliverable: ${zip_out}"
  fi
}

append_record_json() {
  # Safely append one result object as JSON line
  local jsonl_file="$1"
  local id="$2" short_id_v="$3" cat="$4" fmt="$5" st="$6" cbb_v="$7" board_json="$8" drc_json="$9" note="${10}" previews_csv="${11}" repairs_json="${12:-null}"
  if [ "$JSON_TOOL" = "python3" ]; then
    python3 -c '
import sys, json
p, idv, sid, cat, fmt, st, cbb, bjson, djson, note, prevs, rjson = sys.argv[1:13]
rec = {
    "id": idv,
    "short_id": sid,
    "category": cat,
    "eda_format": fmt,
    "status": st,
    "cbb_verified": (cbb == "true"),
    "reimport_board": json.loads(bjson) if bjson and bjson != "null" else None,
    "repairs": json.loads(rjson) if rjson and rjson != "null" else None,
    "drc": json.loads(djson) if djson and djson != "null" else None,
    "note": note,
    "previews": [x for x in prevs.split("|") if x],
}
with open(p, "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
' "$jsonl_file" "$id" "$short_id_v" "$cat" "$fmt" "$st" "$cbb_v" "$board_json" "$drc_json" "$note" "$previews_csv" "$repairs_json"
  elif [ "$JSON_TOOL" = "node" ]; then
    node -e '
const fs = require("fs");
const [p, idv, sid, cat, fmt, st, cbb, bjson, djson, note, prevs, rjson] = process.argv.slice(1);
const rec = {
  id: idv, short_id: sid, category: cat, eda_format: fmt, status: st,
  cbb_verified: cbb === "true",
  reimport_board: bjson && bjson !== "null" ? JSON.parse(bjson) : null,
  repairs: rjson && rjson !== "null" ? JSON.parse(rjson) : null,
  drc: djson && djson !== "null" ? JSON.parse(djson) : null,
  note, previews: prevs ? prevs.split("|").filter(Boolean) : []
};
fs.appendFileSync(p, JSON.stringify(rec) + "\n");
' "$jsonl_file" "$id" "$short_id_v" "$cat" "$fmt" "$st" "$cbb_v" "$board_json" "$drc_json" "$note" "$previews_csv" "$repairs_json"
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
  IN_ABS=""
  if [ -f "$INPUT_PATH" ]; then
    printf '%s\n' "$INPUT_PATH" > "$EPRO2_LIST"
  elif [ -d "$INPUT_PATH" ]; then
    IN_ABS="$(cd "$INPUT_PATH" && pwd)"
    find "$IN_ABS" -type f -iname '*.epro2' | sort > "$EPRO2_LIST"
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
    if [ -n "$IN_ABS" ]; then
      rel_path="${ef#"$IN_ABS"/}"
      if [ "$rel_path" != "$ef" ] && [ "${rel_path#*/}" != "$rel_path" ]; then
        cat_name="${rel_path%%/*}"
      fi
    fi
    dst_cbb="${OUT_SUB}/cbb/${cat_name}/${clean_base}_CBB.epro2"
    rep_tmp="$(mktemp)"
    if patch_epro2_and_cbb "$ef" "" "$dst_cbb" "$rep_tmp"; then
      rep_json="$(cat "$rep_tmp")"
      rm -f "$rep_tmp"
      cbb_note="cbb_project=true"
      v_sync="$(json_get "$rep_json" "via_rule_synced" 2>/dev/null || true)"
      v_sum="$(json_get "$rep_json" "via_rule_summary" 2>/dev/null || true)"
      fp_l="$(json_get "$rep_json" "footprints_linked" 2>/dev/null || true)"
      fp_t="$(json_get "$rep_json" "footprints_total" 2>/dev/null || true)"
      [ "$v_sync" = "true" ] && cbb_note="${cbb_note}; viaRule: ${v_sum}"
      [ -n "$fp_l" ] && [ "$fp_l" != "0" ] && cbb_note="${cbb_note}; fpLinked: ${fp_l}/${fp_t}"
      echo "[CBB] ${cat_name}/${clean_base} -> ${dst_cbb} (${cbb_note})"
      append_record_json "$JSONL_FILE" "$clean_base" "$clean_base" "$cat_name" "EasyEDA Pro (.epro2)" "SUCCESS" "true" "null" "null" "$cbb_note" "" "$rep_json"
    else
      rm -f "$rep_tmp"
      append_record_json "$JSONL_FILE" "$clean_base" "$clean_base" "$cat_name" "EasyEDA Pro (.epro2)" "FAILED" "false" "null" "null" "cbb_project key not found" "" "null"
    fi
  done < "$EPRO2_LIST"
  rm -f "$EPRO2_LIST"
  ELAPSED="$(( $(date +%s) - START_TS ))"
  echo ""
  echo "=== SUMMARY (--cbb-only) ==="
  write_all_reports "$JSONL_FILE" "$OUT_ABS" "cbb-only-patcher" "offline" "none" "$ELAPSED"
  [ "$PACK_MODE" = "true" ] && create_deliverable_pack "$OUT_ABS" "true"
  rm -f "$JSONL_FILE"
  exit 0
fi

detect_cli
if [ -z "$CLIENT_EXE" ]; then
  echo "[ERROR] No CLI-capable EasyEDA Pro / JLCEDA Pro desktop client (v4.1.70+) found." >&2
  exit 1
fi
echo "[INFO] Detected ${CLIENT_DIST} ${CLIENT_VERSION} at ${CLIENT_EXE}"

DOC_JSON="$("$CLIENT_EXE" doctor 2>/dev/null || true)"
if [ "$(json_get "$DOC_JSON" "value.connected" 2>/dev/null || true)" != "true" ]; then
  echo "[ERROR] ${CLIENT_DIST} desktop client is not running or CLI bridge is disconnected." >&2
  echo "        Please open EasyEDA Pro / JLCEDA Pro desktop client (Half-Offline or Offline mode), wait 3 seconds, and re-run." >&2
  echo "        (请先打开嘉立创EDA专业版 / EasyEDA Pro 客户端，确保处于半离线或全离线模式后重试。)" >&2
  exit 3
fi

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
if [ "$(json_get "$ENV_JSON" "value.needsOfflineMode")" = "true" ]; then
  echo "[ERROR] NEEDS_OFFLINE_MODE: Full online mode detected. Save your work, switch the desktop client to Offline mode, then retry." >&2
  exit 1
fi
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

  SCHDOC_LIST="$(find "$DEST_SRC" -type f -iname '*.schdoc' ! -path '*/History/*' ! -path '*/history/*' | sort || true)"
  PCBDOC_LIST="$(find "$DEST_SRC" -type f -iname '*.pcbdoc' ! -path '*/History/*' ! -path '*/history/*' | sort || true)"
  OLDSCH_LIST="$(find "$DEST_SRC" -type f -iname '*.sch' ! -path '*/History/*' ! -path '*/history/*' | sort || true)"
  OLDPCB_LIST="$(find "$DEST_SRC" -type f -iname '*.pcb' ! -path '*/History/*' ! -path '*/history/*' | sort || true)"
  SCHDOC="$(printf '%s\n' "$SCHDOC_LIST" | head -n 1)"
  PCBDOC="$(printf '%s\n' "$PCBDOC_LIST" | head -n 1)"
  OLDSCH="$(printf '%s\n' "$OLDSCH_LIST" | head -n 1)"
  OLDPCB="$(printf '%s\n' "$OLDPCB_LIST" | head -n 1)"
  KICAD_ANY="$(find "$DEST_SRC" -type f \( -iname '*.kicad_pro' -o -iname '*.kicad_sch' -o -iname '*.kicad_pcb' \) ! -path '*/History/*' | head -n 1 || true)"
  DSN_FILE="$(find "$DEST_SRC" -type f -iname '*.dsn' ! -path '*/History/*' | head -n 1 || true)"
  BRD_LIST="$(find "$DEST_SRC" -type f -iname '*.brd' ! -path '*/History/*' | sort || true)"
  BRD_FILE="$(printf '%s\n' "$BRD_LIST" | head -n 1)"
  CAD_ASCII="$(find "$DEST_SRC" -type f \( -iname '*.edf' -o -iname '*.edif' -o -iname '*.ebrd' -o -iname '*.edra' -o -iname '*.alg' \) | head -n 1 || true)"
  ASC_FILE="$(find "$DEST_SRC" -type f -iname '*.asc' | head -n 1 || true)"
  EPRO_FILE="$(find "$DEST_SRC" -type f \( -iname '*.epro' -o -iname '*.epro2' \) | head -n 1 || true)"

  EDA_FMT="Unknown"; IMP_MODE="paired"; API_TYPE=""; SCH_LIST=""; PCB_LIST=""; SINGLE_ZIP_PATTERN=""; NOTE=""

  if [ -n "$KICAD_ANY" ]; then
    EDA_FMT="KiCad"; IMP_MODE="single"; API_TYPE="KiCad"; SINGLE_ZIP_PATTERN="kicad"
  elif [ -n "$SCHDOC" ] || [ -n "$PCBDOC" ]; then
    EDA_FMT="Altium Designer"; IMP_MODE="paired"; API_TYPE="Altium Designer"
    if [ -n "$SCHDOC" ]; then SCH_LIST="$SCHDOC_LIST"
    elif [ -n "$OLDSCH" ]; then SCH_LIST="$OLDSCH_LIST"; NOTE="legacy .Sch staged as .SchDoc"
    fi
    PCB_LIST="$PCBDOC_LIST"
  elif [ -n "$EPRO_FILE" ]; then
    EDA_FMT="EasyEDA Pro"; IMP_MODE="single"; API_TYPE="$PRO_FILE_TYPE"; SINGLE_ZIP_PATTERN="epro"
  elif [ -n "$CAD_ASCII" ]; then
    EDA_FMT="OrCAD/Allegro ASCII"; IMP_MODE="single"; API_TYPE="Allegro"; SINGLE_ZIP_PATTERN="cadence_ascii"
  elif [ -n "$BRD_FILE" ] && is_eagle_brd "$BRD_FILE"; then
    EDA_FMT="EAGLE"; IMP_MODE="paired"; API_TYPE="EAGLE"; SCH_LIST="$OLDSCH_LIST"; PCB_LIST="$BRD_LIST"
  elif [ -n "$DSN_FILE" ] || [ -n "$BRD_FILE" ]; then
    EDA_FMT="OrCAD/Allegro Binary"; IMP_MODE="blocked"
  elif [ -n "$OLDSCH" ] || [ -n "$OLDPCB" ]; then
    if [ -n "$OLDSCH" ] && is_ole2_file "$OLDSCH"; then
      EDA_FMT="Altium Designer"; API_TYPE="Altium Designer"; NOTE="legacy .Sch staged as .SchDoc"
    else
      EDA_FMT="Protel"; API_TYPE="Protel"
    fi
    IMP_MODE="paired"; SCH_LIST="$OLDSCH_LIST"; PCB_LIST="$OLDPCB_LIST"
  elif [ -n "$ASC_FILE" ]; then
    if is_ltspice_asc "$ASC_FILE"; then EDA_FMT="LTspice"; API_TYPE="LTspice"
    else EDA_FMT="PADS"; API_TYPE="PADS"
    fi
    IMP_MODE="single"; SINGLE_ZIP_PATTERN="asc"
  fi
  SCH_PICK="$(printf '%s\n' "$SCH_LIST" | head -n 1)"
  PCB_PICK="$(printf '%s\n' "$PCB_LIST" | head -n 1)"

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
    SCH_FILES_JSON="["; SCH_CNT=0
    if [ -n "$SCH_LIST" ]; then
      SCH_TOTAL="$(printf '%s\n' "$SCH_LIST" | grep -c . || true)"
      while IFS= read -r sf; do
        [ -z "$sf" ] && continue
        SCH_CNT=$((SCH_CNT + 1))
        SCH_EXT=".${sf##*.}"
        [ "$API_TYPE" = "Altium Designer" ] && SCH_EXT=".SchDoc"
        if [ "$SCH_TOTAL" -le 1 ]; then
          sname="${SID_SHORT}${SCH_EXT}"
        else
          sbase="$(safe_slug "$(basename "$sf" "$SCH_EXT")")"
          sbase="$(printf '%s' "$sbase" | cut -c1-20)"
          sname="s${SCH_CNT}_${sbase}${SCH_EXT}"
        fi
        spath="${P_STAGE}/${sname}"
        cp "$sf" "$spath"
        if [ "$SCH_CNT" -eq 1 ]; then SCH_ST_PATH="$spath"; SCH_ST_NAME="$sname"; fi
        [ "$SCH_CNT" -gt 1 ] && SCH_FILES_JSON="${SCH_FILES_JSON},"
        SCH_FILES_JSON="${SCH_FILES_JSON}$(printf '{"path":"%s","name":"%s"}' "$spath" "$sname")"
      done <<< "$SCH_LIST"
    fi
    SCH_FILES_JSON="${SCH_FILES_JSON}]"

    PCB_FILES_JSON="["; PCB_CNT=0
    if [ -n "$PCB_LIST" ]; then
      PCB_TOTAL="$(printf '%s\n' "$PCB_LIST" | grep -c . || true)"
      while IFS= read -r pf; do
        [ -z "$pf" ] && continue
        PCB_CNT=$((PCB_CNT + 1))
        PCB_EXT=".${pf##*.}"
        [ "$API_TYPE" = "Altium Designer" ] && PCB_EXT=".PcbDoc"
        if [ "$PCB_TOTAL" -le 1 ]; then
          pname="${SID_SHORT}${PCB_EXT}"
        else
          pname="p${PCB_CNT}_${SID_SHORT}${PCB_EXT}"
        fi
        ppath="${P_STAGE}/${pname}"
        cp "$pf" "$ppath"
        if [ "$PCB_CNT" -eq 1 ]; then PCB_ST_PATH="$ppath"; PCB_ST_NAME="$pname"; fi
        [ "$PCB_CNT" -gt 1 ] && PCB_FILES_JSON="${PCB_FILES_JSON},"
        PCB_FILES_JSON="${PCB_FILES_JSON}$(printf '{"path":"%s","name":"%s"}' "$ppath" "$pname")"
      done <<< "$PCB_LIST"
    fi
    PCB_FILES_JSON="${PCB_FILES_JSON}]"

    ARGS_JSON="$(printf '{"action":"import_and_export","projectId":"%s","importMode":"paired","fileType":"%s","schPath":"%s","schName":"%s","schFiles":%s,"pcbPath":"%s","pcbName":"%s","pcbFiles":%s,"eprj3ParentFolder":"%s","outputEpro2":"%s"}' \
      "$SID_SHORT" "$API_TYPE" "$SCH_ST_PATH" "$SCH_ST_NAME" "$SCH_FILES_JSON" "$PCB_ST_PATH" "$PCB_ST_NAME" "$PCB_FILES_JSON" "$P_EPRJ3" "$OUT_EPRO2")"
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
  REP_TMP="${P_STAGE}/repairs.json"
  patch_epro2_and_cbb "$OUT_EPRO2" "$OUT_EPRO2" "$CBB_TARGET" "$REP_TMP"
  REPAIRS_JSON="null"
  [ -f "$REP_TMP" ] && REPAIRS_JSON="$(cat "$REP_TMP")"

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

  if [ "$REIMP_ARG" != "null" ] && [ "$(json_get "$VER_OUT" "ok")" = "true" ]; then
    REIMP_DIR="$(find "$P_REIMP" -maxdepth 1 -mindepth 1 -type d | head -n 1 || true)"
    if [ -n "$REIMP_DIR" ] && find "$REIMP_DIR" -maxdepth 1 -type f -iname '*.eprj3' | grep -q .; then
      rm -rf "$OUT_EPRJ3"
      cp -R "$REIMP_DIR" "$OUT_EPRJ3"
      reset_eprj3_cbb_flag "$OUT_EPRJ3"
    fi
  fi

  V_SYNC="$(json_get "$REPAIRS_JSON" "via_rule_synced" 2>/dev/null || true)"
  V_SUM="$(json_get "$REPAIRS_JSON" "via_rule_summary" 2>/dev/null || true)"
  FP_L="$(json_get "$REPAIRS_JSON" "footprints_linked" 2>/dev/null || true)"
  FP_T="$(json_get "$REPAIRS_JSON" "footprints_total" 2>/dev/null || true)"
  DEV_C="$(json_get "$REPAIRS_JSON" "devices_cloned" 2>/dev/null || true)"
  [ "$V_SYNC" = "true" ] && NOTE="${NOTE:+${NOTE}; }viaRule: ${V_SUM}"
  if [ -n "$FP_L" ] && [ "$FP_L" != "0" ]; then
    FP_TAG="fpLinked: ${FP_L}/${FP_T}"
    [ -n "$DEV_C" ] && [ "$DEV_C" != "0" ] && FP_TAG="${FP_TAG} (${DEV_C} cloned)"
    NOTE="${NOTE:+${NOTE}; }${FP_TAG}"
  fi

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
    V_LIST="$(node "${VIEWER_DIR}/scripts/export.mjs" "$VERIFY_SRC" --list 2>/dev/null || true)"
    if [ -n "$V_LIST" ]; then
      V_SCH_IDX=0; V_PCB_IDX=0
      while IFS= read -r vline; do
        if printf '%s' "$vline" | grep -qE '^[[:space:]]*[0-9]+[[:space:]]+.+[[:space:]]+\[(SCH_PAGE|PCB)\][[:space:]]+'; then
          dnum="$(printf '%s' "$vline" | sed -E 's/^[[:space:]]*([0-9]+)[[:space:]].*/\1/')"
          dtype="$(printf '%s' "$vline" | sed -E 's/.*\[(SCH_PAGE|PCB)\].*/\1/')"
          out_png=""
          if [ "$dtype" = "SCH_PAGE" ]; then
            V_SCH_IDX=$((V_SCH_IDX + 1))
            if [ "$V_SCH_IDX" -gt 1 ]; then out_png="${SID_SHORT}_SCH${V_SCH_IDX}.png"; else out_png="${SID_SHORT}_SCH.png"; fi
          else
            V_PCB_IDX=$((V_PCB_IDX + 1))
            if [ "$V_PCB_IDX" -gt 1 ]; then out_png="${SID_SHORT}_PCB${V_PCB_IDX}.png"; else out_png="${SID_SHORT}_PCB.png"; fi
          fi
          pfull="${OUT_SUB}/preview/${CAT}/${out_png}"
          if node "${VIEWER_DIR}/scripts/export.mjs" "$VERIFY_SRC" --doc "$dnum" -o "$pfull" --width 1600 >/dev/null 2>&1 && [ -f "$pfull" ]; then
            PREV_CSV="${PREV_CSV:+${PREV_CSV}|}output/preview/${CAT}/${out_png}"
          fi
        fi
      done <<< "$V_LIST"
    fi
  fi

  echo "  -> ${STATUS} | cbbVerified=${CBB_OK} | viaRule=${V_SYNC:-false} | fp=${FP_L:-0}/${FP_T:-0}"
  append_record_json "$JSONL_FILE" "$SLUG" "$SID_SHORT" "$CAT" "$EDA_FMT" "$STATUS" "$CBB_OK" "$BOARD_JSON" "$DRC_JSON" "$NOTE" "$PREV_CSV" "$REPAIRS_JSON"
  rm -rf "$P_STAGE"
done < "$ENTRY_LIST"

ELAPSED="$(( $(date +%s) - START_TS ))"
echo ""
echo "=== SUMMARY ==="
write_all_reports "$JSONL_FILE" "$OUT_ABS" "$CLIENT_DIST" "$CLIENT_VERSION" "$CLIENT_EXE" "$ELAPSED"
[ "$PACK_MODE" = "true" ] && create_deliverable_pack "$OUT_ABS" "$CBB_MODE"
echo "Report   : ${OUT_ABS}/REPORT.md"
echo "Dashboard: ${OUT_ABS}/dashboard.html"
