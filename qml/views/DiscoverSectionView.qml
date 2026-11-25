import QtQuick
import QtQuick.Layouts
import qs.Commons
import "../components"
import "../lib/Design.js" as Design
import "../lib/Format.js" as Format

// Expanded "View more" page for a Discover section from SearchView.
// Track sections render as a virtualised ListView with Play/Shuffle pills
// (mirroring ArtistTopTracksView); album, playlist and artist sections render
// as a virtualised GridView backed by an incremental ListModel so 100-200 item
// responses only instantiate visible cells and never rebuild seed cards when
// the full page lands.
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

  // Track sections bind straight to a plain JS array; grid sections append
  // into `gridModel` so newly fetched tail items never recreate visible cells.
  property var trackItems: []
  property var gridSeenIds: ({})
  property bool loading: false
  property int requestGeneration: 0

  readonly property bool isTracks: root.sectionKind === "tracks"
  readonly property bool isArtists: root.sectionKind === "artists"
  readonly property int gridColumns: root.isArtists ? 3 : 2
  readonly property int itemCount: root.isTracks ? root.trackItems.length : gridModel.count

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

  readonly property real naturalGridHeight: {
    if (!gridView || !gridView.headerItem) return 0
    var rows = Math.ceil(Math.max(0, gridModel.count) / Math.max(1, root.gridColumns))
    return gridView.headerItem.height + rows * gridView.cellHeight
  }
  readonly property real gridFooterHeight: {
    if (!gridView) return 0
    return root.naturalGridHeight > Math.max(0, gridView.height - root.bottomInset)
      ? root.bottomInset + Style.space(16) : 0
  }

  signal trackSelected(var track, int index)
  signal currentTrackClicked()
  signal playbackStarted()
  signal artistSelected(string id, string name, string artUrl)
  signal albumSelected(string id, string title, string artUrl)
  signal playlistSelected(string id, string title, string artUrl)

  ListModel {
    id: gridModel
  }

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

  function formatGridEntry(item, kind) {
    var id = String((item && item.id) || "")
    var title = String((item && (kind === "artists" ? (item.name || item.title) : item.title)) || "")
    var artUrl = String((item && item.art_url) || "")
    var subtitle = ""
    if (kind === "albums") {
      var art = String((item && item.artist) || "")
      var yr = item ? item.year : null
      subtitle = yr ? (art ? (art + " · " + yr) : String(yr)) : art
    } else if (kind === "playlists") {
      var count = item ? item.track_count : null
      subtitle = (count !== undefined && count !== null && Number(count) > 0)
        ? (count + (Number(count) === 1 ? " track" : " tracks"))
        : "Playlist"
    }
    return {
      itemId: id,
      itemTitle: title,
      itemSubtitle: subtitle,
      itemArtUrl: artUrl
    }
  }

  function appendGridItems(list, kind) {
    if (!list || list.length === 0) return
    var seen = root.gridSeenIds || ({})
    for (var i = 0; i < list.length; i++) {
      var entry = root.formatGridEntry(list[i], kind)
      if (entry.itemId === "" || seen[entry.itemId]) continue
      seen[entry.itemId] = true
      gridModel.append(entry)
    }
    root.gridSeenIds = seen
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

    if (requestedKind === "tracks") {
      gridModel.clear()
      root.gridSeenIds = ({})
      root.trackItems = seeds
    } else {
      root.trackItems = []
      gridModel.clear()
      root.gridSeenIds = ({})
      root.appendGridItems(seeds, requestedKind)
    }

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
        if (requestedKind === "tracks") {
          if (loaded.length > 0) root.trackItems = loaded
        } else {
          root.appendGridItems(loaded, requestedKind)
        }
      }
      root.loading = false
    })
  }

  onSectionIdChanged: root.scheduleLoad()
  onSectionKindChanged: root.scheduleLoad()
  onViewAllPathsChanged: root.scheduleLoad()
  onSvcChanged: if (root.svc && root.visible) root.scheduleLoad()
  onVisibleChanged: {
    if (root.visible && root.svc && root.itemCount === 0 && !root.loading && root.viewAllPaths && root.viewAllPaths.length > 0) {
      root.scheduleLoad()
    }
  }
  Component.onCompleted: if (root.visible) root.scheduleLoad()

  function scrollToTop() {
    tracksScrollHandler.reset()
    gridScrollHandler.reset()
    if (tracksListView) tracksListView.positionViewAtBeginning()
    if (gridView) gridView.positionViewAtBeginning()
  }

  function isCurrentTrack(track) {
    if (!root.svc || !track) return false
    var cur = String(root.svc.currentTrackId || "")
    return cur !== "" && cur === String(track.id || "")
  }

  function playAll(shuffle) {
    var list = root.toPlainList(root.trackItems)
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
    var list = root.toPlainList(root.trackItems)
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

  function openGridEntry(index) {
    if (index < 0 || index >= gridModel.count) return
    var d = gridModel.get(index)
    if (!d) return
    var id = String(d.itemId || "")
    var title = String(d.itemTitle || "")
    var art = String(d.itemArtUrl || "")
    if (root.sectionKind === "albums") {
      root.albumSelected(id, title, art)
    } else if (root.sectionKind === "playlists") {
      root.playlistSelected(id, title, art)
    } else if (root.sectionKind === "artists") {
      root.artistSelected(id, title, art)
    }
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

  function firstVisibleIndex() {
    if (root.itemCount === 0) return -1
    if (root.isTracks) {
      var stride = root.rowHeight + root.rowSpacing
      var viewTop = tracksListView.contentY + root.topBarHeight
      return Math.max(0, Math.min(root.itemCount - 1, Math.floor(Math.max(0, viewTop) / stride)))
    }
    var gTop = gridView.contentY + root.topBarHeight
    var firstRow = Math.floor(Math.max(0, gTop) / Math.max(1, gridView.cellHeight))
    return Math.max(0, Math.min(root.itemCount - 1, firstRow * root.gridColumns))
  }

  function moveCursor(dx, dy) {
    if (root.itemCount === 0) return
    root.beginKeyboardNav()
    if (root.cursorIndex < 0) {
      root.cursorIndex = root.firstVisibleIndex()
      root.ensureCursorVisible()
      return
    }
    var count = root.itemCount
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
    if (root.itemCount === 0) return
    root.beginKeyboardNav()
    if (root.cursorIndex < 0) {
      root.cursorIndex = root.firstVisibleIndex()
      root.ensureCursorVisible()
      return
    }
    if (root.isTracks) {
      var rows = Math.max(1, Math.floor((tracksListView.height - root.topBarHeight - root.bottomInset) / (root.rowHeight + root.rowSpacing)) - 1)
      root.cursorIndex = Math.max(0, Math.min(root.itemCount - 1, root.cursorIndex + direction * rows))
    } else {
      var gridRows = Math.max(1, Math.floor((gridView.height - root.topBarHeight - root.bottomInset) / Math.max(1, gridView.cellHeight)))
      root.cursorIndex = Math.max(0, Math.min(root.itemCount - 1, root.cursorIndex + direction * root.gridColumns * gridRows))
    }
    root.ensureCursorVisible()
  }

  function homeEndCursor(toEnd) {
    if (root.itemCount === 0) return
    root.beginKeyboardNav()
    root.cursorIndex = toEnd ? root.itemCount - 1 : 0
    root.ensureCursorVisible()
  }

  function activateCursor(shift) {
    if (root.isTracks) {
      if (root.cursorIndex < 0 || root.cursorIndex >= root.trackItems.length) {
        root.playAll(shift)
        return
      }
      root.playTrack(root.cursorIndex)
      return
    }
    root.openGridEntry(root.cursorIndex)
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
    var gRow = Math.floor(root.cursorIndex / Math.max(1, root.gridColumns))
    var cTop = gRow * gridView.cellHeight
    var cBottom = cTop + gridView.cellHeight - gridView.cardSpacing
    var gViewTop = gridView.contentY + root.topBarHeight
    var gViewBottom = gridView.contentY + gridView.height - root.bottomInset
    var gTarget = gridView.contentY
    if (cTop - margin < gViewTop) gTarget = cTop - margin - root.topBarHeight
    else if (cBottom + margin > gViewBottom) gTarget = cBottom + margin - (gridView.height - root.bottomInset)
    var gMaxY = Design.maxScrollY(gridView.originY, gridView.contentHeight, gridView.height)
    gTarget = Math.max(gridView.originY, Math.min(gMaxY, gTarget))
    if (Math.abs(gTarget - gridView.contentY) < 1) return
    gridScrollHandler.reset()
    gridView.contentY = gTarget
  }

  // ---- Mode 1: Tracks ListView ----------------------------------------------
  ListView {
    id: tracksListView
    anchors.fill: parent
    visible: root.isTracks
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    spacing: 0
    model: root.isTracks ? root.trackItems : []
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
          height: root.loading && root.trackItems.length === 0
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
          visible: !root.loading && root.trackItems.length === 0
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

  // ---- Mode 2: Virtualised GridView (Albums/Playlists 2-col, Artists 3-col) -
  // The view sits at `pageGutter - cardPadding` on the left and carries an
  // extra `cardSpacing` on the right so each cell's right-hand gutter falls
  // off cleanly while the artworks align with `Design.pageGutter` on both
  // sides (see Design.gridCardWidth).
  GridView {
    id: gridView
    readonly property int cardPadding: Style.space(6)
    readonly property int cardSpacing: Style.space(4)
    readonly property int cardWidth: Math.max(1, cellWidth - cardSpacing)
    readonly property int cardHeight: root.isArtists ? (cardWidth + 24) : (cardWidth + 42)

    anchors.top: parent.top
    anchors.bottom: parent.bottom
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: Design.pageGutter - cardPadding
    anchors.rightMargin: Design.pageGutter - cardPadding - cardSpacing
    visible: !root.isTracks
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    flickableDirection: Flickable.VerticalFlick
    cacheBuffer: Style.space(260)
    cellWidth: Math.max(1, Math.floor(width / Math.max(1, root.gridColumns)))
    cellHeight: cardHeight + cardSpacing
    model: root.isTracks ? null : gridModel

    SmoothScrollHandler { id: gridScrollHandler }
    ScrollAnchor { }

    header: Item {
      width: gridView.width
      height: gridHeaderCol.implicitHeight + Style.space(14)

      Column {
        id: gridHeaderCol
        x: gridView.cardPadding
        width: Math.max(0, gridView.width - 2 * gridView.cardPadding - gridView.cardSpacing)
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
          height: root.loading && gridModel.count === 0
            ? Math.max(40, gridView.height - y - root.bottomInset - Style.space(24))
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
          visible: !root.loading && gridModel.count === 0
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

    delegate: Item {
      id: gridCell
      required property int index
      required property string itemId
      required property string itemTitle
      required property string itemSubtitle
      required property string itemArtUrl

      width: gridView.cellWidth
      height: gridView.cellHeight

      Rectangle {
        id: card
        readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === gridCell.index
        readonly property bool hovered: cardMa.containsMouse && !root.keyboardNav

        x: 0
        y: 0
        width: gridView.cardWidth
        height: gridView.cardHeight
        radius: 0
        border.color: card.hasCursor ? Color.accent : "transparent"
        border.width: card.hasCursor ? 1 : 0
        color: card.hasCursor
          ? Style.hoverFillFor(root.foreground, Color.accent)
          : "transparent"

        HoverFill {
          anchors.fill: parent
          tint: root.foreground
          strength: 0.1
          active: card.hovered
          instant: root.keyboardNav
        }

        Column {
          anchors.fill: parent
          anchors.margins: gridView.cardPadding
          spacing: Style.space(3)

          Rectangle {
            width: parent.width
            height: width
            radius: root.isArtists ? width / 2 : 0
            color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
            border.width: 1
            border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

            RoundedImage {
              id: cardArt
              anchors.fill: parent
              radius: root.isArtists ? width / 2 : 0
              borderWidth: 1
              borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
              source: gridCell.itemArtUrl
              // Matches SearchView's 220x220 so the first cards hit Qt's pixmap cache.
              sourceSize.width: 220
              sourceSize.height: 220
              visible: source !== ""
            }

            TidalLogo {
              anchors.centerIn: parent
              size: root.isArtists ? 28 : 32
              color: root.foreground
              faint: true
              visible: !cardArt.showingImage
            }
          }

          FadeText {
            textFormat: Text.PlainText
            width: parent.width
            text: gridCell.itemTitle
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: root.isArtists ? (Style.font.bodySmall || 12) : 11
            font.weight: Font.DemiBold
            horizontalAlignment: root.isArtists ? Text.AlignHCenter : Text.AlignLeft
            maximumLineCount: 1
          }

          Text {
            textFormat: Text.PlainText
            width: parent.width
            visible: !root.isArtists && gridCell.itemSubtitle !== ""
            text: gridCell.itemSubtitle
            color: root.foreground
            opacity: 0.6
            font.family: root.fontFamily
            font.pixelSize: 10
            elide: Text.ElideRight
          }
        }

        CursorRules {
          anchors.fill: parent
          shown: card.hasCursor
        }

        MouseArea {
          id: cardMa
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onEntered: root.rowHovered(gridCell.index)
          onExited: root.rowUnhovered(gridCell.index)
          onClicked: root.openGridEntry(gridCell.index)
        }
      }
    }

    footer: Item {
      width: gridView.width
      height: root.gridFooterHeight
    }
  }
}
