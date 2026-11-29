#!/usr/bin/env bash
# Compile all GLSL 440 cover-effect fragment shaders into Qt 6 .qsb packages.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QSB="${QSB:-$(command -v qsb || echo /usr/lib/qt6/bin/qsb)}"

if [[ ! -x "$QSB" ]]; then
  echo "error: Qt Shader Baker (qsb) not found at '$QSB'" >&2
  exit 1
fi

for src in "$ROOT"/assets/shaders/*.frag; do
  out="${src}.qsb"
  "$QSB" --qt6 -o "$out" "$src"
  echo "built $(basename "$out")"
done
