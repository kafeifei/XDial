#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

SRC_APP="${ROOT_DIR}/build/signed-macos-debug/Build/Products/Debug/XDial Debug.app"
DST_APP="/Applications/XDial Debug.app"
CLI="${ROOT_DIR}/build/xdial"
LAUNCHER="${ROOT_DIR}/build/launch_app"

if [ ! -d "${SRC_APP}" ]; then
  echo "error: signed Debug bundle not found at ${SRC_APP}" >&2
  exit 1
fi
if [ ! -x "${LAUNCHER}" ]; then
  echo "error: app launcher not found at ${LAUNCHER} (run make launcher)" >&2
  exit 1
fi

NEW_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw "${SRC_APP}/Contents/Info.plist")"
EXT_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw "${SRC_APP}/Contents/Library/SystemExtensions/com.kafeifei.xdial.debug.transparent-proxy.systemextension/Contents/Info.plist")"
DOCK_INFO="${SRC_APP}/Contents/Helpers/XDial Settings UI.app/Contents/Info.plist"
DOCK_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw "${DOCK_INFO}")"
DOCK_NAME="$(/usr/bin/plutil -extract CFBundleName raw "${DOCK_INFO}")"
DOCK_DISPLAY_NAME="$(/usr/bin/plutil -extract CFBundleDisplayName raw "${DOCK_INFO}")"
if [ -z "${NEW_BUILD}" ] || [ "${NEW_BUILD}" != "${EXT_BUILD}" ] || [ "${NEW_BUILD}" != "${DOCK_BUILD}" ]; then
  echo "error: mismatched host (${NEW_BUILD}), extension (${EXT_BUILD}), or dock carrier (${DOCK_BUILD}) build numbers" >&2
  exit 1
fi
if [ "${DOCK_NAME}" != "XDial Debug" ] || [ "${DOCK_DISPLAY_NAME}" != "XDial Debug" ]; then
  echo "error: dock carrier name (${DOCK_NAME}/${DOCK_DISPLAY_NAME}) must match XDial Debug" >&2
  exit 1
fi
if [ ! -f "${SRC_APP}/Contents/Helpers/XDial Settings UI.app/Contents/Resources/SettingsDockIcon.icns" ]; then
  echo "error: missing SettingsDockIcon.icns in embedded Settings Dock carrier" >&2
  exit 1
fi

WAS_CONNECTED="false"
if [ -x "${CLI}" ]; then
  PREV_PHASE="$("${CLI}" --identity debug status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",{}).get("phase",""))' 2>/dev/null || true)"
  if [ "${PREV_PHASE}" = "connected" ] || [ "${PREV_PHASE}" = "connecting" ] || [ "${PREV_PHASE}" = "reasserting" ]; then
    WAS_CONNECTED="true"
  fi
fi

STAGE_APP="/Applications/.XDial Debug.app.staging-${NEW_BUILD}-$$"
BACKUP_APP="/tmp/XDial Debug.app.prev-$$"
trap 'rm -rf "${STAGE_APP}" "${BACKUP_APP}"' EXIT

/usr/bin/ditto "${SRC_APP}" "${STAGE_APP}"
/usr/bin/xattr -dr com.apple.quarantine "${STAGE_APP}" 2>/dev/null || true
/usr/bin/codesign --verify --deep --strict "${STAGE_APP}"

# Dismiss any running Settings Dock carrier for the debug identity
DOCK_PID="$(pgrep -f '/Applications/XDial Debug\.app/Contents/Helpers/XDial Settings UI\.app/' || true)"
if [ -n "${DOCK_PID}" ]; then
  kill -TERM "${DOCK_PID}" 2>/dev/null || true
fi

OLD_PID="$(pgrep -f '/Applications/XDial Debug\.app/Contents/MacOS/XDial Debug$' || true)"
if [ -n "${OLD_PID}" ]; then
  kill -TERM "${OLD_PID}" 2>/dev/null || true
  for _ in $(seq 1 30); do
    if ! kill -0 "${OLD_PID}" 2>/dev/null; then
      break
    fi
    sleep 0.2
  done
  if kill -0 "${OLD_PID}" 2>/dev/null; then
    kill -KILL "${OLD_PID}" 2>/dev/null || true
    sleep 0.2
  fi
fi

if [ -d "${DST_APP}" ]; then
  mv "${DST_APP}" "${BACKUP_APP}"
fi
mv "${STAGE_APP}" "${DST_APP}"

# Launch via NSWorkspace.OpenConfiguration (addsToRecentItems = false, activates = false, createsNewApplicationInstance = true)
"${LAUNCHER}" "${DST_APP}"

for _ in $(seq 1 40); do
  if "${CLI}" --identity debug status --json 2>/dev/null | grep -Fq "\"${NEW_BUILD}\""; then
    break
  fi
  sleep 0.5
done

for _ in $(seq 1 40); do
  if systemextensionsctl list 2>/dev/null | grep -F "com.kafeifei.xdial.debug.transparent-proxy (3.0.0/${NEW_BUILD})" | grep -Fq "[activated enabled]"; then
    break
  fi
  sleep 0.5
done

if [ "${WAS_CONNECTED}" = "true" ]; then
  sleep 1.5
  CUR_PHASE="$("${CLI}" --identity debug status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",{}).get("phase",""))' 2>/dev/null || true)"
  if [ "${CUR_PHASE}" != "connected" ]; then
    "${CLI}" --identity debug connect --json >/dev/null
  fi
fi

"${CLI}" --identity debug doctor >/dev/null
echo "Installed XDial Debug build ${NEW_BUILD} to ${DST_APP}"
