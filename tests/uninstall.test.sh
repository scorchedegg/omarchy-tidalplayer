#!/usr/bin/env bash
# Hermetic regression tests for scripts/uninstall.sh ownership and safety guards.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_SCRIPT="$REPO_ROOT/scripts/uninstall.sh"
TMP_ROOT="$(mktemp -d)"
BG_PIDS=()
cleanup() {
  local pid
  for pid in "${BG_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" >/dev/null 2>&1 || true
  done
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_exists() {
  [[ -e "$1" || -L "$1" ]] || fail "expected path to exist: $1"
}

assert_missing() {
  [[ ! -e "$1" && ! -L "$1" ]] || fail "expected path to be removed: $1"
}

make_sandbox() {
  local name="$1"
  local config_rel="${2:-config}"
  local box="$TMP_ROOT/$name"
  local cfg="$box/$config_rel"
  local pdir="$cfg/omarchy/plugins/scorchedegg.tidalplayer"
  mkdir -p \
    "$box/bin" \
    "$box/home" \
    "$box/stub_state" \
    "$cfg/systemd/user/default.target.wants" \
    "$box/data" \
    "$box/state" \
    "$box/runtime" \
    "$pdir/scripts" \
    "$pdir/bin"
  cp "$SRC_SCRIPT" "$pdir/scripts/uninstall.sh"
  chmod +x "$pdir/scripts/uninstall.sh"

  cat <<'STUB' > "$box/bin/systemctl"
#!/usr/bin/env bash
echo "systemctl $*" >> "$STUB_LOG"

if [[ "${1:-}" == "--user" && "${2:-}" == "stop" ]]; then
  unit="${@: -1}"
  if [[ "${FAKE_SYSTEMCTL_STOP_FAIL:-0}" == "1" ]]; then
    exit 1
  fi
  if [[ "${FAKE_STUCK_ACTIVE:-0}" != "1" ]]; then
    : > "$STUB_STATE_DIR/stopped.$unit"
  fi
  exit 0
fi

if [[ "${1:-}" == "--user" && "${2:-}" == "show" ]]; then
  if [[ "${FAKE_SYSTEMCTL_SHOW_FAIL:-0}" == "1" ]]; then
    exit 1
  fi
  unit="${@: -1}"
  unit_dir="$XDG_CONFIG_HOME/systemd/user"
  unit_file="$unit_dir/$unit"

  stopped=0
  if [[ -e "$STUB_STATE_DIR/stopped.$unit" ]]; then
    stopped=1
  fi

  target_unit="${FAKE_TARGET_UNIT:-omarchy-tidalplayer.service}"
  if [[ "$unit" == "$target_unit" ]]; then
    load_state="${FAKE_LOAD_STATE:-}"
    active_state="${FAKE_ACTIVE_STATE:-}"
    sub_state="${FAKE_SUB_STATE:-}"
    fragment_path="${FAKE_FRAGMENT_PATH:-}"
    dropin_paths="${FAKE_DROPIN_PATHS:-}"
    main_pid="${FAKE_MAIN_PID:-}"
    exec_start="${FAKE_EXEC_START:-}"
    extra_exec="${FAKE_EXTRA_EXEC_LINE:-}"
  else
    load_state=""
    active_state=""
    sub_state=""
    fragment_path=""
    dropin_paths=""
    main_pid=""
    exec_start=""
    extra_exec=""
  fi

  if [[ -f "$unit_file" && ! -L "$unit_file" ]]; then
    : "${load_state:=loaded}"
    : "${fragment_path:=$unit_file}"
    if [[ -z "$dropin_paths" && -d "$unit_file.d" ]]; then
      for conf in "$unit_file.d"/*.conf; do
        [[ -e "$conf" || -L "$conf" ]] || continue
        dropin_paths="${dropin_paths:+$dropin_paths }$conf"
      done
    fi
    if [[ -z "$exec_start" ]]; then
      while IFS= read -r line; do
        if [[ "$line" == ExecStart=* ]]; then
          rhs="${line#ExecStart=}"
          if [[ "$rhs" == \"*\"* ]]; then
            rest="${rhs#\"}"
            path="${rest%%\"*}"
            path="${path//%%/%}"
          else
            path="${rhs%% *}"
            path="${path//%%/%}"
          fi
          exec_start="{ path=$path ; argv[]=$path ; ignore_errors=no }"
          break
        fi
      done < "$unit_file"
    fi
  else
    : "${load_state:=not-found}"
  fi

  if [[ "$stopped" -eq 1 ]]; then
    active_state="inactive"
    sub_state="dead"
    main_pid="0"
  else
    : "${active_state:=inactive}"
    : "${sub_state:=dead}"
    : "${main_pid:=0}"
  fi

  printf 'LoadState=%s\n' "$load_state"
  printf 'ActiveState=%s\n' "$active_state"
  printf 'SubState=%s\n' "$sub_state"
  printf 'FragmentPath=%s\n' "$fragment_path"
  printf 'DropInPaths=%s\n' "$dropin_paths"
  printf 'MainPID=%s\n' "$main_pid"
  if [[ -n "$exec_start" ]]; then
    while IFS= read -r el; do
      [[ -n "$el" ]] && printf 'ExecStart=%s\n' "$el"
    done <<< "$exec_start"
  fi
  if [[ -n "$extra_exec" ]]; then
    printf '%s\n' "$extra_exec"
  fi
  exit 0
fi

exit 0
STUB
  cat <<'STUB' > "$box/bin/omarchy"
#!/usr/bin/env bash
echo "omarchy $*" >> "$STUB_LOG"
exit 1
STUB
  cat <<'STUB' > "$box/bin/omarchy-shell"
#!/usr/bin/env bash
echo "omarchy-shell $*" >> "$STUB_LOG"
exit 0
STUB
  chmod +x "$box/bin/systemctl" "$box/bin/omarchy" "$box/bin/omarchy-shell"
  printf '%s' "$box"
}

run_uninstall() {
  local box="$1"
  local config_rel="${2:-config}"
  local script_override="${3:-}"
  local cfg="$box/$config_rel"
  local script_path="${script_override:-$cfg/omarchy/plugins/scorchedegg.tidalplayer/scripts/uninstall.sh}"
  PATH="$box/bin:$PATH" \
    HOME="$box/home" \
    XDG_CONFIG_HOME="$cfg" \
    XDG_DATA_HOME="$box/data" \
    XDG_STATE_HOME="$box/state" \
    XDG_RUNTIME_DIR="$box/runtime" \
    STUB_LOG="$box/calls.log" \
    STUB_STATE_DIR="$box/stub_state" \
    bash "$script_path" --yes >/dev/null
}

# 1. Owned active unit (verified via real /proc/<pid>/exe matching arch binary) + owned inactive legacy unit + harmless drop-in.
box="$(make_sandbox owned)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cp "$(command -v sleep)" "$pdir/bin/omarchy-tidalplayer-x86_64"
"$pdir/bin/omarchy-tidalplayer-x86_64" 60 &
owned_pid=$!
BG_PIDS+=("$owned_pid")

cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
ln -s "$box/config/systemd/user/omarchy-tidalplayer.service" \
  "$box/config/systemd/user/default.target.wants/omarchy-tidalplayer.service"
mkdir -p "$box/config/systemd/user/omarchy-tidalplayer.service.d"
cat <<'DROPIN' > "$box/config/systemd/user/omarchy-tidalplayer.service.d/override.conf"
[Service]
Environment=RUST_LOG=debug
DROPIN

cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayerd.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayerd"
UNIT
mkdir -p "$box/config/systemd/user/omarchy-tidalplayerd.service.d"
echo "[Service]" > "$box/config/systemd/user/omarchy-tidalplayerd.service.d/override.conf"

mkdir -p \
  "$box/state/scorchedegg.tidalplayer" \
  "$box/state/omarchy-tidal" \
  "$box/runtime/scorchedegg.tidalplayer" \
  "$box/runtime/omarchy-tidalplayer-other" \
  "$box/runtime/omarchy-tidal-custom"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/state/omarchy-tidal/keep.txt"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
touch "$box/runtime/omarchy-tidalplayer-other/keep"
touch "$box/runtime/omarchy-tidal-custom/keep"

FAKE_ACTIVE_STATE="active" FAKE_SUB_STATE="running" FAKE_MAIN_PID="$owned_pid" \
  run_uninstall "$box"
kill "$owned_pid" >/dev/null 2>&1 || true

assert_missing "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_missing "$box/config/systemd/user/default.target.wants/omarchy-tidalplayer.service"
assert_missing "$box/config/systemd/user/omarchy-tidalplayerd.service"
assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service.d/override.conf"
assert_exists "$box/config/systemd/user/omarchy-tidalplayerd.service.d/override.conf"
assert_missing "$box/state/scorchedegg.tidalplayer"
assert_missing "$box/runtime/scorchedegg.tidalplayer"
assert_exists "$box/state/omarchy-tidal/keep.txt"
assert_exists "$box/runtime/omarchy-tidalplayer-other/keep"
assert_exists "$box/runtime/omarchy-tidal-custom/keep"
assert_missing "$pdir"
grep -q "systemctl --user stop omarchy-tidalplayer.service" "$box/calls.log" || fail "expected stop for owned unit"
grep -q "systemctl --user daemon-reload" "$box/calls.log" || fail "expected daemon-reload"
if grep -q "omarchy-tidald.service" "$box/calls.log"; then
  fail "queried or uninstalled absent legacy unit omarchy-tidald.service"
fi

# 2. Replacement service and foreign legacy unit are never stopped/removed, and state/runtime are preserved.
box="$(make_sandbox foreign)"
cat <<'UNIT' > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="/opt/replacement/bin/omarchy-tidalplayer" daemon
UNIT
cat <<'UNIT' > "$box/config/systemd/user/omarchy-tidald.service"
[Service]
ExecStart="/usr/local/bin/omarchy-tidald"
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/config/systemd/user/omarchy-tidald.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped a foreign service"
fi
if grep -q "systemctl --user daemon-reload" "$box/calls.log"; then
  fail "ran daemon-reload when no owned units were removed"
fi

# 3. Replacement service loaded outside UNIT_DIR protects state/runtime.
box="$(make_sandbox external_unit)"
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="loaded" run_uninstall "$box"

assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped an externally loaded service"
fi

# 4. Symlinked unit, state, and runtime directories are never deleted or followed.
box="$(make_sandbox symlinks)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
mkdir -p "$box/external_state" "$box/external_runtime"
touch "$box/external_state/important.json" "$box/external_runtime/sock"
cat <<UNIT > "$box/external_unit.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
ln -s "$box/external_unit.service" "$box/config/systemd/user/omarchy-tidalplayer.service"
ln -s "$box/external_state" "$box/state/scorchedegg.tidalplayer"
ln -s "$box/external_runtime" "$box/runtime/scorchedegg.tidalplayer"

run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/external_unit.service"
assert_exists "$box/state/scorchedegg.tidalplayer"
assert_exists "$box/external_state/important.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer"
assert_exists "$box/external_runtime/sock"

# 5. Plugin and config paths with spaces and '%' match cli.rs escaping, including drop-in paths with spaces.
box="$(make_sandbox special "my %dir/config")"
pdir="$box/my %dir/config/omarchy/plugins/scorchedegg.tidalplayer"
escaped="${pdir//%/%%}"
cat <<UNIT > "$box/my %dir/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$escaped/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/my %dir/config/systemd/user/omarchy-tidalplayer.service.d"
cat <<'DROPIN' > "$box/my %dir/config/systemd/user/omarchy-tidalplayer.service.d/10-env.conf"
[Service]
Environment=RUST_LOG=info
DROPIN
run_uninstall "$box" "my %dir/config"
assert_missing "$box/my %dir/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/my %dir/config/systemd/user/omarchy-tidalplayer.service.d/10-env.conf"
assert_missing "$pdir"

# 6. Drop-in overriding ExecStart with whitespace around '=' and line continuation protects replacement daemon.
box="$(make_sandbox dropin_override)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/config/systemd/user/omarchy-tidalplayer.service.d"
cat <<'DROPIN' > "$box/config/systemd/user/omarchy-tidalplayer.service.d/override.conf"
[Service]
  ExecStart =
  ExecStart = \
    /opt/replacement/bin/omarchy-tidalplayer daemon
DROPIN
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service.d/override.conf"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service whose drop-in overrides ExecStart"
fi

# 7. Drop-in adding custom ExecStartPost hook protects user-modified service and state/runtime.
box="$(make_sandbox dropin_hook)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/config/systemd/user/omarchy-tidalplayer.service.d"
cat <<'DROPIN' > "$box/config/systemd/user/omarchy-tidalplayer.service.d/hook.conf"
[Service]
ExecStartPost=/usr/local/bin/my-hook
DROPIN
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service with custom ExecStartPost drop-in"
fi

# 8. Effective systemd ExecStart from an external drop-in protects replacement daemon and state/runtime.
box="$(make_sandbox effective_override)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="loaded" \
  FAKE_FRAGMENT_PATH="$box/config/systemd/user/omarchy-tidalplayer.service" \
  FAKE_EXEC_START="{ path=/opt/replacement/bin/omarchy-tidalplayer ; argv[]=/opt/replacement/bin/omarchy-tidalplayer daemon ; ignore_errors=no }" \
  run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service whose effective systemd ExecStart points elsewhere"
fi

# 9. Effective FragmentPath shadowed outside UNIT_DIR protects replacement service and state/runtime.
box="$(make_sandbox shadowed_fragment)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="loaded" \
  FAKE_FRAGMENT_PATH="/run/user/1000/systemd/user/omarchy-tidalplayer.service" \
  FAKE_EXEC_START="{ path=$pdir/bin/omarchy-tidalplayer ; argv[]=$pdir/bin/omarchy-tidalplayer daemon ; ignore_errors=no }" \
  run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service shadowed by external FragmentPath"
fi

# 10. Active replacement daemon whose unit became invalid (LoadState=bad-setting) is never stopped and state/runtime preserved.
box="$(make_sandbox invalid_config_active)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="bad-setting" \
  FAKE_ACTIVE_STATE="active" \
  FAKE_SUB_STATE="running" \
  FAKE_MAIN_PID="$$" \
  run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service with LoadState=bad-setting"
fi

# 11. Failed systemctl query fails closed both when unit file exists and when absent.
box="$(make_sandbox query_fail_with_unit)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_SYSTEMCTL_SHOW_FAIL=1 run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service when systemctl show failed"
fi

box="$(make_sandbox query_fail_no_unit)"
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_SYSTEMCTL_SHOW_FAIL=1 run_uninstall "$box"

assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

# 12. LoadState=not-found fails closed when unit file exists on disk OR when service is still active.
box="$(make_sandbox not_found_with_unit)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="not-found" run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service when LoadState=not-found"
fi

box="$(make_sandbox not_found_but_active)"
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="not-found" FAKE_ACTIVE_STATE="active" FAKE_SUB_STATE="running" FAKE_MAIN_PID="$$" \
  run_uninstall "$box"

assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

# 13. Masked unit (LoadState=masked) fails closed and preserves unit/state/runtime.
box="$(make_sandbox masked_unit)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_LOAD_STATE="masked" run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped masked service"
fi

# 14. Loaded unit pointing to our binary but with a foreign running MainPID fails closed.
box="$(make_sandbox foreign_main_pid)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_ACTIVE_STATE="active" FAKE_SUB_STATE="running" FAKE_MAIN_PID="$$" \
  run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service with foreign MainPID"
fi

# 15. Active unit with MainPID=0 (e.g. Type=oneshot RemainAfterExit=yes) fails closed.
box="$(make_sandbox active_zero_pid)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_ACTIVE_STATE="active" FAKE_SUB_STATE="exited" FAKE_MAIN_PID="0" \
  run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped active service with MainPID=0"
fi

# 16. Symlinked plugin binary fails closed even when unit is inactive.
box="$(make_sandbox symlink_bin)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
ln -s /bin/true "$pdir/bin/omarchy-tidalplayer-x86_64"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service whose binary was replaced by a symlink"
fi

# 17. Unloaded external unit file in another systemd search path protects state/runtime.
box="$(make_sandbox external_unloaded_unit)"
mkdir -p "$box/runtime/systemd/user" "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/runtime/systemd/user/omarchy-tidalplayer.service"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

run_uninstall "$box"

assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

# 18. Live non-systemd daemon listening on daemon.sock protects state/runtime.
box="$(make_sandbox live_socket_daemon)"
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
sock_path="$box/runtime/scorchedegg.tidalplayer/daemon.sock"
python3 - "$sock_path" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(5)
time.sleep(30)
PY
sock_pid=$!
BG_PIDS+=("$sock_pid")
for _ in $(seq 1 50); do
  [[ -S "$sock_path" ]] && break
  sleep 0.05
done
[[ -S "$sock_path" ]] || fail "failed to create test unix socket listener"

run_uninstall "$box"
kill "$sock_pid" >/dev/null 2>&1 || true

assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$sock_path"

# 19. Stale daemon.sock (no listener) with no systemd unit is cleaned up normally.
box="$(make_sandbox stale_socket)"
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
sock_path="$box/runtime/scorchedegg.tidalplayer/daemon.sock"
python3 - "$sock_path" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.close()
PY
[[ -S "$sock_path" ]] || fail "failed to create stale unix socket"

run_uninstall "$box"

assert_missing "$box/state/scorchedegg.tidalplayer"
assert_missing "$box/runtime/scorchedegg.tidalplayer"

# 20. If systemctl stop fails or unit remains active after stop, unit and state/runtime are preserved.
box="$(make_sandbox stop_fails)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_SYSTEMCTL_STOP_FAIL=1 run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

box="$(make_sandbox stuck_active)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cp "$(command -v sleep)" "$pdir/bin/omarchy-tidalplayer-x86_64"
"$pdir/bin/omarchy-tidalplayer-x86_64" 60 &
stuck_pid=$!
BG_PIDS+=("$stuck_pid")
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_STUCK_ACTIVE=1 FAKE_ACTIVE_STATE="active" FAKE_SUB_STATE="running" FAKE_MAIN_PID="$stuck_pid" \
  run_uninstall "$box"
kill "$stuck_pid" >/dev/null 2>&1 || true

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

# 21. Foreign symlink in default.target.wants pointing elsewhere is preserved when removing owned unit.
box="$(make_sandbox foreign_wants)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
echo "[Service]" > "$box/other.service"
ln -s "$box/other.service" "$box/config/systemd/user/default.target.wants/omarchy-tidalplayer.service"

run_uninstall "$box"

assert_missing "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/config/systemd/user/default.target.wants/omarchy-tidalplayer.service"
assert_exists "$box/other.service"

# 22. Symlinked plugin installation unlinks only the symlink and preserves the target directory.
box="$(make_sandbox symlink_plugin)"
rm -rf "$box/config/omarchy/plugins/scorchedegg.tidalplayer"
mkdir -p "$box/dev/my-repo/scripts" "$box/dev/my-repo/bin"
cp "$SRC_SCRIPT" "$box/dev/my-repo/scripts/uninstall.sh"
chmod +x "$box/dev/my-repo/scripts/uninstall.sh"
touch "$box/dev/my-repo/KEEP_ME"
ln -s "$box/dev/my-repo" "$box/config/omarchy/plugins/scorchedegg.tidalplayer"

run_uninstall "$box"

assert_missing "$box/config/omarchy/plugins/scorchedegg.tidalplayer"
assert_exists "$box/dev/my-repo/KEEP_ME"

# 23. Running uninstall.sh from an arbitrary checkout outside plugins/ does not delete it, another installed plugin, or its state/runtime.
box="$(make_sandbox external_checkout)"
touch "$box/config/omarchy/plugins/scorchedegg.tidalplayer/OTHER_INSTALL"
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
mkdir -p "$box/dev/scorchedegg.tidalplayer/scripts" "$box/dev/scorchedegg.tidalplayer/bin"
cp "$SRC_SCRIPT" "$box/dev/scorchedegg.tidalplayer/scripts/uninstall.sh"
chmod +x "$box/dev/scorchedegg.tidalplayer/scripts/uninstall.sh"
touch "$box/dev/scorchedegg.tidalplayer/MY_WORK"

run_uninstall "$box" config "$box/dev/scorchedegg.tidalplayer/scripts/uninstall.sh"

assert_exists "$box/dev/scorchedegg.tidalplayer/MY_WORK"
assert_exists "$box/config/omarchy/plugins/scorchedegg.tidalplayer/OTHER_INSTALL"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "omarchy plugin disable" "$box/calls.log"; then
  fail "disabled an unrelated installed plugin from an external checkout"
fi

# 24. Effective systemd ExecStartPost/ExecStartPre from an external drop-in protects user-modified service and state/runtime.
box="$(make_sandbox effective_extra_exec)"
pdir="$box/config/omarchy/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
mkdir -p "$box/state/scorchedegg.tidalplayer" "$box/runtime/scorchedegg.tidalplayer"
touch "$box/state/scorchedegg.tidalplayer/session.json"
touch "$box/runtime/scorchedegg.tidalplayer/daemon.sock"

FAKE_EXTRA_EXEC_LINE="ExecStartPost={ path=/usr/local/bin/my-hook ; argv[]=/usr/local/bin/my-hook ; ignore_errors=no }" \
  run_uninstall "$box"

assert_exists "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped service with effective ExecStartPost hook"
fi

echo "ok: scripts/uninstall.sh ownership and safety tests passed (24 cases)"
