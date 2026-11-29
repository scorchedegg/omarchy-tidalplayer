import QtQuick
import Quickshell.Io

// On-demand 16-band PipeWire audio spectrum provider.
// Runs `cava` directly (zero bash wrapper) ONLY while `active && playing && !casting`.
// Automatically falls back to `scripts/pw-spectrum.py` (via `pw-cat`) if `cava` is
// unavailable, and reports `hasSignal: false` while casting so shaders can drive a
// gentle procedural pulse instead.
Item {
  id: root
  visible: false

  property bool alive: true
  Component.onDestruction: {
    root.alive = false
    cavaProc.running = false
    pwProc.running = false
  }

  property bool active: false
  property bool playing: false
  property bool casting: false

  // Latest raw 16 spectrum bands (0..1), read by CoverStage's FrameAnimation.
  property var bands: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  property bool hasSignal: false

  property bool cavaAvailable: true
  property bool cavaEverRead: false
  property bool pwAvailable: true
  property bool pwEverRead: false

  readonly property string cavaConfigPath: {
    var u = String(Qt.resolvedUrl("../../assets/cava.conf"))
    return u.indexOf("file://") === 0 ? u.slice(7) : u
  }
  readonly property string pwFallbackPath: {
    var u = String(Qt.resolvedUrl("../../scripts/pw-spectrum.py"))
    return u.indexOf("file://") === 0 ? u.slice(7) : u
  }

  readonly property bool wantCapture: root.active && root.playing && !root.casting
  readonly property bool useCava: root.wantCapture && root.cavaAvailable && root.cavaConfigPath !== ""
  readonly property bool usePwFallback: root.wantCapture && !root.cavaAvailable && root.pwAvailable && root.pwFallbackPath !== ""

  onWantCaptureChanged: {
    if (!root.wantCapture) {
      root.hasSignal = false
      root.bands = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    }
  }

  function ingestLine(line, fromCava) {
    if (!root.alive || !line) return
    var parts = String(line).split(";")
    if (parts.length < 16) return
    var next = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var sum = 0
    for (var i = 0; i < 16; i++) {
      var v = parseInt(parts[i], 10)
      if (isNaN(v)) v = 0
      var norm = Math.max(0, Math.min(1, v / 100.0))
      next[i] = norm
      sum += norm
    }
    if (fromCava) root.cavaEverRead = true
    else root.pwEverRead = true
    root.bands = next
    root.hasSignal = sum > 0.005
  }

  Process {
    id: cavaProc
    running: root.useCava
    command: ["cava", "-p", root.cavaConfigPath]
    stdout: SplitParser {
      onRead: function(line) {
        if (!root || !root.alive) return
        root.ingestLine(line, true)
      }
    }
    onExited: function(exitCode) {
      if (!root || !root.alive) return
      // If cava failed before producing a single frame (e.g. not installed),
      // switch permanently to the PipeWire pw-cat fallback for this session.
      if (exitCode !== 0 && !root.cavaEverRead && root.wantCapture) {
        root.cavaAvailable = false
      }
    }
  }

  Process {
    id: pwProc
    running: root.usePwFallback
    command: ["python3", root.pwFallbackPath]
    stdout: SplitParser {
      onRead: function(line) {
        if (!root || !root.alive) return
        root.ingestLine(line, false)
      }
    }
    onExited: function(exitCode) {
      if (!root || !root.alive) return
      if (exitCode !== 0 && !root.pwEverRead && root.wantCapture) {
        root.pwAvailable = false
      }
    }
  }
}
