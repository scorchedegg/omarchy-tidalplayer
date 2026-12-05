import QtQuick
import qs.Commons

// Interactive Now Playing album cover stage with GPU shader effects.
// Supports both static and TIDAL animated MP4 covers through a single
// ShaderEffectSource, cycling effects on click with zero overhead when idle,
// paused, on lyrics, or when the panel is closed.
Item {
  id: root

  property bool alive: true
  Component.onDestruction: {
    root.alive = false
    pillTimer.stop()
  }

  property string source: ""
  property string videoSource: ""
  property bool active: true
  property bool playing: false
  property bool casting: false
  property color foreground: Color.popups.text
  property color accent: Color.accent
  property string fontFamily: Style.font.menuFamily

  // Selected effect index (persisted on Service across face switches).
  property int effectIndex: 0
  signal effectCycled(int nextIndex)

  // Panel-wide pointer coordinates mapped into this item's parent or local space.
  // Passing coordinates from NowPlayingView lets the 3D tilt react smoothly as
  // the cursor approaches the cover, not only once it crosses the border.
  property bool pointerTracked: false
  property real pointerX: 0
  property real pointerY: 0

  readonly property var effects: [
    { id: "none",   label: "Clean",    shader: "",                                     audio: false, continuous: false },
    { id: "tilt",   label: "3D Tilt",  shader: "../../assets/shaders/tilt.frag.qsb",   audio: false, continuous: false },
    { id: "vinyl",  label: "Vinyl",    shader: "../../assets/shaders/vinyl.frag.qsb",  audio: true,  continuous: true  },
    { id: "halo",   label: "Halo",     shader: "../../assets/shaders/halo.frag.qsb",   audio: true,  continuous: true  },
    { id: "bars",   label: "Spectrum", shader: "../../assets/shaders/bars.frag.qsb",   audio: true,  continuous: true  },
    { id: "echo",   label: "Echo",     shader: "../../assets/shaders/echo.frag.qsb",   audio: true,  continuous: true  },
    { id: "liquid", label: "Liquid",   shader: "../../assets/shaders/liquid.frag.qsb", audio: true,  continuous: true  }
  ]

  readonly property int safeIndex: {
    var n = effects.length
    if (n <= 0) return 0
    return ((root.effectIndex % n) + n) % n
  }
  readonly property var currentEffect: effects[safeIndex]
  readonly property bool shaderEnabled: currentEffect.shader !== "" && artImg.showingArtwork
  readonly property bool wantsAudio: root.active && root.shaderEnabled && currentEffect.audio

  readonly property alias showingArtwork: artImg.showingArtwork

  function retry() {
    artImg.retry()
  }

  // ---- Smoothed animation & audio state -------------------------------------

  // Generous bleed margin so radial rays, vinyl aura, liquid droplets, and
  // expanding water ripples can extend softly underneath the header and track
  // title instead of getting clipped by a square box.
  readonly property real padPx: 56

  property real animTime: 0
  property real spinAngle: 0
  property real spinVelocity: 0

  property real smoothTiltX: 0
  property real smoothTiltY: 0
  property real smoothHover: 0
  property real targetTiltX: 0
  property real targetTiltY: 0
  property real targetHover: 0

  property real smoothBass: 0
  property real smoothMid: 0
  property real smoothTreble: 0
  property real smoothEnergy: 0
  property real smoothBeat: 0
  property real slowBass: 0
  property real slowEnergy: 0
  property real silentSeconds: 0

  property var smoothBands: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  property vector4d bands0: Qt.vector4d(0, 0, 0, 0)
  property vector4d bands1: Qt.vector4d(0, 0, 0, 0)
  property vector4d bands2: Qt.vector4d(0, 0, 0, 0)
  property vector4d bands3: Qt.vector4d(0, 0, 0, 0)

  // Track whether the animation clock actually needs to tick. At rest (paused
  // after inertia/decay settles, or Tilt with pointer settled), the loop stops
  // completely for 0% CPU/GPU usage.
  property bool needsTick: false

  function updatePointerTarget() {
    if (!root.pointerTracked || !root.active || root.width <= 0 || root.height <= 0) {
      root.targetTiltX = 0
      root.targetTiltY = 0
      root.targetHover = 0
      root.wakeTicker()
      return
    }
    var halfW = root.width * 0.5
    var halfH = root.height * 0.5
    var nx = (root.pointerX - halfW) / halfW
    var ny = (root.pointerY - halfH) / halfH

    // Distance outside the [-1, 1] cover square for near-proximity pull.
    var ox = Math.max(0, Math.abs(nx) - 1.0)
    var oy = Math.max(0, Math.abs(ny) - 1.0)
    var outside = Math.sqrt(ox * ox + oy * oy)

    // Smooth falloff up to ~0.95 radii outside the cover border.
    var reach = 0.95
    if (outside >= reach) {
      root.targetTiltX = 0
      root.targetTiltY = 0
      root.targetHover = 0
    } else {
      var prox = 1.0 - outside / reach
      var falloff = prox * prox * (3.0 - 2.0 * prox)
      var cx = Math.max(-1.0, Math.min(1.0, nx))
      var cy = Math.max(-1.0, Math.min(1.0, ny))
      // Inside the cover: full tilt; nearby: gentle magnetic lean toward cursor.
      var pull = outside <= 0.001 ? 1.0 : (0.48 * falloff)
      root.targetTiltX = cx * pull
      root.targetTiltY = cy * pull
      root.targetHover = outside <= 0.001 ? 1.0 : (0.35 * falloff)
    }
    root.wakeTicker()
  }

  function wakeTicker() {
    if (root.active && root.shaderEnabled) {
      root.needsTick = true
    }
  }

  onPointerTrackedChanged: updatePointerTarget()
  onPointerXChanged: updatePointerTarget()
  onPointerYChanged: updatePointerTarget()
  onActiveChanged: {
    if (!root.active) {
      root.needsTick = false
      pillTimer.stop()
      modePill.shown = false
    } else {
      updatePointerTarget()
      wakeTicker()
    }
  }
  onPlayingChanged: wakeTicker()
  onSafeIndexChanged: wakeTicker()
  onShaderEnabledChanged: {
    if (!root.shaderEnabled) root.needsTick = false
    else wakeTicker()
  }

  AudioSpectrum {
    id: spectrum
    active: root.wantsAudio
    playing: root.playing
    casting: root.casting
  }

  // Vsync-locked frame clock: updates pointer spring, platter inertia, and
  // smoothed FFT uniforms, then puts itself to sleep once everything settles.
  FrameAnimation {
    id: ticker
    running: root.active && root.shaderEnabled && root.needsTick
    onTriggered: {
      if (!root.alive) return
      var dt = Math.min(0.05, Math.max(0.001, frameTime))

      // 1. Pointer tilt spring (smooth, weighty feel).
      var tiltK = 1.0 - Math.exp(-dt * 11.5)
      root.smoothTiltX += (root.targetTiltX - root.smoothTiltX) * tiltK
      root.smoothTiltY += (root.targetTiltY - root.smoothTiltY) * tiltK
      root.smoothHover += (root.targetHover - root.smoothHover) * tiltK

      var tiltSettled = Math.abs(root.targetTiltX - root.smoothTiltX) < 0.0006
        && Math.abs(root.targetTiltY - root.smoothTiltY) < 0.0006
        && Math.abs(root.targetHover - root.smoothHover) < 0.0006

      if (tiltSettled) {
        root.smoothTiltX = root.targetTiltX
        root.smoothTiltY = root.targetTiltY
        root.smoothHover = root.targetHover
      }

      var eff = root.currentEffect

      // 2. Vinyl platter 33 1/3 RPM inertia (3.49066 rad/s).
      var targetSpin = (eff.id === "vinyl" && root.playing) ? 3.49066 : 0.0
      var spinRate = root.playing ? 4.4 : 2.9
      root.spinVelocity += (targetSpin - root.spinVelocity) * (1.0 - Math.exp(-dt * spinRate))
      if (Math.abs(root.spinVelocity) < 0.004 && targetSpin === 0.0) root.spinVelocity = 0.0
      root.spinAngle = (root.spinAngle + root.spinVelocity * dt) % 628.31853

      // 3. Continuous phase clock (advances while playing).
      if (root.playing) {
        root.animTime = (root.animTime + dt) % 10000.0
      }

      // 4. Audio spectrum smoothing + transient beat punch.
      var raw = spectrum.bands
      var live = spectrum.hasSignal
      if (root.playing && !live) {
        root.silentSeconds += dt
      } else {
        root.silentSeconds = 0
      }

      // When casting (no local PipeWire audio) or if system output is muted while
      // playing, drive a gentle organic multi-harmonic pulse so the cover breathes.
      var useSynthetic = eff.audio && root.playing && (root.casting || (!live && root.silentSeconds > 1.1))
      var sb = root.smoothBands
      var attackK = 1.0 - Math.exp(-dt * 24.0)
      var releaseK = 1.0 - Math.exp(-dt * 8.5)
      var t = root.animTime

      var bassSum = 0
      var bassPeak = 0
      var midSum = 0
      var midPeak = 0
      var trebSum = 0
      var trebPeak = 0
      var maxBand = 0

      for (var i = 0; i < 16; i++) {
        var target = 0.0
        if (eff.audio && root.playing) {
          if (useSynthetic) {
            var w1 = 0.5 + 0.5 * Math.sin(t * (2.6 + i * 0.27) + i * 0.9)
            var w2 = 0.5 + 0.5 * Math.sin(t * (4.1 - i * 0.14) + i * 1.7)
            var beatWave = Math.pow(0.5 + 0.5 * Math.sin(t * 5.2), 3.0)
            target = (0.18 + 0.42 * w1 * w2 + (i < 5 ? 0.34 * beatWave : 0.0)) * (1.0 - i * 0.02)
          } else {
            target = (raw && i < raw.length) ? raw[i] : 0.0
          }
        }
        var cur = sb[i]
        var k = target > cur ? attackK : releaseK
        cur = cur + (target - cur) * k
        if (cur < 0.001 && target === 0.0) cur = 0.0
        sb[i] = cur
        if (cur > maxBand) maxBand = cur
        if (i < 5) {
          bassSum += cur
          if (cur > bassPeak) bassPeak = cur
        } else if (i < 11) {
          midSum += cur
          if (cur > midPeak) midPeak = cur
        } else {
          trebSum += cur
          if (cur > trebPeak) trebPeak = cur
        }
      }

      // Peak-biased band averages so both sub-heavy electronic tracks and
      // mid-bass rock/acoustic tracks drive strong, musical motion.
      var rawBass = Math.min(1.0, (bassSum / 5.0) * 0.45 + bassPeak * 0.65)
      var rawMid = Math.min(1.0, (midSum / 6.0) * 0.50 + midPeak * 0.55)
      var rawTreb = Math.min(1.0, (trebSum / 5.0) * 0.50 + trebPeak * 0.55)
      var rawEnergy = Math.min(1.0, rawBass * 0.45 + rawMid * 0.35 + rawTreb * 0.25)

      root.smoothBass = rawBass
      root.smoothMid = rawMid
      root.smoothTreble = rawTreb
      root.smoothEnergy = rawEnergy

      // Punchy kick & snare transient onset detector.
      var envK = 1.0 - Math.exp(-dt * 2.8)
      root.slowBass += (rawBass - root.slowBass) * envK
      root.slowEnergy += (rawEnergy - root.slowEnergy) * envK
      var bassOnset = Math.max(0.0, (rawBass - root.slowBass * 1.04) * 4.6)
      var energyOnset = Math.max(0.0, (rawEnergy - root.slowEnergy * 1.06) * 3.4)
      var onset = Math.min(1.0, bassOnset + energyOnset * 0.6)
      if (onset > root.smoothBeat) {
        root.smoothBeat = onset
      } else {
        root.smoothBeat *= Math.exp(-dt * 8.5)
        if (root.smoothBeat < 0.001) root.smoothBeat = 0.0
      }

      root.bands0 = Qt.vector4d(sb[0], sb[1], sb[2], sb[3])
      root.bands1 = Qt.vector4d(sb[4], sb[5], sb[6], sb[7])
      root.bands2 = Qt.vector4d(sb[8], sb[9], sb[10], sb[11])
      root.bands3 = Qt.vector4d(sb[12], sb[13], sb[14], sb[15])

      // 5. Sleep clock automatically once motion & audio decay have settled.
      var keepRunning = (eff.continuous && root.playing)
        || !tiltSettled
        || root.spinVelocity > 0.004
        || maxBand > 0.002
        || root.smoothBeat > 0.002

      if (!keepRunning) {
        root.needsTick = false
      }
    }
  }

  // ---- Artwork card & source ------------------------------------------------

  // Stock square placeholder/frame — visible in Clean mode or while cover loads.
  Rectangle {
    anchors.fill: parent
    radius: 2
    color: root.shaderEnabled
      ? "transparent"
      : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.08)
    border.width: root.shaderEnabled ? 0 : 1
    border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
  }

  AnimatedArtwork {
    id: artImg
    anchors.fill: parent
    radius: root.shaderEnabled ? 0 : 2
    borderWidth: root.shaderEnabled ? 0 : 1
    borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
    source: root.source
    videoSource: root.videoSource
    active: root.active
    playing: root.playing
    sourceSize.width: 512
    sourceSize.height: 512
    visible: source !== "" || videoSource !== ""
  }

  TidalLogo {
    anchors.centerIn: parent
    size: 64
    color: root.foreground
    faint: true
    visible: !artImg.showingArtwork
  }

  // Live texture feed into the GPU shader (covers both static & animated MP4 art).
  ShaderEffectSource {
    id: artSource
    anchors.fill: parent
    sourceItem: artImg
    hideSource: root.shaderEnabled
    live: root.shaderEnabled
    recursive: false
    smooth: true
    textureSize: Qt.size(512, 512)
    visible: false
  }

  // Single-pass GPU fragment shader with bleed padding for 3D tilt, shadows & glows.
  ShaderEffect {
    id: coverShader
    anchors.fill: parent
    anchors.margins: -root.padPx
    visible: root.shaderEnabled

    readonly property variant source: artSource
    readonly property real uTime: root.animTime
    readonly property real uSpin: root.spinAngle
    readonly property real uBass: root.smoothBass
    readonly property real uMid: root.smoothMid
    readonly property real uTreble: root.smoothTreble
    readonly property real uEnergy: root.smoothEnergy
    readonly property real uBeat: root.smoothBeat
    readonly property real uTiltX: root.smoothTiltX
    readonly property real uTiltY: root.smoothTiltY
    readonly property real uHover: root.smoothHover
    readonly property real uPad: root.padPx / Math.max(1, root.width + 2 * root.padPx)
    readonly property real uRadius: 4.0 / Math.max(1, root.width)
    readonly property real uCoverSize: Math.max(1, root.width)
    readonly property color uAccent: root.accent
    readonly property color uFg: root.foreground
    readonly property vector4d uBands0: root.bands0
    readonly property vector4d uBands1: root.bands1
    readonly property vector4d uBands2: root.bands2
    readonly property vector4d uBands3: root.bands3

    fragmentShader: root.currentEffect.shader !== ""
      ? Qt.resolvedUrl(root.currentEffect.shader)
      : ""
  }

  function cycleEffect(step) {
    var n = root.effects.length
    if (n <= 0) return
    var delta = step === undefined ? 1 : step
    var next = ((root.safeIndex + delta) % n + n) % n
    root.effectCycled(next)
    modePill.label = root.effects[next].label
    modePill.shown = true
    pillTimer.restart()
  }

  // Click target to cycle effects.
  MouseArea {
    id: clickArea
    anchors.fill: parent
    cursorShape: Qt.PointingHandCursor
    onClicked: root.cycleEffect(1)
  }

  // Brief frosted pill naming the newly chosen effect on click only.
  Timer {
    id: pillTimer
    interval: 1100
    onTriggered: {
      if (root.alive) modePill.shown = false
    }
  }

  Rectangle {
    id: modePill
    property bool shown: false
    property string label: ""

    anchors.horizontalCenter: parent.horizontalCenter
    anchors.bottom: parent.bottom
    anchors.bottomMargin: Style.space(12)
    height: Style.space(26)
    width: pillText.implicitWidth + Style.space(20)
    radius: height / 2
    color: Qt.rgba(Color.popups.background.r, Color.popups.background.g, Color.popups.background.b, 0.78)
    border.width: 1
    border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.18)
    opacity: shown ? 1.0 : 0.0
    visible: opacity > 0.01

    Behavior on opacity {
      NumberAnimation { duration: 220; easing.type: Easing.OutCubic }
    }

    Text {
      id: pillText
      textFormat: Text.PlainText
      anchors.centerIn: parent
      text: modePill.label
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.weight: Font.DemiBold
    }
  }
}
