#!/usr/bin/env bash
# Hermetic regression tests for scripts/uninstall.sh ownership and safety guards.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_SCRIPT="$REPO_ROOT/scripts/uninstall.sh"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT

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
  local subdir="${2:-scorchedegg.tidalplayer}"
  local box="$TMP_ROOT/$name"
  mkdir -p \
    "$box/bin" \
    "$box/config/systemd/user/default.target.wants" \
    "$box/state" \
    "$box/runtime" \
    "$box/plugins/$subdir/scripts" \
    "$box/plugins/$subdir/bin"
  cp "$SRC_SCRIPT" "$box/plugins/$subdir/scripts/uninstall.sh"
  chmod +x "$box/plugins/$subdir/scripts/uninstall.sh"

  cat <<'STUB' > "$box/bin/systemctl"
#!/usr/bin/env bash
echo "systemctl $*" >> "$STUB_LOG"
if [[ "${1:-}" == "--user" && "${2:-}" == "show" ]]; then
  echo "${FAKE_LOAD_STATE:-not-found}"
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
  local subdir="${2:-scorchedegg.tidalplayer}"
  local fake_load_state="${3:-not-found}"
  PATH="$box/bin:$PATH" \
    XDG_CONFIG_HOME="$box/config" \
    XDG_STATE_HOME="$box/state" \
    XDG_RUNTIME_DIR="$box/runtime" \
    STUB_LOG="$box/calls.log" \
    FAKE_LOAD_STATE="$fake_load_state" \
    bash "$box/plugins/$subdir/scripts/uninstall.sh" --yes >/dev/null
}

# 1. Owned units removed, user drop-ins preserved, prefix-colliding runtime & legacy state untouched.
box="$(make_sandbox owned)"
pdir="$box/plugins/scorchedegg.tidalplayer"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$pdir/bin/omarchy-tidalplayer" daemon
UNIT
ln -s "$box/config/systemd/user/omarchy-tidalplayer.service" \
  "$box/config/systemd/user/default.target.wants/omarchy-tidalplayer.service"
mkdir -p "$box/config/systemd/user/omarchy-tidalplayer.service.d"
echo "[Service]" > "$box/config/systemd/user/omarchy-tidalplayer.service.d/override.conf"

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

run_uninstall "$box"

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
  fail "uninstalled absent legacy unit omarchy-tidald.service"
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

run_uninstall "$box" "scorchedegg.tidalplayer" "loaded"

assert_exists "$box/state/scorchedegg.tidalplayer/session.json"
assert_exists "$box/runtime/scorchedegg.tidalplayer/daemon.sock"
if grep -q "systemctl --user stop" "$box/calls.log"; then
  fail "stopped an externally loaded service"
fi

# 4. Symlinked unit, state, and runtime directories are never deleted or followed.
box="$(make_sandbox symlinks)"
pdir="$box/plugins/scorchedegg.tidalplayer"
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

# 5. Plugin paths with spaces and '%' match cli.rs systemd escaping.
box="$(make_sandbox special "my %dir/scorchedegg.tidalplayer")"
pdir="$box/plugins/my %dir/scorchedegg.tidalplayer"
escaped="${pdir//%/%%}"
cat <<UNIT > "$box/config/systemd/user/omarchy-tidalplayer.service"
[Service]
ExecStart="$escaped/bin/omarchy-tidalplayer" daemon
UNIT
run_uninstall "$box" "my %dir/scorchedegg.tidalplayer"
assert_missing "$box/config/systemd/user/omarchy-tidalplayer.service"
assert_missing "$pdir"

echo "ok: scripts/uninstall.sh ownership and safety tests passed (5 cases)"
