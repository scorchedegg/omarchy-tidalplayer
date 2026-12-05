#!/usr/bin/env bash
# Uninstalls TIDAL Player: disables and removes the plugin (the widget), stops
# the daemon and removes its systemd unit, and deletes the session, playback
# state and runtime files. The shell owns this because it removes the widget —
# the CLI is a daemon client and never touches the plugin. It runs through
# `omarchy shell tidalplayer uninstall`, which opens a floating terminal so the
# confirmation prompt has a real TTY. `--yes` skips the prompt.
set -u

strip_trailing_slashes() {
  local p="$1"
  while [[ "$p" != "/" && "$p" == */ ]]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

PLUGIN_ID="scorchedegg.tidalplayer"
SERVICE_NAME="omarchy-tidalplayer.service"
LEGACY_SERVICES=("omarchy-tidalplayerd.service" "omarchy-tidald.service")
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(dirname -- "$SCRIPT_DIR")"
PLUGIN_DIR_REAL="$(cd -- "$PLUGIN_DIR" && pwd -P)"
HOME_DIR="$(strip_trailing_slashes "${HOME:-}")"
CONFIG_BASE="$(strip_trailing_slashes "${XDG_CONFIG_HOME:-$HOME_DIR/.config}")"
DATA_BASE="$(strip_trailing_slashes "${XDG_DATA_HOME:-$HOME_DIR/.local/share}")"
UNIT_DIR="$CONFIG_BASE/systemd/user"
PLUGINS_DIR="$CONFIG_BASE/omarchy/plugins"
INSTALLED_PLUGIN_PATH="$PLUGINS_DIR/$PLUGIN_ID"
DEFAULT_PLUGINS_PATH="${HOME_DIR:+$HOME_DIR/.config/omarchy/plugins/$PLUGIN_ID}"
STATE_BASE="$(strip_trailing_slashes "${XDG_STATE_HOME:-$HOME_DIR/.local/state}")"
RUNTIME_DIR="$(strip_trailing_slashes "${XDG_RUNTIME_DIR:-/run/user/$UID}")"

# Systemd user unit search hierarchy (man systemd.unit), split by precedence
# relative to $UNIT_DIR ($XDG_CONFIG_HOME/systemd/user).
SYSTEMD_HIGHER_DIRS=(
  "$CONFIG_BASE/systemd/user.control"
  "$RUNTIME_DIR/systemd/user.control"
  "$RUNTIME_DIR/systemd/user.transient"
  "$RUNTIME_DIR/systemd/user.generator.early"
)
SYSTEMD_LOWER_DIRS=(
  "/etc/systemd/user"
  "$RUNTIME_DIR/systemd/user"
  "$RUNTIME_DIR/systemd/user.generator"
  "$DATA_BASE/systemd/user"
  "/usr/local/lib/systemd/user"
  "/usr/lib/systemd/user"
  "/lib/systemd/user"
  "$RUNTIME_DIR/systemd/user.generator.late"
)

trim_ws() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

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

execstart_rhs_matches() {
  local rhs="$1"
  shift
  local raw
  for raw in "$@"; do
    if [[ "$rhs" == "$raw" || "$rhs" == "$raw"[[:space:]]* ]]; then
      return 0
    fi
  done
  return 1
}

unit_path_matches_bin() {
  local candidate="$1"
  local rel_bin="$2"
  [[ -n "$candidate" ]] || return 1
  [[ ! -L "$PLUGIN_DIR_REAL/$rel_bin" ]] || return 1

  if [[ -e "$candidate" || -L "$candidate" ]]; then
    local cand_real
    cand_real="$(readlink -f "$candidate" 2>/dev/null || true)"
    [[ -n "$cand_real" && "$cand_real" == "$PLUGIN_DIR_REAL/$rel_bin" ]]
    return $?
  fi

  [[ "$candidate" == "$PLUGIN_DIR/$rel_bin" || "$candidate" == "$PLUGIN_DIR_REAL/$rel_bin" ]]
}

proc_exe_matches_bin() {
  local pid="$1"
  local rel_bin="$2"
  local proc_exe
  # /proc/<pid>/exe is already canonicalized by the kernel. Using readlink
  # (without -f) preserves paths with a " (deleted)" suffix from an in-place
  # upgrade while still failing closed if unreadable.
  proc_exe="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
  [[ -n "$proc_exe" ]] || return 1
  proc_exe="${proc_exe% (deleted)}"
  case "$proc_exe" in
    "$PLUGIN_DIR_REAL/$rel_bin" | \
    "$PLUGIN_DIR_REAL/${rel_bin}-x86_64" | \
    "$PLUGIN_DIR_REAL/${rel_bin}-aarch64")
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Parses a systemd unit or drop-in file, honoring comments, sections, whitespace
# around '=', and trailing-backslash continuations.
# mode=base   : requires at least one ExecStart matching expected, and rejects
#               any non-matching ExecStart or non-empty extra Exec* hook.
# mode=dropin : rejects any non-matching ExecStart, bare ExecStart= reset not
#               followed by a matching ExecStart, or non-empty extra Exec* hook.
parse_systemd_exec_file() {
  local mode="$1"
  local conf="$2"
  shift 2
  [[ -r "$conf" && -f "$conf" ]] || return 1

  local section="" matched=0 saw_reset=0 reset_matched=0
  local raw_line trimmed logical="" in_cont=0

  process_logical_line() {
    local line key val
    line="$(trim_ws "$1")"
    [[ -n "$line" ]] || return 0
    if [[ "$line" == \[*\] ]]; then
      section="$line"
      return 0
    fi
    # Non-section, non-comment line without '=' is malformed -> fail closed.
    [[ "$line" == *=* ]] || return 1
    key="$(trim_ws "${line%%=*}")"
    val="$(trim_ws "${line#*=}")"
    case "$key" in
      ExecCondition | ExecStartPre | ExecStartPost | ExecReload | ExecStop | ExecStopPost)
        [[ "$section" == "[Service]" ]] || return 1
        [[ -z "$val" ]] || return 1
        ;;
      ExecStart)
        [[ "$section" == "[Service]" ]] || return 1
        if [[ "$mode" == "base" ]]; then
          [[ -n "$val" ]] || return 1
          execstart_rhs_matches "$val" "$@" || return 1
          matched=1
        else
          if [[ -z "$val" ]]; then
            saw_reset=1
            reset_matched=0
          elif execstart_rhs_matches "$val" "$@"; then
            reset_matched=1
          else
            return 1
          fi
        fi
        ;;
    esac
    return 0
  }

  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    raw_line="${raw_line%$'\r'}"
    trimmed="$(trim_ws "$raw_line")"
    if [[ "$in_cont" -eq 0 ]]; then
      if [[ -z "$trimmed" || "$trimmed" == \#* || "$trimmed" == \;* ]]; then
        continue
      fi
      logical="$raw_line"
    else
      if [[ "$trimmed" == \#* || "$trimmed" == \;* ]]; then
        continue
      fi
      logical="$logical $raw_line"
    fi

    if [[ "$raw_line" == *\\ ]]; then
      logical="${logical%\\}"
      in_cont=1
      continue
    fi

    in_cont=0
    process_logical_line "$logical" "$@" || return 1
    logical=""
  done <"$conf"

  if [[ "$in_cont" -eq 1 && -n "$logical" ]]; then
    process_logical_line "$logical" "$@" || return 1
  fi

  if [[ "$mode" == "base" ]]; then
    [[ "$matched" -eq 1 ]]
  else
    [[ "$saw_reset" -eq 0 || "$reset_matched" -eq 1 ]]
  fi
}

dropin_file_allows_ownership() {
  local conf="$1"
  shift
  parse_systemd_exec_file dropin "$conf" "$@"
}

check_dropin_dir() {
  local dropin_dir="$1"
  shift
  if [[ ! -e "$dropin_dir" && ! -L "$dropin_dir" ]]; then
    return 0
  fi
  # Fail closed if a drop-in directory is unreadable or replaced by a non-dir.
  [[ -d "$dropin_dir" && -r "$dropin_dir" && -x "$dropin_dir" ]] || return 1
  local conf
  for conf in "$dropin_dir"/*.conf; do
    [[ -e "$conf" || -L "$conf" ]] || continue
    dropin_file_allows_ownership "$conf" "$@" || return 1
  done
  return 0
}

check_systemd_dropin_paths() {
  local raw="$1"
  shift
  if [[ -e "$raw" || -L "$raw" ]]; then
    dropin_file_allows_ownership "$raw" "$@"
    return $?
  fi

  # Systemd separates multiple DropInPaths with a single space, and every entry
  # is an absolute path beginning with '/'.
  local rest="$raw" part
  while [[ -n "$rest" ]]; do
    if [[ "$rest" == *" /"* ]]; then
      part="${rest%% /*}"
      rest="/${rest#* /}"
    else
      part="$rest"
      rest=""
    fi
    dropin_file_allows_ownership "$part" "$@" || return 1
  done
  return 0
}

has_higher_priority_unit_file() {
  local unit="$1"
  local dir
  for dir in "${SYSTEMD_HIGHER_DIRS[@]}"; do
    if [[ -e "$dir/$unit" || -L "$dir/$unit" ]]; then
      return 0
    fi
  done
  return 1
}

has_external_unit_file() {
  local unit="$1"
  local dir
  for dir in "${SYSTEMD_HIGHER_DIRS[@]}" "${SYSTEMD_LOWER_DIRS[@]}"; do
    if [[ -e "$dir/$unit" || -L "$dir/$unit" ]]; then
      return 0
    fi
  done
  return 1
}

SD_LOAD_STATE=""
SD_ACTIVE_STATE=""
SD_SUB_STATE=""
SD_FRAGMENT_PATH=""
SD_DROPIN_PATHS=""
SD_MAIN_PID=""
SD_EXEC_START=()
SD_EXTRA_EXEC=0

query_systemd_unit() {
  local unit="$1"
  SD_LOAD_STATE=""
  SD_ACTIVE_STATE=""
  SD_SUB_STATE=""
  SD_FRAGMENT_PATH=""
  SD_DROPIN_PATHS=""
  SD_MAIN_PID=""
  SD_EXEC_START=()
  SD_EXTRA_EXEC=0

  command -v systemctl >/dev/null 2>&1 || return 1

  local output
  output="$(systemctl --user show --no-pager \
    -p LoadState \
    -p ActiveState \
    -p SubState \
    -p FragmentPath \
    -p DropInPaths \
    -p MainPID \
    -p ExecStart \
    -p ExecCondition \
    -p ExecStartPre \
    -p ExecStartPost \
    -p ExecReload \
    -p ExecStop \
    -p ExecStopPost \
    -- "$unit" 2>/dev/null)" || return 1

  local line key val
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      LoadState) SD_LOAD_STATE="$val" ;;
      ActiveState) SD_ACTIVE_STATE="$val" ;;
      SubState) SD_SUB_STATE="$val" ;;
      FragmentPath) SD_FRAGMENT_PATH="$val" ;;
      DropInPaths) SD_DROPIN_PATHS="$val" ;;
      MainPID) SD_MAIN_PID="$val" ;;
      ExecStart)
        [[ -n "$val" ]] && SD_EXEC_START+=("$val")
        ;;
      ExecCondition | ExecStartPre | ExecStartPost | ExecReload | ExecStop | ExecStopPost)
        [[ -n "$val" ]] && SD_EXTRA_EXEC=1
        ;;
    esac
  done <<<"$output"

  [[ -n "$SD_LOAD_STATE" && -n "$SD_ACTIVE_STATE" && -n "$SD_SUB_STATE" ]] || return 1
  [[ "$SD_MAIN_PID" =~ ^[0-9]+$ ]] || return 1
  return 0
}

unit_owned_by_install() {
  local unit="$1"
  local unit_path="$UNIT_DIR/$unit"
  [[ -f "$unit_path" && ! -L "$unit_path" ]] || return 1

  local rel_bin
  rel_bin="$(unit_expected_bin "$unit")" || return 1

  # Fail closed if this installation's bin directory or daemon binary was replaced by a symlink.
  local bin_cand
  for bin_cand in \
    "$PLUGIN_DIR_REAL/bin" \
    "$PLUGIN_DIR_REAL/$rel_bin" \
    "$PLUGIN_DIR_REAL/${rel_bin}-x86_64" \
    "$PLUGIN_DIR_REAL/${rel_bin}-aarch64"; do
    [[ ! -L "$bin_cand" ]] || return 1
  done

  local cand quoted unquoted_esc
  local -a expected=()
  for cand in "$PLUGIN_DIR/$rel_bin" "$PLUGIN_DIR_REAL/$rel_bin"; do
    quoted="$(escape_systemd_arg "$cand")"
    unquoted_esc="${cand//%/%%}"
    expected+=("$quoted" "$unquoted_esc")
  done

  # 1. Verify the base unit file points exclusively to this installation and
  #    defines no extra Exec* lifecycle hooks.
  parse_systemd_exec_file base "$unit_path" "${expected[@]}" || return 1

  # 2. Verify no higher-precedence systemd directory shadows this unit and no
  #    on-disk drop-in overrides ExecStart or adds extra Exec* hooks.
  if has_higher_priority_unit_file "$unit"; then
    return 1
  fi
  local dir
  for dir in "${SYSTEMD_HIGHER_DIRS[@]}" "$UNIT_DIR" "${SYSTEMD_LOWER_DIRS[@]}"; do
    check_dropin_dir "$dir/$unit.d" "${expected[@]}" || return 1
    check_dropin_dir "$dir/service.d" "${expected[@]}" || return 1
  done

  # 3. Verify systemd's effective unit state. Fail closed if systemd cannot be
  #    queried or reports anything other than a loaded unit owned by this
  #    installation (for example bad-setting, error, masked, merged, or
  #    not-found while a replacement daemon may still be active).
  query_systemd_unit "$unit" || return 1
  [[ "$SD_LOAD_STATE" == "loaded" ]] || return 1
  [[ "$SD_EXTRA_EXEC" -eq 0 ]] || return 1

  local unit_real frag_real
  unit_real="$(readlink -f "$unit_path" 2>/dev/null || true)"
  frag_real="$(readlink -f "$SD_FRAGMENT_PATH" 2>/dev/null || true)"
  [[ -n "$unit_real" && -n "$frag_real" && "$frag_real" == "$unit_real" ]] || return 1

  if [[ -n "$SD_DROPIN_PATHS" ]]; then
    check_systemd_dropin_paths "$SD_DROPIN_PATHS" "${expected[@]}" || return 1
  fi

  [[ "${#SD_EXEC_START[@]}" -gt 0 ]] || return 1
  local eff_line rest eff_path
  for eff_line in "${SD_EXEC_START[@]}"; do
    rest="${eff_line#\{ path=}"
    [[ "$rest" != "$eff_line" ]] || return 1
    eff_path="${rest%% ; *}"
    unit_path_matches_bin "$eff_path" "$rel_bin" || return 1
  done

  if [[ "$SD_MAIN_PID" =~ ^[1-9][0-9]*$ ]]; then
    proc_exe_matches_bin "$SD_MAIN_PID" "$rel_bin" || return 1
  else
    # Without a MainPID we cannot verify an active process; only allow dead/failed units.
    [[ "$SD_ACTIVE_STATE" == "inactive" || "$SD_ACTIVE_STATE" == "failed" ]] || return 1
    [[ "$SD_SUB_STATE" == "dead" || "$SD_SUB_STATE" == "failed" ]] || return 1
  fi

  return 0
}

socket_has_listener() {
  local sock="$1"
  [[ -S "$sock" ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$sock" <<'PY' >/dev/null 2>&1
import errno, socket, sys

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(0.5)
try:
    sock.connect(sys.argv[1])
    sys.exit(0)
except OSError as exc:
    if exc.errno in (errno.ECONNREFUSED, errno.ENOENT):
        sys.exit(1)
    # Permission error, timeout, or socket type mismatch: fail closed.
    sys.exit(0)
finally:
    sock.close()
PY
    return $?
  fi
  # Without python3 to probe, fail closed if a socket file exists.
  return 0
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

# Stop and remove only systemd units verified as owned by this installation.
# Never delete user-managed drop-in directories (*.d), symlinks pointing
# elsewhere, or units whose effective configuration or running process cannot be
# confirmed as ours.
preserve_state=0
preserve_state_reason=""
removed_units=()
for unit in "$SERVICE_NAME" "${LEGACY_SERVICES[@]}"; do
  unit_path="$UNIT_DIR/$unit"
  if [[ -e "$unit_path" || -L "$unit_path" ]]; then
    if unit_owned_by_install "$unit"; then
      unit_real="$(readlink -f "$unit_path" 2>/dev/null || true)"
      owned_links=()
      for link in "$UNIT_DIR"/*.wants/"$unit" "$UNIT_DIR"/*.requires/"$unit"; do
        [[ -L "$link" ]] || continue
        link_real="$(readlink -f "$link" 2>/dev/null || true)"
        if [[ -n "$unit_real" && "$link_real" == "$unit_real" ]]; then
          owned_links+=("$link")
        fi
      done

      if ! systemctl --user stop "$unit" >/dev/null 2>&1; then
        echo "Could not stop $unit; leaving unit intact."
        if [[ "$unit" == "$SERVICE_NAME" ]]; then
          preserve_state=1
          preserve_state_reason="$SERVICE_NAME could not be stopped"
        fi
        continue
      fi

      if ! query_systemd_unit "$unit" ||
        [[ "$SD_MAIN_PID" != "0" ]] ||
        [[ "$SD_ACTIVE_STATE" != "inactive" && "$SD_ACTIVE_STATE" != "failed" ]] ||
        [[ "$SD_SUB_STATE" != "dead" && "$SD_SUB_STATE" != "failed" ]]; then
        echo "$unit is still active or could not be verified after stop; leaving unit intact."
        if [[ "$unit" == "$SERVICE_NAME" ]]; then
          preserve_state=1
          preserve_state_reason="$SERVICE_NAME could not be confirmed stopped"
        fi
        continue
      fi

      rm -f -- "$unit_path"
      if [[ "${#owned_links[@]}" -gt 0 ]]; then
        rm -f -- "${owned_links[@]}"
      fi
      removed_units+=("$unit")

      if [[ -d "$UNIT_DIR/$unit.d" ]]; then
        echo "Preserved user systemd drop-in directory: $UNIT_DIR/$unit.d"
      fi
    else
      echo "Skipped $unit (not verified as owned by $PLUGIN_DIR)."
      if [[ "$unit" == "$SERVICE_NAME" ]]; then
        preserve_state=1
        preserve_state_reason="$SERVICE_NAME is managed outside $PLUGIN_DIR or could not be verified"
      fi
    fi
  elif [[ "$unit" == "$SERVICE_NAME" ]]; then
    if ! query_systemd_unit "$unit"; then
      echo "Skipped $unit (could not query systemd user state)."
      preserve_state=1
      preserve_state_reason="systemd state for $SERVICE_NAME could not be verified"
    elif [[ "$SD_LOAD_STATE" != "not-found" ]] ||
      [[ "$SD_ACTIVE_STATE" != "inactive" ]] ||
      [[ "$SD_SUB_STATE" != "dead" ]] ||
      [[ "$SD_MAIN_PID" != "0" ]] ||
      [[ -n "$SD_FRAGMENT_PATH" ]] ||
      [[ -n "$SD_DROPIN_PATHS" ]] ||
      has_external_unit_file "$unit"; then
      echo "Skipped $unit (managed outside $UNIT_DIR or still active in systemd)."
      preserve_state=1
      preserve_state_reason="$SERVICE_NAME is managed outside $PLUGIN_DIR or still active"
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

# Determine whether this script belongs to the installed plugin under
# $PLUGINS_DIR/$PLUGIN_ID (either directly or as the target of a symlink there).
is_installed_plugin=0
if [[ "$PLUGIN_DIR" == "$INSTALLED_PLUGIN_PATH" ]]; then
  is_installed_plugin=1
elif [[ -e "$INSTALLED_PLUGIN_PATH" || -L "$INSTALLED_PLUGIN_PATH" ]]; then
  installed_real="$(readlink -f "$INSTALLED_PLUGIN_PATH" 2>/dev/null || true)"
  if [[ -n "$installed_real" && "$installed_real" == "$PLUGIN_DIR_REAL" ]]; then
    is_installed_plugin=1
  fi
fi

# Delete only this plugin's namespaced state and runtime directories, and only
# when no replacement/unverified service owns omarchy-tidalplayer.service, no
# live daemon is still listening on the runtime socket, and no separate
# installation occupies $INSTALLED_PLUGIN_PATH.
runtime_plugin_dir="$RUNTIME_DIR/$PLUGIN_ID"
if [[ "$preserve_state" -eq 0 ]] && socket_has_listener "$runtime_plugin_dir/daemon.sock"; then
  preserve_state=1
  preserve_state_reason="a live daemon is still listening on $runtime_plugin_dir/daemon.sock"
fi
if [[ "$preserve_state" -eq 0 && "$is_installed_plugin" -eq 0 ]]; then
  if [[ -e "$INSTALLED_PLUGIN_PATH" || -L "$INSTALLED_PLUGIN_PATH" ]]; then
    preserve_state=1
    preserve_state_reason="another installation exists at $INSTALLED_PLUGIN_PATH"
  elif [[ -n "$DEFAULT_PLUGINS_PATH" && ( -e "$DEFAULT_PLUGINS_PATH" || -L "$DEFAULT_PLUGINS_PATH" ) ]]; then
    default_real="$(readlink -f "$DEFAULT_PLUGINS_PATH" 2>/dev/null || true)"
    if [[ -z "$default_real" || "$default_real" != "$PLUGIN_DIR_REAL" ]]; then
      preserve_state=1
      preserve_state_reason="another installation exists at $DEFAULT_PLUGINS_PATH"
    fi
  fi
fi

if [[ "$preserve_state" -eq 1 ]]; then
  echo "Preserved state and runtime files because $preserve_state_reason."
else
  state_dir="$STATE_BASE/$PLUGIN_ID"
  cleared_any=0
  if [[ -L "$state_dir" ]]; then
    echo "Preserved symlinked state directory: $state_dir"
  elif [[ -d "$state_dir" ]]; then
    rm -rf -- "$state_dir"
    cleared_any=1
  fi
  if [[ -d "$RUNTIME_DIR" && ! -L "$RUNTIME_DIR" ]]; then
    if [[ -L "$runtime_plugin_dir" ]]; then
      echo "Preserved symlinked runtime directory: $runtime_plugin_dir"
    elif [[ -d "$runtime_plugin_dir" ]]; then
      rm -rf -- "$runtime_plugin_dir"
      cleared_any=1
    fi
  fi
  if [[ "$cleared_any" -eq 1 ]]; then
    echo "Cleared the TIDAL session, queue, playback state and runtime files."
  fi
fi

# Disable and remove the plugin only if this script belongs to the installed
# plugin under $PLUGINS_DIR/$PLUGIN_ID. Never delete an arbitrary checkout
# outside the plugins directory or follow a plugin symlink to delete its target.
if [[ "$is_installed_plugin" -eq 1 ]]; then
  if omarchy plugin disable "$PLUGIN_ID" >/dev/null 2>&1 ||
    omarchy-shell shell setPluginEnabled "$PLUGIN_ID" false >/dev/null 2>&1; then
    echo "Disabled the plugin."
  else
    echo "The plugin was already disabled or could not be disabled; continuing."
  fi

  # omarchy-plugin-remove operates on $HOME/.config/omarchy/plugins/$PLUGIN_ID.
  # Only invoke it when that path refers to this same installation.
  use_omarchy_remove=0
  if [[ -n "$DEFAULT_PLUGINS_PATH" ]]; then
    if [[ "$INSTALLED_PLUGIN_PATH" == "$DEFAULT_PLUGINS_PATH" ]]; then
      use_omarchy_remove=1
    elif [[ -e "$DEFAULT_PLUGINS_PATH" || -L "$DEFAULT_PLUGINS_PATH" ]]; then
      default_real="$(readlink -f "$DEFAULT_PLUGINS_PATH" 2>/dev/null || true)"
      if [[ -n "$default_real" && "$default_real" == "$PLUGIN_DIR_REAL" ]]; then
        use_omarchy_remove=1
      fi
    fi
  fi

  if [[ -L "$INSTALLED_PLUGIN_PATH" ]]; then
    rm -f -- "$INSTALLED_PLUGIN_PATH"
    omarchy-shell shell rescanPlugins >/dev/null 2>&1
    echo "Removed the plugin symlink (preserved target $PLUGIN_DIR_REAL)."
  elif [[ "$use_omarchy_remove" -eq 1 ]] && omarchy plugin remove "$PLUGIN_ID" --yes >/dev/null 2>&1; then
    echo "Removed the plugin."
  elif [[ -d "$INSTALLED_PLUGIN_PATH" && ! -L "$INSTALLED_PLUGIN_PATH" ]]; then
    rm -rf -- "$INSTALLED_PLUGIN_PATH"
    omarchy-shell shell rescanPlugins >/dev/null 2>&1
    echo "Removed the plugin directory."
  else
    echo "The plugin directory could not be removed automatically."
  fi
else
  echo "Skipped removing plugin directory ($PLUGIN_DIR is not installed at $INSTALLED_PLUGIN_PATH)."
fi

echo "TIDAL Player has been uninstalled."
