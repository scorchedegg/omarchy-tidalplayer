#!/usr/bin/env bash
# Uninstalls TIDAL Player: disables and removes the plugin (the widget), stops
# the daemon and removes its systemd unit, and deletes the session, playback
# state and runtime files. The shell owns this because it removes the widget —
# the CLI is a daemon client and never touches the plugin. It runs through
# `omarchy shell tidalplayer uninstall`, which opens a floating terminal so the
# confirmation prompt has a real TTY. `--yes` skips the prompt.
set -u

PLUGIN_ID="scorchedegg.tidalplayer"
SERVICE_NAME="omarchy-tidalplayer.service"
LEGACY_SERVICES=("omarchy-tidalplayerd.service" "omarchy-tidald.service")
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(dirname -- "$SCRIPT_DIR")"
PLUGIN_DIR_REAL="$(cd -- "$PLUGIN_DIR" && pwd -P)"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
STATE_BASE="${XDG_STATE_HOME:-$HOME/.local/state}"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID}"

escape_systemd_arg() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//%/%%}"
  printf '"%s"' "$s"
}

unit_expected_bin() {
  case "$1" in
    omarchy-tidalplayer.service) printf '%s' "bin/omarchy-tidalplayer" ;;
    omarchy-tidalplayerd.service) printf '%s' "bin/omarchy-tidalplayerd" ;;
    omarchy-tidald.service) printf '%s' "bin/omarchy-tidald" ;;
    *) return 1 ;;
  esac
}

unit_owned_by_install() {
  local unit="$1"
  local unit_path="$UNIT_DIR/$unit"
  [[ -f "$unit_path" && ! -L "$unit_path" ]] || return 1

  local rel_bin
  rel_bin="$(unit_expected_bin "$unit")" || return 1

  local cand quoted raw line matched=0
  local -a expected=()
  for cand in "$PLUGIN_DIR/$rel_bin" "$PLUGIN_DIR_REAL/$rel_bin"; do
    quoted="$(escape_systemd_arg "$cand")"
    expected+=("$quoted" "$cand")
  done

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" == ExecStart=* ]] || continue
    local rhs="${line#ExecStart=}"
    local line_ok=0
    for raw in "${expected[@]}"; do
      if [[ "$rhs" == "$raw" || "$rhs" == "$raw "* ]]; then
        line_ok=1
        break
      fi
    done
    if [[ "$line_ok" -eq 0 ]]; then
      return 1
    fi
    matched=1
  done <"$unit_path"

  [[ "$matched" -eq 1 ]]
}

if [[ "${1:-}" != "--yes" && "${1:-}" != "-y" ]]; then
  if [[ ! -t 0 ]]; then
    echo "refusing to uninstall without confirmation; pass --yes for a non-interactive run" >&2
    exit 1
  fi
  echo "This will:"
  echo "  - disable and remove the TIDAL Player plugin"
  echo "  - stop the daemon and remove its systemd unit"
  echo "  - delete your TIDAL session, queue, playhead, artwork and runtime files"
  read -r -p "Continue? [y/N] " answer
  case "${answer,,}" in
    y | yes) ;;
    *)
      echo "Uninstall cancelled."
      exit 0
      ;;
  esac
fi

# Stop and remove only systemd units owned by this installation. Never delete
# user-managed drop-in directories (*.d) or units pointing elsewhere.
foreign_service=0
removed_units=()
for unit in "$SERVICE_NAME" "${LEGACY_SERVICES[@]}"; do
  unit_path="$UNIT_DIR/$unit"
  if unit_owned_by_install "$unit"; then
    wants_link="$UNIT_DIR/default.target.wants/$unit"
    remove_wants=0
    if [[ -L "$wants_link" ]]; then
      unit_real="$(readlink -f "$unit_path" 2>/dev/null || true)"
      wants_real="$(readlink -f "$wants_link" 2>/dev/null || true)"
      if [[ -n "$unit_real" && "$wants_real" == "$unit_real" ]]; then
        remove_wants=1
      fi
    fi

    systemctl --user disable "$unit" >/dev/null 2>&1
    systemctl --user stop "$unit" >/dev/null 2>&1
    rm -f -- "$unit_path"
    if [[ "$remove_wants" -eq 1 ]]; then
      rm -f -- "$wants_link"
    fi
    removed_units+=("$unit")

    if [[ -d "$UNIT_DIR/$unit.d" ]]; then
      echo "Preserved user systemd drop-in directory: $UNIT_DIR/$unit.d"
    fi
  elif [[ -e "$unit_path" || -L "$unit_path" ]]; then
    echo "Skipped $unit (not owned by $PLUGIN_DIR)."
    if [[ "$unit" == "$SERVICE_NAME" ]]; then
      foreign_service=1
    fi
  elif [[ "$unit" == "$SERVICE_NAME" ]]; then
    load_state="$(systemctl --user show -p LoadState --value "$unit" 2>/dev/null || true)"
    if [[ "$load_state" == "loaded" ]]; then
      echo "Skipped $unit (managed outside $UNIT_DIR)."
      foreign_service=1
    fi
  fi
done

if [[ "${#removed_units[@]}" -gt 0 ]]; then
  systemctl --user daemon-reload >/dev/null 2>&1
  for unit in "${removed_units[@]}"; do
    systemctl --user reset-failed "$unit" >/dev/null 2>&1
  done
  echo "Removed the systemd unit."
fi

# Delete only this plugin's namespaced state and runtime directories, and only
# when no replacement service owns omarchy-tidalplayer.service.
if [[ "$foreign_service" -eq 1 ]]; then
  echo "Preserved state and runtime files because $SERVICE_NAME is managed outside $PLUGIN_DIR."
else
  state_dir="$STATE_BASE/$PLUGIN_ID"
  if [[ -d "$state_dir" && ! -L "$state_dir" ]]; then
    rm -rf -- "$state_dir"
  fi
  if [[ -d "$RUNTIME_DIR" && ! -L "$RUNTIME_DIR" ]]; then
    runtime_plugin_dir="$RUNTIME_DIR/$PLUGIN_ID"
    if [[ -d "$runtime_plugin_dir" && ! -L "$runtime_plugin_dir" ]]; then
      rm -rf -- "$runtime_plugin_dir"
    fi
  fi
  echo "Cleared the TIDAL session, queue, playback state and runtime files."
fi

# Disable, then remove, the plugin.
if omarchy plugin disable "$PLUGIN_ID" >/dev/null 2>&1 ||
  omarchy-shell shell setPluginEnabled "$PLUGIN_ID" false >/dev/null 2>&1; then
  echo "Disabled the plugin."
else
  echo "The plugin was already disabled or could not be disabled; continuing."
fi

if omarchy plugin remove "$PLUGIN_ID" --yes >/dev/null 2>&1; then
  echo "Removed the plugin."
elif [[ "$(basename -- "$PLUGIN_DIR")" == "$PLUGIN_ID" ]]; then
  # Fallback for a shell without the plugin CLI. Only touch a path whose
  # final component is this plugin's id.
  rm -rf -- "$PLUGIN_DIR"
  omarchy-shell shell rescanPlugins >/dev/null 2>&1
  echo "Removed the plugin directory."
else
  echo "The plugin directory could not be removed automatically."
fi

echo "TIDAL Player has been uninstalled."
