import QtQuick
import QtQuick.Layouts
import qs.Commons
import "../components"
import "../lib/Design.js" as Design
import "../lib/Format.js" as Format

// Expanded "View all" page for a Discover section from SearchView.
// Track sections render as a virtualized ListView with Play/Shuffle pills
// (mirroring ArtistTopTracksView); album and playlist sections render as a
// two-column square cover grid (ArtistReleasesView); artists render as a
// three-column circular grid (CollectionListView).
Item {
  id: root
  layer.enabled: true

  property bool alive: true
  Component.onDestruction: {
    root.alive = false
    loadTimer.stop()
  }

  property var svc: null
  property color foreground: Color.popups.text
  property string fontFamily: Style.font.menuFamily
  property real bottomInset: 0
  readonly property int topBarHeight: 52
  readonly property int rowHeight: 52
  readonly property int rowSpacing: 0

  property string sectionId: ""
  property string sectionTitle: ""
  // "tracks", "albums", "playlists", or "artists"
  property string sectionKind: "albums"
  property var viewAllPaths: []
  property var seedItems: []

  property var items: []
  property bool loading: false
  property int requestGeneration: 0

  readonly property bool isTracks: root.sectionKind === "tracks"
  readonly property bool isArtists: root.sectionKind === "artists"
  readonly property int gridColumns: root.isArtists ? 3 : 2

  readonly property real naturalTrackHeight: {
    if (!tracksListView || !tracksListView.headerItem) return 0
    return tracksListView.headerItem.height
      + Math.max(0, tracksListView.count) * (root.rowHeight + root.rowSpacing)
  }
  readonly property real trackFooterHeight: {
    if (!tracksListView) return 0
    return root.naturalTrackHeight > Math.max(0, tracksListView.height - root.bottomInset)
      ? root.bottomInset + Style.space(16) : 0
  }

  signal trackSelected(var track, int index)
  signal currentTrackClicked()
  signal playbackStarted()
  signal artistSelected(string id, string name, string artUrl)
  signal albumSelected(string id, string title, string artUrl)
  signal playlistSelected(string id, string title, string artUrl)

  function toPlainList(value) {
    var out = []
    if (!value || value.length === undefined) return out
    for (var i = 0; i < value.length; i++) out.push(value[i])
    return out
  }

  function extractItems(data, kind) {
    if (!data) return []
    if (kind === "tracks") return root.toPlainList(data.tracks)
    if (kind === "albums") return root.toPlainList(data.albums)
    if (kind === "playlists") return root.toPlainList(data.playlists)
    if (kind === "artists") return root.toPlainList(data.artists)
    return []
  }

  Timer {
    id: loadTimer
    interval: 0
    repeat: false
    onTriggered: if (root.alive) root.loadSection()
  }

  function scheduleLoad() {
    loadTimer.restart()
  }

  function loadSection() {
    loadTimer.stop()
    var generation = ++root.requestGeneration
    var requestedId = root.sectionId
    var requestedKind = root.sectionKind
    var paths = root.toPlainList(root.viewAllPaths)
    var seeds = root.toPlainList(root.seedItems)

    root.items = seeds
    if (!root.svc || paths.length === 0) {
      root.loading = false
      return
    }
    root.loading = true
    root.svc.fetchDiscoverSection({
      id: requestedId,
      title: root.sectionTitle,
      kind: requestedKind,
      view_all: paths
    }, function(data) {
      if (!root || !root.alive || generation !== root.requestGeneration) return
      if (data) {
        var loaded = root.extractItems(data, requestedKind)
        if (loaded.length > 0) root.items = loaded
      }
      root.loading = false
    })
  }

  onSectionIdChanged: root.scheduleLoad()
  onSectionKindChanged: root.scheduleLoad()
  onViewAllPathsChanged: root.scheduleLoad()
  onSvcChanged: if (root.svc && root.visible) root.scheduleLoad()
  onVisibleChanged: {
    if (root.visible && root.svc && root.items.length === 0 && !root.loading && root.viewAllPaths.length > 0) {
      root.scheduleLoad()
    }
  }
  Component.onCompleted: if (root.visible) root.scheduleLoad()

  function scrollToTop() {
    tracksScrollHandler.reset()
    gridScrollHandler.reset()
    if (tracksListView) tracksListView.positionViewAtBeginning()
    if (gridFlickable && gridFlickable.contentY !== 0) gridFlickable.contentY = 0
  }

  function isCurrentTrack(track) {
    if (!root.svc || !track) return false
    var cur = String(root.svc.currentTrackId || "")
    return cur !== "" && cur === String(track.id || "")
  }

  function playAll(shuffle) {
    var list = root.toPlainList(root.items)
    if (!root.svc || !root.isTracks || list.length === 0) return
    var playable = Format.playableTracks(list, 0).tracks
    if (playable.length === 0) return
    var ctx = { type: "discover", id: "", title: root.sectionTitle || "Discover", artUrl: "" }
    if (shuffle) {
      root.svc.setShuffle(true)
      root.svc.playContext(playable, Math.floor(Math.random() * playable.length), ctx)
    } else {
      root.svc.setShuffle(false)
      root.svc.playContext(playable, 0, ctx)
    }
    root.playbackStarted()
  }

  function playTrack(index) {
    var list = root.toPlainList(root.items)
    if (!root.svc || !root.isTracks || index < 0 || index >= list.length) return
    var track = list[index]
    if (!Format.isTrackAvailable(track)) return
    if (root.isCurrentTrack(track)) {
      root.currentTrackClicked()
      return
    }
    var ctx = { type: "discover", id: "", title: root.sectionTitle || "Discover", artUrl: "" }
    root.svc.playContext(list, index, ctx)
    root.trackSelected(track, index)
  }

  // ---- Keyboard cursor --------------------------------------------------------

  property int cursorIndex: -1
  property bool keyboardNav: false
  property int hoveredIndex: -1
  property real lastPointerX: -10000
  property real lastPointerY: -10000

  HoverHandler {
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onPointChanged: {
      var p = point.position
      if (Math.abs(p.x - root.lastPointerX) > 0.5 || Math.abs(p.y - root.lastPointerY) > 0.5) {
        root.lastPointerX = p.x
        root.lastPointerY = p.y
        root.notePointerMotion()
      }
    }
  }

  function notePointerMotion() {
    if (!root.keyboardNav) return
    root.keyboardNav = false
    root.cursorIndex = -1
  }

  function rowHovered(index) {
    root.hoveredIndex = index
  }

  function rowUnhovered(index) {
    if (root.hoveredIndex === index) root.hoveredIndex = -1
  }

  function beginKeyboardNav() {
    if (root.keyboardNav) return
    root.keyboardNav = true
    if (root.hoveredIndex >= 0) root.cursorIndex = root.hoveredIndex
  }

  function resetCursor() {
    root.cursorIndex = -1
    root.hoveredIndex = -1
    root.keyboardNav = false
  }

  function gridCardAt(index) {
    return root.isArtists ? artistsRepeater.itemAt(index) : mediaRepeater.itemAt(index)
  }

  function firstVisibleIndex() {
    if (root.items.length === 0) return -1
    if (root.isTracks) {
      var stride = root.rowHeight + root.rowSpacing
      var viewTop = tracksListView.contentY + root.topBarHeight
      return Math.max(0, Math.min(root.items.length - 1, Math.floor(Math.max(0, viewTop) / stride)))
    }
    var gTop = gridFlickable.contentY + root.topBarHeight
    for (var i = 0; i < root.items.length; i++) {
      var card = root.gridCardAt(i)
      if (!card) continue
      if (card.mapToItem(gridFlickable.contentItem, 0, 0).y + card.height > gTop + 1) return i
    }
    return 0
  }

  function moveCursor(dx, dy) {
    if (root.items.length === 0) return
    root.beginKeyboardNav()
    if (root.cursorIndex < 0) {
      root.cursorIndex = root.firstVisibleIndex()
      root.ensureCursorVisible()
      return
    }
    var count = root.items.length
    var idx = root.cursorIndex
    if (root.isTracks) {
      if (dy === 0) return
      idx = Math.max(0, Math.min(count - 1, idx + dy))
    } else {
      var cols = root.gridColumns
      if (dy !== 0) {
        idx = Math.max(0, Math.min(count - 1, idx + dy * cols))
      } else if (dx < 0) {
        if (idx % cols !== 0) idx -= 1
      } else if (dx > 0) {
        if (idx % cols !== cols - 1 && idx + 1 < count) idx += 1
      }
    }
    root.cursorIndex = idx
    root.ensureCursorVisible()
  }

  function pageCursor(direction) {
    if (root.items.length === 0) return
    root.beginKeyboardNav()
    if (root.cursorIndex < 0) {
      root.cursorIndex = root.firstVisibleIndex()
      root.ensureCursorVisible()
      return
    }
    if (root.isTracks) {
      var rows = Math.max(1, Math.floor((tracksListView.height - root.topBarHeight - root.bottomInset) / (root.rowHeight + root.rowSpacing)) - 1)
      root.cursorIndex = Math.max(0, Math.min(root.items.length - 1, root.cursorIndex + direction * rows))
    } else {
      root.cursorIndex = Math.max(0, Math.min(root.items.length - 1, root.cursorIndex + direction * root.gridColumns * 2))
    }
    root.ensureCursorVisible()
  }

  function homeEndCursor(toEnd) {
    if (root.items.length === 0) return
    root.beginKeyboardNav()
    root.cursorIndex = toEnd ? root.items.length - 1 : 0
    root.ensureCursorVisible()
  }

  function activateCursor(shift) {
    if (root.isTracks) {
      if (root.cursorIndex < 0 || root.cursorIndex >= root.items.length) {
        root.playAll(shift)
        return
      }
      root.playTrack(root.cursorIndex)
      return
    }
    if (root.cursorIndex < 0 || root.cursorIndex >= root.items.length) return
    var d = root.items[root.cursorIndex]
    if (!d) return
    var id = String(d.id || "")
    var art = String(d.art_url || "")
    if (root.sectionKind === "albums") {
      root.albumSelected(id, String(d.title || ""), art)
    } else if (root.sectionKind === "playlists") {
      root.playlistSelected(id, String(d.title || ""), art)
    } else if (root.sectionKind === "artists") {
      root.artistSelected(id, String(d.name || d.title || ""), art)
    }
  }

  function ensureCursorVisible() {
    if (root.cursorIndex < 0) return
    var margin = Style.space(8)
    if (root.isTracks) {
      var stride = root.rowHeight + root.rowSpacing
      var row = tracksListView.itemAtIndex(root.cursorIndex)
      var top = row ? row.mapToItem(tracksListView.contentItem, 0, 0).y : root.cursorIndex * stride
      var bottom = top + root.rowHeight
      var viewTop = tracksListView.contentY + root.topBarHeight
      var viewBottom = tracksListView.contentY + tracksListView.height - root.bottomInset
      var target = tracksListView.contentY
      if (top - margin < viewTop) target = top - margin - root.topBarHeight
      else if (bottom + margin > viewBottom) target = bottom + margin - (tracksListView.height - root.bottomInset)
      var maxY = Design.maxScrollY(tracksListView.originY, tracksListView.contentHeight, tracksListView.height)
      target = Math.max(tracksListView.originY, Math.min(maxY, target))
      if (Math.abs(target - tracksListView.contentY) < 1) return
      tracksScrollHandler.reset()
      tracksListView.contentY = target
      return
    }
    var card = root.gridCardAt(root.cursorIndex)
    if (!card) return
    var cTop = card.mapToItem(gridFlickable.contentItem, 0, 0).y
    var cBottom = cTop + card.height
    var gViewTop = gridFlickable.contentY + root.topBarHeight
    var gViewBottom = gridFlickable.contentY + gridFlickable.height - root.bottomInset
    var gTarget = gridFlickable.contentY
    if (cTop - margin < gViewTop) gTarget = cTop - margin - root.topBarHeight
    else if (cBottom + margin > gViewBottom) gTarget = cBottom + margin - (gridFlickable.height - root.bottomInset)
    var gMaxY = Math.max(0, gridFlickable.contentHeight - gridFlickable.height)
    gTarget = Math.max(0, Math.min(gMaxY, gTarget))
    if (Math.abs(gTarget - gridFlickable.contentY) < 1) return
    gridScrollHandler.reset()
    gridFlickable.contentY = gTarget
  }

  // ---- Mode 1: Tracks ListView ----------------------------------------------
  ListView {
    id: tracksListView
    anchors.fill: parent
    visible: root.isTracks
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    spacing: 0
    model: root.isTracks ? root.items : []
    cacheBuffer: Style.space(320)

    SmoothScrollHandler { id: tracksScrollHandler }
    ScrollAnchor { }

    header: Item {
      width: tracksListView.width
      height: tracksHeaderCol.implicitHeight + Style.space(14) - 1

      Column {
        id: tracksHeaderCol
        width: tracksListView.width - 2 * Design.pageGutter
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: Style.space(14)

        Item {
          width: parent.width
          height: Design.headerClearance
        }

        Text {
          textFormat: Text.PlainText
          width: parent.width
          text: root.sectionTitle || "Recommended tracks"
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.heading + 4
          font.weight: Font.Bold
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          bottomPadding: Style.space(4)
        }

        RowLayout {
          width: parent.width
          spacing: 12

          Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: 40
            radius: 20
            color: playPillMa.containsMouse
              ? Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.88)
              : root.foreground

            RowLayout {
              anchors.centerIn: parent
              spacing: 8

              SvgIcon {
                size: 16
                color: Color.popups.background
                source: Qt.resolvedUrl("../../assets/icons/play.svg")
              }

              Text {
                textFormat: Text.PlainText
                text: "Play"
                color: Color.popups.background
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall || 12
                font.weight: Font.Bold
              }
            }

            MouseArea {
              id: playPillMa
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.playAll(false)
            }
          }

          Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: 40
            radius: 20
            color: shufPillMa.containsMouse
              ? Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.16)
              : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.09)

            RowLayout {
              anchors.centerIn: parent
              spacing: 8

              SvgIcon {
                size: 16
                color: root.foreground
                source: Qt.resolvedUrl("../../assets/icons/shuffle.svg")
              }

              Text {
                textFormat: Text.PlainText
                text: "Shuffle"
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall || 12
                font.weight: Font.Bold
              }
            }

            MouseArea {
              id: shufPillMa
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.playAll(true)
            }
          }
        }

        Item {
          width: parent.width
          height: root.loading && root.items.length === 0
            ? Math.max(40, tracksListView.height - y - root.bottomInset - Style.space(24))
            : 0
          visible: height > 0

          TidalLogo {
            anchors.centerIn: parent
            size: 32
            color: root.foreground
            pulsing: root.loading
          }
        }

        Text {
          textFormat: Text.PlainText
          width: parent.width
          visible: !root.loading && root.items.length === 0
          text: "No tracks available"
          color: root.foreground
          opacity: 0.55
          font.family: root.fontFamily
          font.pixelSize: Style.font.body || 13
          horizontalAlignment: Text.AlignHCenter
          topPadding: 28
        }
      }
    }

    delegate: Rectangle {
      id: trackRow
      required property var modelData
      required property int index

      readonly property bool isCurrent: root.isCurrentTrack(trackRow.modelData)
      readonly property bool isAvailable: Format.isTrackAvailable(trackRow.modelData)
      readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === trackRow.index
      readonly property bool hovered: trackRowHover.hovered && !root.keyboardNav
      width: tracksListView.width
      height: root.rowHeight
      radius: 0
      color: trackRow.hasCursor
        ? Style.hoverFillFor(root.foreground, Color.accent)
        : (trackRow.isCurrent
          ? Qt.rgba(Color.accent.r, Color.accent.g, Color.accent.b, 0.15)
          : "transparent")

      HoverFill {
        anchors.fill: parent
        tint: trackRow.isCurrent ? Color.accent : root.foreground
        strength: 0.08
        active: trackRow.hovered && trackRow.isAvailable
        instant: root.keyboardNav
      }

      RowLayout {
        anchors.fill: parent
        anchors.leftMargin: Design.pageGutter
        anchors.rightMargin: Design.pageGutter
        spacing: 10
        opacity: trackRow.isAvailable ? 1.0 : 0.4

        Rectangle {
          Layout.alignment: Qt.AlignVCenter
          Layout.preferredWidth: 36
          Layout.preferredHeight: 36
          radius: 2
          color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
          border.width: 1
          border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

          RoundedImage {
            id: tRowArt
            anchors.fill: parent
            radius: 2
            borderWidth: 1
            borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
            source: trackRow.modelData.art_url || ""
            sourceSize.width: 80
            sourceSize.height: 80
            visible: source !== ""
          }

          TidalLogo {
            anchors.centerIn: parent
            size: 16
            color: root.foreground
            faint: true
            visible: !tRowArt.showingImage
          }
        }

        Column {
          Layout.fillWidth: true
          Layout.minimumWidth: 0
          Layout.alignment: Qt.AlignVCenter
          spacing: 2
          clip: true

          Row {
            width: parent.width
            spacing: 4

            FadeText {
              id: tTitle
              textFormat: Text.PlainText
              text: trackRow.modelData.title || ""
              color: trackRow.isCurrent ? Color.accent : root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall || 12
              font.weight: trackRow.isCurrent ? Font.Bold : Font.DemiBold
              width: Math.min(implicitWidth, Math.max(0, parent.width - (trackRow.modelData.explicit ? 18 : 0)))
            }

            Rectangle {
              width: 12
              height: 12
              radius: 2
              anchors.verticalCenter: tTitle.verticalCenter
              color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.2)
              visible: !!trackRow.modelData.explicit

              Text {
                textFormat: Text.PlainText
                anchors.centerIn: parent
                text: "E"
                color: root.foreground
                font.pixelSize: 8
                font.bold: true
              }
            }
          }

          ArtistNames {
            width: parent.width
            height: implicitHeight
            enabled: trackRow.isAvailable
            interactive: trackRow.isAvailable
            artists: trackRow.modelData.artists || []
            fallbackText: trackRow.modelData.artist || ""
            fallbackArtistId: trackRow.modelData.artist_id || ""
            foreground: root.foreground
            textOpacity: trackRow.isCurrent ? 0.85 : 0.6
            fontFamily: root.fontFamily
            fontPixelSize: Style.font.caption || 10
            onArtistClicked: function(id, name) { root.artistSelected(id, name, "") }
          }
        }

        EqualizerBars {
          Layout.alignment: Qt.AlignVCenter
          visible: trackRow.isCurrent && Boolean(root.svc && root.svc.playing)
          playing: Boolean(root.svc && root.svc.playing)
          barColor: Color.accent
          width: 12
          height: 12
        }

        Text {
          Layout.alignment: Qt.AlignVCenter
          Layout.preferredWidth: implicitWidth
          textFormat: Text.PlainText
          text: trackRow.modelData.duration ? Format.formatDuration(trackRow.modelData.duration) : ""
          color: root.foreground
          opacity: 0.5
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption || 10
          visible: text !== ""
        }
      }

      CursorRules {
        anchors.fill: parent
        shown: trackRow.hasCursor
      }

      HoverHandler {
        id: trackRowHover
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        onHoveredChanged: {
          if (hovered) root.rowHovered(trackRow.index)
          else root.rowUnhovered(trackRow.index)
        }
      }

      MouseArea {
        anchors.fill: parent
        z: -1
        hoverEnabled: true
        cursorShape: trackRow.isAvailable ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: if (trackRow.isAvailable) root.playTrack(trackRow.index)
      }
    }

    footer: Item {
      width: tracksListView.width
      height: root.trackFooterHeight
    }
  }

  // ---- Mode 2: Albums / Playlists (2-col) & Artists (3-col) Grid ------------
  Flickable {
    id: gridFlickable
    anchors.fill: parent
    visible: !root.isTracks
    contentWidth: width
    contentHeight: Design.scrollContentHeight(gridMainCol.implicitHeight, gridFlickable.height, root.bottomInset, 16)
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    flickableDirection: Flickable.VerticalFlick

    SmoothScrollHandler { id: gridScrollHandler }

    Column {
      id: gridMainCol
      width: gridFlickable.width - 2 * Design.pageGutter
      anchors.horizontalCenter: parent.horizontalCenter
      spacing: Style.space(14)

      Item {
        width: parent.width
        height: Design.headerClearance
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: root.sectionTitle || "Discover"
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.heading + 4
        font.weight: Font.Bold
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
      }

      Item {
        width: parent.width
        height: root.loading && root.items.length === 0
          ? Math.max(40, gridFlickable.height - y - root.bottomInset - Style.space(24))
          : 0
        visible: height > 0

        TidalLogo {
          anchors.centerIn: parent
          size: 32
          color: root.foreground
          pulsing: root.loading
        }
      }

      // 2-column square artwork grid for Albums & Playlists
      Grid {
        id: mediaGrid
        readonly property int cardPadding: Style.space(6)
        x: -cardPadding
        width: parent.width + 2 * cardPadding
        columns: 2
        spacing: Style.space(4)
        visible: !root.isTracks && !root.isArtists

        Repeater {
          id: mediaRepeater
          model: (!root.isTracks && !root.isArtists) ? root.items : []

          Rectangle {
            id: mediaCard
            required property var modelData
            required property int index
            readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === mediaCard.index
            readonly property bool hovered: mediaMa.containsMouse && !root.keyboardNav

            width: Math.floor((mediaGrid.width - mediaGrid.spacing) / 2)
            height: width + 42
            radius: 0
            border.color: mediaCard.hasCursor ? Color.accent : "transparent"
            border.width: mediaCard.hasCursor ? 1 : 0
            color: mediaCard.hasCursor
              ? Style.hoverFillFor(root.foreground, Color.accent)
              : "transparent"

            HoverFill {
              anchors.fill: parent
              tint: root.foreground
              strength: 0.1
              active: mediaCard.hovered
              instant: root.keyboardNav
            }

            Column {
              anchors.fill: parent
              anchors.margins: mediaGrid.cardPadding
              spacing: Style.space(3)

              Rectangle {
                width: parent.width
                height: width
                radius: 0
                color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
                border.width: 1
                border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

                RoundedImage {
                  id: mediaArt
                  anchors.fill: parent
                  radius: 0
                  borderWidth: 1
                  borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
                  source: mediaCard.modelData.art_url || ""
                  sourceSize.width: 180
                  sourceSize.height: 180
                  visible: source !== ""
                }

                TidalLogo {
                  anchors.centerIn: parent
                  size: 32
                  color: root.foreground
                  faint: true
                  visible: !mediaArt.showingImage
                }
              }

              FadeText {
                textFormat: Text.PlainText
                width: parent.width
                text: mediaCard.modelData.title || ""
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: 11
                font.weight: Font.DemiBold
                maximumLineCount: 1
              }

              Text {
                textFormat: Text.PlainText
                width: parent.width
                text: {
                  if (root.sectionKind === "albums") {
                    var art = mediaCard.modelData.artist || ""
                    var yr = mediaCard.modelData.year
                    return yr ? (art ? (art + " · " + yr) : String(yr)) : art
                  }
                  var count = mediaCard.modelData.track_count
                  return (count !== undefined && count !== null && Number(count) > 0)
                    ? (count + (Number(count) === 1 ? " track" : " tracks"))
                    : "Playlist"
                }
                color: root.foreground
                opacity: 0.6
                font.family: root.fontFamily
                font.pixelSize: 10
                elide: Text.ElideRight
              }
            }

            CursorRules {
              anchors.fill: parent
              shown: mediaCard.hasCursor
            }

            MouseArea {
              id: mediaMa
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: root.rowHovered(mediaCard.index)
              onExited: root.rowUnhovered(mediaCard.index)
              onClicked: {
                var id = String(mediaCard.modelData.id || "")
                var title = String(mediaCard.modelData.title || "")
                var art = String(mediaCard.modelData.art_url || "")
                if (root.sectionKind === "albums") {
                  root.albumSelected(id, title, art)
                } else {
                  root.playlistSelected(id, title, art)
                }
              }
            }
          }
        }
      }

      // 3-column circular artist grid
      Grid {
        id: artistsGrid
        readonly property int cardPadding: Style.space(6)
        x: -cardPadding
        width: parent.width + 2 * cardPadding
        columns: 3
        spacing: Style.space(4)
        visible: root.isArtists

        Repeater {
          id: artistsRepeater
          model: root.isArtists ? root.items : []

          Rectangle {
            id: artistCard
            required property var modelData
            required property int index
            readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === artistCard.index
            readonly property bool hovered: artistMa.containsMouse && !root.keyboardNav

            width: Design.cardWidth(artistsGrid.width, artistsGrid.spacing, 3)
            height: artistCol.implicitHeight + 2 * artistsGrid.cardPadding
            radius: 0
            border.color: artistCard.hasCursor ? Color.accent : "transparent"
            border.width: artistCard.hasCursor ? 1 : 0
            color: artistCard.hasCursor
              ? Style.hoverFillFor(root.foreground, Color.accent)
              : "transparent"

            HoverFill {
              anchors.fill: parent
              tint: root.foreground
              strength: 0.1
              active: artistCard.hovered
              instant: root.keyboardNav
            }

            Column {
              id: artistCol
              anchors.fill: parent
              anchors.margins: artistsGrid.cardPadding
              spacing: Style.space(3)

              Rectangle {
                width: parent.width
                height: width
                radius: width / 2
                color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
                border.width: 1
                border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

                RoundedImage {
                  id: artistArt
                  anchors.fill: parent
                  radius: width / 2
                  borderWidth: 1
                  borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
                  source: artistCard.modelData.art_url || ""
                  sourceSize.width: 220
                  sourceSize.height: 220
                  visible: source !== ""
                }

                TidalLogo {
                  anchors.centerIn: parent
                  size: 28
                  color: root.foreground
                  faint: true
                  visible: !artistArt.showingImage
                }
              }

              FadeText {
                textFormat: Text.PlainText
                width: parent.width
                text: artistCard.modelData.name || artistCard.modelData.title || ""
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall || 12
                font.weight: Font.DemiBold
                horizontalAlignment: Text.AlignHCenter
                maximumLineCount: 1
              }
            }

            CursorRules {
              anchors.fill: parent
              shown: artistCard.hasCursor
            }

            MouseArea {
              id: artistMa
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: root.rowHovered(artistCard.index)
              onExited: root.rowUnhovered(artistCard.index)
              onClicked: {
                root.artistSelected(
                  String(artistCard.modelData.id || ""),
                  String(artistCard.modelData.name || artistCard.modelData.title || ""),
                  String(artistCard.modelData.art_url || "")
                )
              }
            }
          }
        }
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        visible: !root.loading && root.items.length === 0
        text: "Nothing to show right now"
        color: root.foreground
        opacity: 0.55
        font.family: root.fontFamily
        font.pixelSize: Style.font.body || 13
        horizontalAlignment: Text.AlignHCenter
        topPadding: 28
      }
    }
  }
}
