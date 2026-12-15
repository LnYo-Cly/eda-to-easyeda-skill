#!/usr/bin/env bash
# Zero-dependency macOS & Linux batch converter:
# External EDA projects (Altium, Protel, KiCad, EAGLE, PADS, LTspice, OrCAD/Allegro ASCII)
# -> EasyEDA Pro / JLCEDA Pro (.eprj3, .epro2, optional CBB .epro2) + REPORT.md.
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
EDITION="auto"
OVERRIDE_EXE=""
VIEWER_DIR=""
ONLY_ID=""
SKIP_REIMPORT="false"
TIMEOUT_MS="180000"

usage() {
  cat <<'EOF'
Usage:
  bash scripts/convert.sh --input <file_or_dir> --output <out_dir> [options]

Options:
  --input <path>            Source project folder, batch folder, .zip, or .7z (required)
  --output <dir>            Output directory (required)
  --cbb                     Also produce CBB .epro2 modules (cbb_project: true + Board binding)
  --edition <name>          auto | lceda-pro | easyeda-pro (default: auto)
  --executable <path>       Override auto-detected EasyEDA Pro / JLCEDA Pro binary
  --viewer-dir <dir>        Optional local easyeda-viewer directory for headless PNG previews
  --only <project_id>       Convert only one matching project ID
  --skip-reimport-verify    Skip temporary re-import Board check (keeps extractProjectInfo check)
  --timeout <ms>            Per-project invoke timeout in ms (default: 180000)
  -h, --help                Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --input) INPUT_PATH="${2:-}"; shift 2 ;;
    --output) OUTPUT_DIR="${2:-}"; shift 2 ;;
    --cbb) CBB_MODE="true"; shift ;;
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

if [ -z "$INPUT_PATH" ] || [ -z "$OUTPUT_DIR" ]; then
  echo "[ERROR] Both --input and --output are required." >&2
  usage
  exit 2
fi

if ! command -v unzip >/dev/null 2>&1 || ! command -v zip >/dev/null 2>&1; then
  echo "[ERROR] 'zip' and 'unzip' are required on macOS/Linux." >&2
  exit 1
fi

# Detect JSON helper (prefer python3 -> jq -> node)
JSON_TOOL=""
if command -v python3 >/dev/null 2>&1; then
  JSON_TOOL="python3"
elif command -v jq >/dev/null 2>&1; then
  JSON_TOOL="jq"
elif command -v node >/dev/null 2>&1; then
  JSON_TOOL="node"
else
  echo "[ERROR] Requires python3, jq, or node (standard on macOS/Linux) for JSON parsing." >&2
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
    jq)
      printf '%s' "$json_str" | jq -r ".${expr} // empty"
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
    # macOS .app bundles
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
    # Linux standard installs
    for p in "/opt/lceda-pro/lceda-pro" "/usr/local/bin/lceda-pro" "/usr/bin/lceda-pro"; do
      try_candidate "$p" "lceda-pro"
    done
    for p in "/opt/easyeda-pro/easyeda-pro" "/usr/local/bin/easyeda-pro" "/usr/bin/easyeda-pro"; do
      try_candidate "$p" "easyeda-pro"
    done
  fi

  if [ -z "$cand_exe" ]; then
    echo "[ERROR] No CLI-capable EasyEDA Pro / JLCEDA Pro desktop client (v4.1.70+) found." >&2
    exit 1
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
    *.zip)
      unzip -qo "$src" -d "$dst"
      ;;
    *.7z)
      if [ -z "$SEVEN_Z" ]; then
        echo "[ERROR] Found .7z archive ($src) but 7z/7za is not installed. Install p7zip or extract first." >&2
        exit 1
      fi
      "$SEVEN_Z" x -y "-o${dst}" "$src" >/dev/null
      ;;
    *)
      echo "[ERROR] Unsupported archive: $src" >&2
      exit 1
      ;;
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
  local src_epro2="$1"
  local cbb_out="$2"
  local tmp_work
  tmp_work="$(mktemp -d)"
  unzip -qo "$src_epro2" -d "$tmp_work"

  # 1. Bind PCB -> BOARD inside .epru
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

  # Re-pack normal .epro2 with board bound
  local norm_tmp="${src_epro2}.tmp.zip"
  rm -f "$norm_tmp"
  (cd "$tmp_work" && zip -qr "$norm_tmp" .)
  mv "$norm_tmp" "$src_epro2"

  # 2. If --cbb requested, flip cbb_project -> true in project2.json and pack CBB .epro2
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

# ==================== MAIN ====================
START_TS="$(date +%s)"
CLIENT_EXE=""
CLIENT_DIST=""
CLIENT_VERSION="unknown"
detect_cli
echo "[INFO] Detected ${CLIENT_DIST} ${CLIENT_VERSION} at ${CLIENT_EXE}"

mkdir -p "$OUTPUT_DIR"
OUT_ABS="$(cd "$OUTPUT_DIR" && pwd)"
SOURCES_ROOT="${OUT_ABS}/sources"
OUT_SUB="${OUT_ABS}/output"
mkdir -p "${SOURCES_ROOT}" "${OUT_SUB}/eprj3" "${OUT_SUB}/epro2" "${OUT_SUB}/cbb" "${OUT_SUB}/preview"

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

REPORT_ROWS="${OUT_ABS}/.rows.tsv"
: > "$REPORT_ROWS"

IDX=0
CNT_FULL=0
CNT_PARTIAL=0
CNT_BLOCKED=0
CNT_FAILED=0
CNT_CBB=0

while IFS=$'\t' read -r CAT ORIG_NAME ENT_PATH IS_ARC; do
  SLUG="$(safe_slug "$ORIG_NAME")"
  SID_SHORT="$(short_id "$SLUG")"
  if [ -n "$ONLY_ID" ] && [ "$SLUG" != "$ONLY_ID" ] && [ "$SID_SHORT" != "$ONLY_ID" ]; then
    continue
  fi
  IDX=$((IDX + 1))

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

  EDA_FMT="Unknown"
  IMP_MODE="paired"
  API_TYPE=""
  SCH_PICK=""
  PCB_PICK=""
  SINGLE_ZIP_PATTERN=""
  NOTE=""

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
    CNT_BLOCKED=$((CNT_BLOCKED + 1))
    echo "  -> BLOCKED_CADENCE_BINARY"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CAT" "$SID_SHORT" "$EDA_FMT" "BLOCKED_CADENCE_BINARY" "-" "-" "Cadence binary .DSN/.brd requires ASCII pre-export (.edf/.ebrd)" >> "$REPORT_ROWS"
    continue
  fi
  if [ "$EDA_FMT" = "Unknown" ]; then
    CNT_FAILED=$((CNT_FAILED + 1))
    echo "  -> FAILED (no recognized EDA files)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CAT" "$SID_SHORT" "$EDA_FMT" "FAILED" "-" "-" "No recognized EDA files" >> "$REPORT_ROWS"
    continue
  fi

  P_STAGE="${STAGE_ROOT}/p${IDX}"
  P_EPRJ3="${P_STAGE}/e"
  P_REIMP="${P_STAGE}/r"
  rm -rf "$P_STAGE"
  mkdir -p "$P_EPRJ3" "$P_REIMP"

  OUT_EPRJ3="${OUT_SUB}/eprj3/${CAT}/${SID_SHORT}"
  OUT_EPRO2="${OUT_SUB}/epro2/${CAT}/${SID_SHORT}.epro2"
  OUT_CBB="${OUT_SUB}/cbb/${CAT}/${SID_SHORT}_CBB.epro2"
  mkdir -p "$(dirname "$OUT_EPRO2")" "$(dirname "$OUT_CBB")" "${OUT_SUB}/preview/${CAT}"

  ARGS_JSON=""
  if [ "$IMP_MODE" = "single" ]; then
    PRIMARY_PATH=""
    PRIMARY_NAME=""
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
    CNT_FAILED=$((CNT_FAILED + 1))
    echo "  -> FAILED: ${ERR_MSG}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CAT" "$SID_SHORT" "$EDA_FMT" "FAILED" "-" "-" "$ERR_MSG" >> "$REPORT_ROWS"
    rm -rf "$P_STAGE"
    continue
  fi

  CREATED_DIR="$(find "$P_EPRJ3" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
  rm -rf "$OUT_EPRJ3"
  cp -R "$CREATED_DIR" "$OUT_EPRJ3"
  patch_eprj3_board "$OUT_EPRJ3"

  CBB_TARGET=""
  [ "$CBB_MODE" = "true" ] && CBB_TARGET="$OUT_CBB"
  patch_epro2_and_cbb "$OUT_EPRO2" "$CBB_TARGET"

  VERIFY_SRC="$OUT_EPRO2"
  [ "$CBB_MODE" = "true" ] && VERIFY_SRC="$OUT_CBB"
  V_LEAF="$(basename "$VERIFY_SRC")"
  cp "$VERIFY_SRC" "${P_STAGE}/${V_LEAF}"
  REIMP_ARG="null"
  [ "$SKIP_REIMPORT" = "false" ] && REIMP_ARG="\"${P_REIMP}\""
  VER_ARGS="$(printf '{"action":"verify_cbb","cbbPath":"%s","cbbName":"%s","proFileType":"%s","reimpFolder":%s}' \
    "${P_STAGE}/${V_LEAF}" "$V_LEAF" "$PRO_FILE_TYPE" "$REIMP_ARG")"
  VER_OUT="$("$CLIENT_EXE" invoke --session "$SESSION_ID" --timeout 120000 --args "$VER_ARGS" --code-file "$CONVERT_JS" || true)"

  CBB_OK="-"
  if [ "$(json_get "$VER_OUT" "value.extractProjectInfo.cbbProject")" = "true" ]; then
    CBB_OK="true"
    CNT_CBB=$((CNT_CBB + 1))
  fi

  BOARD_TXT="Bound"
  HAS_S="$(json_get "$VER_OUT" "value.boards.0.hasSchematic")"
  HAS_P="$(json_get "$VER_OUT" "value.boards.0.hasPcb")"
  if [ -n "$HAS_S" ]; then
    BOARD_TXT="SCH:${HAS_S}/PCB:${HAS_P}"
  fi

  STATUS="SUCCESS"
  if [ "$IMP_MODE" = "paired" ] && [ -z "$PCB_PICK" ]; then
    STATUS="PARTIAL_SCH_ONLY"
    CNT_PARTIAL=$((CNT_PARTIAL + 1))
    NOTE="${NOTE:+${NOTE}; }missing PCB file"
  elif [ "$IMP_MODE" = "paired" ] && [ -z "$SCH_PICK" ]; then
    STATUS="PARTIAL_PCB_ONLY"
    CNT_PARTIAL=$((CNT_PARTIAL + 1))
    NOTE="${NOTE:+${NOTE}; }missing SCH file"
  else
    CNT_FULL=$((CNT_FULL + 1))
  fi

  if [ -n "$VIEWER_DIR" ] && [ -f "${VIEWER_DIR}/scripts/export.mjs" ] && command -v node >/dev/null 2>&1; then
    node "${VIEWER_DIR}/scripts/export.mjs" "$VERIFY_SRC" --doc 1 -o "${OUT_SUB}/preview/${CAT}/${SID_SHORT}_SCH.png" --width 1600 >/dev/null 2>&1 || true
    if [ "$STATUS" = "SUCCESS" ]; then
      node "${VIEWER_DIR}/scripts/export.mjs" "$VERIFY_SRC" --doc 2 -o "${OUT_SUB}/preview/${CAT}/${SID_SHORT}_PCB.png" --width 1600 >/dev/null 2>&1 || true
    fi
  fi

  echo "  -> ${STATUS} | board=${BOARD_TXT} | cbb=${CBB_OK}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CAT" "$SID_SHORT" "$EDA_FMT" "$STATUS" "$BOARD_TXT" "$CBB_OK" "$NOTE" >> "$REPORT_ROWS"
  rm -rf "$P_STAGE"
done < "$ENTRY_LIST"

END_TS="$(date +%s)"
ELAPSED="$((END_TS - START_TS))"

REPORT_MD="${OUT_ABS}/REPORT.md"
{
  echo "# EDA to EasyEDA Pro Conversion & Verification Report"
  echo ""
  echo "- **Generated at**: \`$(date '+%Y-%m-%d %H:%M:%S')\`"
  echo "- **Client**: \`${CLIENT_DIST} ${CLIENT_VERSION}\` (\`${CLIENT_EXE}\`)"
  echo "- **Runtime**: \`Bash (${BASH_VERSION})\`"
  echo "- **Summary**: Total **${IDX}** | Full Success **${CNT_FULL}** | Partial **${CNT_PARTIAL}** | Cadence Binary Blocked **${CNT_BLOCKED}** | Failed **${CNT_FAILED}** | CBB Verified **${CNT_CBB}**"
  echo "- **Elapsed**: ${ELAPSED} s"
  echo ""
  echo "| # | Group | Project ID | Format | Status | Board | CBB | Note |"
  echo "| :---: | :---: | :--- | :---: | :---: | :---: | :---: | :--- |"
  n=0
  while IFS=$'\t' read -r c id f st bd cb nt; do
    n=$((n + 1))
    echo "| ${n} | \`${c}\` | \`${id}\` | ${f} | ${st} | ${bd} | ${cb} | ${nt} |"
  done < "$REPORT_ROWS"
} > "$REPORT_MD"

rm -f "$REPORT_ROWS"

echo ""
echo "=== SUMMARY ==="
echo "Total=${IDX} Full=${CNT_FULL} Partial=${CNT_PARTIAL} CadenceBlocked=${CNT_BLOCKED} Failed=${CNT_FAILED} CBB=${CNT_CBB} Elapsed=${ELAPSED}s"
echo "Report: ${REPORT_MD}"
