#!/usr/bin/env bash
# Compile all GLSL 440 cover-effect fragment shaders into Qt 6 .qsb packages.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QSB="${QSB:-$(command -v qsb || echo /usr/lib/qt6/bin/qsb)}"
OUT_DIR="${OUT_DIR:-${ROOT}/assets/shaders}"

if [[ ! -x "$QSB" ]]; then
  echo "error: Qt Shader Baker (qsb) not found at '$QSB'" >&2
  exit 1
fi

# Pin Qt's QHash seed so Qt 6.4's QShader serializer emits deterministic
# byte-for-byte .qsb output across runs.
export QT_HASH_SEED="${QT_HASH_SEED:-0}"

mkdir -p "$OUT_DIR"
for src in "$ROOT"/assets/shaders/*.frag; do
  out="${OUT_DIR}/$(basename "$src").qsb"
  "$QSB" --glsl "100 es,120,150" --hlsl 50 --msl 12 -o "$out" "$src"
  echo "built $(basename "$out")"
done
