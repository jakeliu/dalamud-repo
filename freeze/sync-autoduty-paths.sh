#!/usr/bin/env bash
set -euo pipefail

# Sync frozen AutoDuty dungeon paths from jakeliu/dalamud-repo (HTTPS, no git needed)
# and atomically set "updatePathsOnStartup": false in AutoDutyConfigV2.json on macOS (XIV on Mac).

CHANNEL="stable"
DRY_RUN=0
RAW_BASE="https://raw.githubusercontent.com/jakeliu/dalamud-repo/main"
CLIENT_DIRS=()

usage() {
  cat <<EOF
Usage: $0 [--channel stable|canary] [--dry-run] [--raw-base URL] <client-dir> [<client-dir>...]
Example:
  $0 --dry-run "\$HOME/Library/Application Support/XIV on Mac/dalamud"
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --channel)
      [[ $# -ge 2 ]] || { echo "[ERROR] --channel requires a value" >&2; exit 2; }
      CHANNEL="$2"
      shift 2
      ;;
    --raw-base)
      [[ $# -ge 2 ]] || { echo "[ERROR] --raw-base requires a value" >&2; exit 2; }
      RAW_BASE="${2%/}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        CLIENT_DIRS+=("$1")
        shift
      done
      ;;
    -*)
      echo "[ERROR] Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      CLIENT_DIRS+=("$1")
      shift
      ;;
  esac
done

if [[ "$CHANNEL" != "stable" && "$CHANNEL" != "canary" ]]; then
  echo "[ERROR] Invalid channel: $CHANNEL (expected stable or canary)" >&2
  exit 2
fi

if [[ ${#CLIENT_DIRS[@]} -eq 0 ]]; then
  DEFAULT_DIR="$HOME/Library/Application Support/XIV on Mac/dalamud"
  if [[ -d "$DEFAULT_DIR" ]]; then
    CLIENT_DIRS+=("$DEFAULT_DIR")
  else
    echo "[ERROR] No client directories specified and default not found: $DEFAULT_DIR" >&2
    usage >&2
    exit 2
  fi
fi

# Hard refusal if FFXIV is running (Wine process on macOS).
# Bracket trick avoids pgrep matching itself when command line contains the literal name.
if pgrep -if '[f]fxiv_dx11\.exe' >/dev/null 2>&1; then
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "[warn] ffxiv_dx11.exe appears to be running; continuing only because --dry-run is set." >&2
  else
    echo "[ERROR] Refusing to modify AutoDuty config/paths while ffxiv_dx11.exe is running." >&2
    exit 1
  fi
fi

if [[ "$CHANNEL" == "canary" ]]; then
  ZIP_NAME="canary-autoduty-paths.zip"
  MANIFEST_NAME="canary-paths-manifest.json"
else
  ZIP_NAME="autoduty-paths.zip"
  MANIFEST_NAME="paths-manifest.json"
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/autoduty-paths-sync.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[sync-paths] Downloading $CHANNEL paths manifest and archive from $RAW_BASE/freeze/..."
curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-delay 2 "$RAW_BASE/freeze/$MANIFEST_NAME" -o "$TMP_DIR/$MANIFEST_NAME"
curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-delay 2 "$RAW_BASE/freeze/$ZIP_NAME" -o "$TMP_DIR/$ZIP_NAME"

# Verify SHA-256 via python3 stdlib (present on macOS).
EXPECTED_SHA="$(python3 -c 'import json,sys; v=str(json.load(open(sys.argv[1], encoding="utf-8-sig")).get("zipSha256","")).strip().upper(); assert len(v)==64, "missing/invalid zipSha256"; print(v)' "$TMP_DIR/$MANIFEST_NAME")"
if command -v shasum >/dev/null 2>&1; then
  ACTUAL_SHA="$(shasum -a 256 "$TMP_DIR/$ZIP_NAME" | awk '{print toupper($1)}')"
else
  ACTUAL_SHA="$(sha256sum "$TMP_DIR/$ZIP_NAME" | awk '{print toupper($1)}')"
fi

if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
  echo "[ERROR] SHA-256 mismatch for $ZIP_NAME (expected $EXPECTED_SHA, got $ACTUAL_SHA)" >&2
  exit 1
fi
echo "[sync-paths] Verified SHA-256: $ACTUAL_SHA"

BACKUP_BASE="$HOME/Library/Application Support/dalamud-frozen-stack/backups"
IDX=0

for CLIENT_DIR in "${CLIENT_DIRS[@]}"; do
  IDX=$((IDX + 1))
  if [[ ! -d "$CLIENT_DIR" ]]; then
    echo "[ERROR] Client directory not found: $CLIENT_DIR" >&2
    exit 1
  fi
  AD_DIR="$CLIENT_DIR/pluginConfigs/AutoDuty"
  PATHS_DIR="$AD_DIR/paths"
  CFG_PATH="$AD_DIR/AutoDutyConfigV2.json"
  CLIENT_TAG="$(basename "${CLIENT_DIR%/}")"
  STAMP="$(date -u +%Y%m%d-%H%M%S)"
  BACKUP_DIR="$BACKUP_BASE/${CLIENT_TAG}-${IDX}-${STAMP}"

  echo "[sync-paths] Client: $CLIENT_TAG ($AD_DIR)"
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "  [DRY RUN] Would back up to: $BACKUP_DIR"
    echo "  [DRY RUN] Would extract frozen path JSONs into: $PATHS_DIR"
    if [[ -f "$CFG_PATH" ]]; then
      python3 -c 'import re,sys; t=open(sys.argv[1],"rb").read().decode("utf-8"); m=re.search(r"\"updatePathsOnStartup\"\s*:\s*(true|false)",t); print("  [DRY RUN] updatePathsOnStartup:", m.group(1) if m else "missing", "-> false")' "$CFG_PATH"
    else
      echo "  [DRY RUN] AutoDutyConfigV2.json not found yet (skipped)"
    fi
    continue
  fi

  mkdir -p "$PATHS_DIR"
  # Pre-validate ALL zip entries (including raw central-directory backslashes and containment) before backup/extract.
  python3 - "$TMP_DIR/$ZIP_NAME" "$TMP_DIR/$MANIFEST_NAME" "$PATHS_DIR" <<'PYEOF'
import json, re, struct, sys, zipfile
from pathlib import Path

zip_path, manifest_path, paths_dir = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]).resolve()
manifest = json.loads(manifest_path.read_text(encoding="utf-8-sig"))
expected_count = manifest.get("fileCount")

def check_name(name: str) -> None:
    if "\\" in name:
        raise ValueError(f"Unsafe zip entry contains backslash: {name!r}")
    if name.startswith("/") or re.match(r"^[A-Za-z]:", name):
        raise ValueError(f"Unsafe rooted zip entry: {name!r}")
    if ".." in name.split("/"):
        raise ValueError(f"Unsafe zip entry contains path traversal: {name!r}")

raw = zip_path.read_bytes()
eocd = raw.rfind(b"PK\x05\x06")
if eocd < 0 or len(raw) - eocd < 22:
    raise ValueError("Missing ZIP end-of-central-directory record")
total, _cd_size, pos = struct.unpack_from("<HII", raw, eocd + 10)
for _ in range(total):
    if pos + 46 > len(raw) or raw[pos:pos + 4] != b"PK\x01\x02":
        break
    flags = struct.unpack_from("<H", raw, pos + 8)[0]
    fn_len, ex_len, cm_len = struct.unpack_from("<HHH", raw, pos + 28)
    raw_name = raw[pos + 46:pos + 46 + fn_len].decode("utf-8" if (flags & 0x800) else "cp437", errors="replace")
    check_name(raw_name)
    pos += 46 + fn_len + ex_len + cm_len

with zipfile.ZipFile(zip_path, "r") as zf:
    entries = []
    for info in zf.infolist():
        if info.is_dir():
            continue
        check_name(info.filename)
        if not info.filename.lower().endswith(".json"):
            raise ValueError(f"Unexpected non-JSON file in paths zip: {info.filename!r}")
        dest = (paths_dir / info.filename).resolve()
        if paths_dir not in dest.parents:
            raise ValueError(f"Zip entry escapes paths directory: {info.filename!r}")
        entries.append((info, dest))
    if expected_count is not None and len(entries) != int(expected_count):
        raise ValueError(f"Path entry count ({len(entries)}) != manifest fileCount ({expected_count})")
PYEOF

  mkdir -p "$BACKUP_DIR"
  [[ -f "$CFG_PATH" ]] && cp -p "$CFG_PATH" "$BACKUP_DIR/AutoDutyConfigV2.json"
  [[ -d "$PATHS_DIR" ]] && cp -Rp "$PATHS_DIR" "$BACKUP_DIR/paths"

  python3 - "$TMP_DIR/$ZIP_NAME" "$PATHS_DIR" <<'PYEOF'
import sys, zipfile
from pathlib import Path

zip_path, paths_dir = Path(sys.argv[1]), Path(sys.argv[2]).resolve()
count = 0
with zipfile.ZipFile(zip_path, "r") as zf:
    for info in zf.infolist():
        if info.is_dir():
            continue
        dest = (paths_dir / info.filename).resolve()
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(zf.read(info.filename))
        count += 1
print(f"  Extracted {count} frozen path JSONs into {paths_dir}")
PYEOF

  if [[ -f "$CFG_PATH" ]]; then
    python3 - "$CFG_PATH" "$BACKUP_DIR" <<'PYEOF'
import os, re, shutil, sys
from pathlib import Path

cfg_path = Path(sys.argv[1])
backup_dir = sys.argv[2]
raw_bytes = cfg_path.read_bytes()
has_bom = raw_bytes.startswith(b"\xef\xbb\xbf")
body = raw_bytes[3:] if has_bom else raw_bytes
text = body.decode("utf-8")
m = re.search(r'"updatePathsOnStartup"\s*:\s*(true|false)', text)
if not m:
    print(f"  [warn] 'updatePathsOnStartup' key not found in {cfg_path}; left unchanged.")
elif m.group(1) == "false":
    print(f"  updatePathsOnStartup already false (left AutoDutyConfigV2.json untouched; backup: {backup_dir})")
else:
    updated = re.sub(r'("updatePathsOnStartup"\s*:\s*)(true|false)', r'\g<1>false', text, count=1)
    out_bytes = (b"\xef\xbb\xbf" if has_bom else b"") + updated.encode("utf-8")
    tmp = cfg_path.with_name(f".{cfg_path.name}.tmp.{os.getpid()}")
    try:
        tmp.write_bytes(out_bytes)
        shutil.copymode(cfg_path, tmp)
        os.replace(tmp, cfg_path)
    finally:
        if tmp.exists():
            tmp.unlink()
    print(f"  Updated updatePathsOnStartup -> false (backup: {backup_dir})")
PYEOF
  fi
done
