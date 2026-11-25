import QtQuick
import QtQuick.Layouts
import qs.Commons
import "../components"
import "../lib/Design.js" as Design
import "../lib/Format.js" as Format
import "../lib/Search.js" as Search

Item {
  id: root

  property bool alive: true
  Component.onDestruction: {
    root.alive = false
    searchTimer.stop()
  }

  property var svc: null
  property color foreground: Color.popups.text
  property string fontFamily: Style.font.menuFamily
  property real bottomInset: 0
  property string searchQuery: ""
  // Height of the floating PlayerHeader overlay. Content starts below it and
  // scrolls underneath its frosted-glass back button and search bar.
  readonly property int topBarHeight: 52

  signal trackSelected(var track)
  signal currentTrackClicked()
  signal artistSelected(string id, string name, string artUrl)
  signal albumSelected(string id, string title, string artUrl)
  signal playlistSelected(string id, string title, string artUrl)
  signal discoverSectionSelected(var section)
  signal queryRequested(string query)
  signal cancelClicked()

  readonly property int maxRecentSearches: 6
  readonly property var recentSearches: {
    var list = (svc && svc.recentSearches) ? svc.recentSearches : []
    return root.toPlainList(list, root.maxRecentSearches)
  }
  readonly property var discoverSections: (svc && svc.discoverSections) ? svc.discoverSections : []
  property bool discoverLoading: false
  property int discoverGeneration: 0

  // QML converts JS arrays nested inside `var` properties to QVariantList,
  // which fails `Array.isArray` and lacks `.slice()`. Always materialise a
  // plain JS array before slicing or passing into JS helpers.
  function toPlainList(value, limit) {
    var out = []
    if (!value || value.length === undefined) return out
    var count = limit !== undefined ? Math.min(limit, value.length) : value.length
    for (var i = 0; i < count; i++) out.push(value[i])
    return out
  }

  // One catalogue search per query returns all four types; the pills below
  // the search bar filter that result set client-side.
  property var results: ({ tracks: [], artists: [], albums: [], playlists: [] })
  property bool searching: false
  property int searchGeneration: 0
  // Query `results` belong to, so coming back from a result page keeps them
  // instead of clearing and searching again.
  property string resultsQuery: ""
  // "top" shows the mixed list; the other values show one result type.
  property string filter: "top"

  readonly property int topLimit: 20
  readonly property int filterLimit: 10
  readonly property int shelfPreviewLimit: 3

  // Filter pills: "All" is the mixed list.
  readonly property var filterPillsModel: [
    { key: "top", label: "All" },
    { key: "tracks", label: "Tracks" },
    { key: "artists", label: "Artists" },
    { key: "albums", label: "Albums" },
    { key: "playlists", label: "Playlists" }
  ]

  function refreshDiscover() {
    if (!root.svc || !root.svc.loggedIn) {
      root.discoverLoading = false
      return
    }
    var generation = ++root.discoverGeneration
    if (root.discoverSections.length === 0) root.discoverLoading = true
    root.svc.fetchDiscover(function() {
      if (!root || !root.alive || generation !== root.discoverGeneration) return
      root.discoverLoading = false
    })
  }

  function sectionItems(section) {
    if (!section) return []
    if (section.kind === "tracks") return root.toPlainList(section.tracks)
    if (section.kind === "albums") return root.toPlainList(section.albums)
    if (section.kind === "playlists") return root.toPlainList(section.playlists)
    if (section.kind === "artists") return root.toPlainList(section.artists)
    return []
  }

  function isCurrentTrack(track) {
    if (!root.svc || !track) return false
    var cur = String(root.svc.currentTrackId || "")
    return cur !== "" && cur === String(track.id || "")
  }

  function playDiscoverTrack(section, index) {
    if (!root.svc || !section) return
    var tracks = root.toPlainList(section.tracks)
    if (index < 0 || index >= tracks.length) return
    var track = tracks[index]
    if (!Format.isTrackAvailable(track)) return
    if (root.isCurrentTrack(track)) {
      root.currentTrackClicked()
      return
    }
    var ctx = {
      type: "discover",
      id: "",
      title: section.title || "Discover",
      artUrl: ""
    }
    root.svc.playContext(tracks, index, ctx)
    root.trackSelected(track)
  }

  function performSearch(query) {
    var q = (query || "").trim()
    var generation = ++root.searchGeneration
    searchTimer.stop()
    if (q === root.resultsQuery && !root.searching) return
    if (!q) {
      root.results = { tracks: [], artists: [], albums: [], playlists: [] }
      root.resultsQuery = ""
      root.searching = false
      return
    }
    if (!root.svc) {
      root.searching = false
      return
    }
    root.searching = true
    root.svc.search(q, function(data) {
      if (!root || !root.alive || generation !== root.searchGeneration || !root.visible || root.searchQuery.trim() !== q) return
      root.results = data || { tracks: [], artists: [], albums: [], playlists: [] }
      root.resultsQuery = q
      root.searching = false
    })
  }

  function artistLabel(track) {
    var names = []
    if (track && track.artists && track.artists.length) {
      for (var i = 0; i < track.artists.length; i++) {
        if (track.artists[i] && track.artists[i].name) names.push(track.artists[i].name)
      }
    }
    if (names.length === 0 && track && track.artist) names.push(track.artist)
    return names.join(", ")
  }

  // One row shape for every result kind, so the mixed list and the per-type
  // filters share the same delegate.
  function makeRow(kind, item, withType) {
    var row = {
      kind: kind,
      id: item.id || "",
      title: item.title || item.name || "",
      artUrl: item.art_url || "",
      available: kind !== "track" || Format.isTrackAvailable(item),
      raw: item
    }
    var parts = []
    if (kind === "track") {
      if (withType) parts.push("Track")
      var artists = root.artistLabel(item)
      if (artists) parts.push(artists)
    } else if (kind === "artist") {
      if (withType) parts.push("Artist")
      if (item.fans) parts.push(item.fans)
    } else if (kind === "album") {
      var releaseType = item.release_type === "SINGLE" ? "Single" : (item.release_type === "EP" ? "EP" : "Album")
      // Singles read artist · Single · year; albums keep the type first.
      if (releaseType === "Album") {
        if (withType) parts.push(releaseType)
        if (item.artist) parts.push(item.artist)
      } else {
        if (item.artist) parts.push(item.artist)
        parts.push(releaseType)
      }
      if (item.year) parts.push(String(item.year))
    } else {
      if (withType) parts.push("Playlist")
      if (item.track_count) {
        parts.push(item.track_count + (item.track_count === 1 ? " track" : " tracks"))
      }
    }
    row.subtitle = parts.join(" · ")
    return row
  }

  // Top view: relevance ranked across the four lists. Matching each item's own
  // name (and an artist credit for tracks/albums) keeps an exact artist hit on
  // top instead of a popular track that only matched through its artist.
  readonly property var resultRows: {
    var out = []
    var max = root.filter === "top" ? root.topLimit : root.filterLimit
    if (root.filter === "top") {
      var entries = Search.rank(root.results, root.resultsQuery, max)
      for (var e = 0; e < entries.length; e++) {
        out.push(root.makeRow(entries[e].kind, entries[e].item, true))
      }
    } else {
      var items = root.results[root.filter] || []
      var kind = root.filter.slice(0, -1)
      for (var n = 0; n < items.length && n < max; n++) {
        out.push(root.makeRow(kind, items[n], false))
      }
    }
    return out
  }

  readonly property bool resultsLoaded: !root.searching && root.resultsQuery === root.searchQuery.trim()

  readonly property string emptyMessage: {
    if (root.filter === "tracks") return "No tracks found"
    if (root.filter === "artists") return "No artists found"
    if (root.filter === "albums") return "No albums found"
    if (root.filter === "playlists") return "No playlists found"
    return "No results"
  }

  function activateRow(row) {
    if (!row) return
    if (row.kind === "track" && row.available === false) return
    if (root.svc && root.searchQuery.trim()) root.svc.addRecentSearch(root.searchQuery.trim())
    if (row.kind === "track") {
      var cur = root.svc ? String(root.svc.currentTrackId || "") : ""
      if (cur !== "" && cur === String(row.id || "")) {
        root.currentTrackClicked()
        return
      }
      if (root.svc) root.svc.playQueue([row.raw], 0)
      root.trackSelected(row.raw)
    } else if (row.kind === "artist") {
      root.artistSelected(row.id, row.title, row.artUrl)
    } else if (row.kind === "album") {
      root.albumSelected(row.id, row.title, row.artUrl)
    } else if (row.kind === "playlist") {
      root.playlistSelected(row.id, row.title, row.artUrl)
    }
  }

  // Called by MiniPlayer on fresh navigation (push/setFace). Back-navigation
  // keeps the results and their scroll position.
  function scrollToTop() {
    scrollHandler.reset()
    if (searchFlickable.contentY !== 0) searchFlickable.contentY = 0
  }

  signal queryFocusRequested()

  // ---- Keyboard cursor --------------------------------------------------------
  // Results mode (`searchQuery !== ""`):
  //   cursorIndex: -1 = none, 0 = filter pills, 1..N = result rows (index - 1).
  // Pre-search mode (`searchQuery === ""`):
  //   cursorIndex: -1 = none, 1..M = flat slot across recent pills + Discover items.

  property int cursorIndex: -1
  readonly property bool cursorOnPills: root.pillsActive && cursorIndex === 0
  readonly property bool pillsActive: root.searchQuery !== ""

  // Pre-search navigation map: recent pills followed by each Discover section's
  // preview items, plus their logical rows for arrow/hjkl movement.
  readonly property var preSearchMap: {
    var entries = []
    var rows = []
    var recents = root.recentSearches || []
    if (recents.length > 0) {
      var recentRow = []
      for (var r = 0; r < recents.length; r++) {
        var slotIdx = entries.length + 1
        entries.push({ kind: "recent", recentIndex: r, data: recents[r] })
        recentRow.push(slotIdx)
      }
      rows.push(recentRow)
    }
    var sections = root.discoverSections || []
    for (var s = 0; s < sections.length; s++) {
      var sec = sections[s]
      var items = root.sectionItems(sec)
      var count = Math.min(root.shelfPreviewLimit, items.length)
      if (count <= 0) continue
      if (sec.kind === "tracks") {
        for (var t = 0; t < count; t++) {
          var tSlot = entries.length + 1
          entries.push({ kind: "track", sectionIndex: s, itemIndex: t, section: sec, data: items[t] })
          rows.push([tSlot])
        }
      } else {
        var cardRow = []
        for (var c = 0; c < count; c++) {
          var cSlot = entries.length + 1
          entries.push({ kind: sec.kind, sectionIndex: s, itemIndex: c, section: sec, data: items[c] })
          cardRow.push(cSlot)
        }
        rows.push(cardRow)
      }
    }
    return { entries: entries, rows: rows }
  }

  function preSearchSlotFor(sectionIndex, itemIndex) {
    var entries = root.preSearchMap.entries
    for (var i = 0; i < entries.length; i++) {
      var e = entries[i]
      if (e.kind !== "recent" && e.sectionIndex === sectionIndex && e.itemIndex === itemIndex) {
        return i + 1
      }
    }
    return -1
  }

  function preSearchPosition(slotIndex) {
    var rows = root.preSearchMap.rows
    for (var r = 0; r < rows.length; r++) {
      var c = rows[r].indexOf(slotIndex)
      if (c !== -1) return { row: r, col: c }
    }
    return { row: -1, col: -1 }
  }

  function preSearchDelegate(slotIndex) {
    var idx = slotIndex - 1
    var entries = root.preSearchMap.entries
    if (idx < 0 || idx >= entries.length) return null
    var entry = entries[idx]
    if (entry.kind === "recent") return recentRepeater.itemAt(entry.recentIndex)
    var secItem = discoverSectionRepeater.itemAt(entry.sectionIndex)
    if (!secItem || typeof secItem.delegateAt !== "function") return null
    return secItem.delegateAt(entry.itemIndex)
  }

  function resetCursor() {
    root.cursorIndex = -1
    root.hoveredIndex = -1
    root.keyboardNav = false
  }

  // Pointer/keyboard exclusivity: an arrow key hides the hover highlight and
  // shows the cursor; moving the real pointer hands the list back to the
  // mouse.
  property bool keyboardNav: false
  property int hoveredIndex: -1

  // Any real pointer move hands the list back to the mouse. The handler sits
  // on the stationary view root and only counts position changes, so repaints
  // and rows scrolling under a still cursor leave keyboard mode alone.
  property real lastPointerX: -10000
  property real lastPointerY: -10000

  HoverHandler {
    id: pointerWatcher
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

  function firstVisibleIndex() {
    var viewTop = searchFlickable.contentY + root.topBarHeight
    if (root.searchQuery === "") {
      var count = root.preSearchMap.entries.length
      if (count === 0) return -1
      for (var i = 1; i <= count; i++) {
        var el = root.preSearchDelegate(i)
        if (!el) continue
        if (el.mapToItem(searchFlickable.contentItem, 0, 0).y + el.height > viewTop + 1) return i
      }
      return 1
    }
    var rCount = root.resultRows.length
    if (rCount === 0) return 1
    for (var j = 0; j < rCount; j++) {
      var row = resultRepeater.itemAt(j)
      if (!row) continue
      if (row.mapToItem(searchFlickable.contentItem, 0, 0).y + row.height > viewTop + 1) return j + 1
    }
    return 1
  }

  function moveCursor(dx, dy) {
    root.beginKeyboardNav()
    if (root.searchQuery === "") {
      var rows = root.preSearchMap.rows
      if (rows.length === 0) {
        if (dy < 0) {
          root.cursorIndex = -1
          root.keyboardNav = false
          root.queryFocusRequested()
        }
        return
      }
      if (root.cursorIndex < 1) {
        if (dy > 0) {
          root.cursorIndex = rows[0][0]
          root.ensureCursorVisible()
        } else if (dy < 0) {
          root.cursorIndex = -1
          root.keyboardNav = false
          root.queryFocusRequested()
        }
        return
      }
      var pos = root.preSearchPosition(root.cursorIndex)
      if (pos.row < 0) {
        root.cursorIndex = rows[0][0]
        root.ensureCursorVisible()
        return
      }
      if (dy < 0 && pos.row === 0) {
        root.cursorIndex = -1
        root.keyboardNav = false
        root.queryFocusRequested()
        return
      }
      var nextRow = pos.row
      var nextCol = pos.col
      if (dy !== 0) {
        nextRow = Math.max(0, Math.min(rows.length - 1, pos.row + dy))
        nextCol = Math.min(pos.col, rows[nextRow].length - 1)
      } else if (dx !== 0) {
        nextCol = Math.max(0, Math.min(rows[nextRow].length - 1, pos.col + dx))
      }
      root.cursorIndex = rows[nextRow][nextCol]
      root.ensureCursorVisible()
      return
    }

    var count = root.resultRows.length
    if (dy > 0) {
      if (root.cursorIndex < 0) {
        // From the search field: results when there are any, else the pills.
        root.cursorIndex = count > 0 ? 1 : (root.pillsActive ? 0 : -1)
        root.ensureCursorVisible()
        return
      }
      if (root.cursorIndex === 0) {
        root.cursorIndex = count > 0 ? 1 : 0
        root.ensureCursorVisible()
        return
      }
      if (count === 0) return
      root.cursorIndex = Math.min(count, root.cursorIndex + dy)
      root.ensureCursorVisible()
      return
    }
    if (dy < 0) {
      if (root.cursorIndex <= 0 || (root.cursorIndex === 1 && !root.pillsActive)) {
        // Up from the pills or with no cursor hands focus to the field.
        root.cursorIndex = -1
        root.keyboardNav = false
        root.queryFocusRequested()
        return
      }
      root.cursorIndex = (root.cursorIndex === 1 && root.pillsActive) ? 0 : Math.max(1, root.cursorIndex - 1)
      root.ensureCursorVisible()
      return
    }
    if (dx !== 0 && root.cursorIndex === 0) root.cycleFilter(dx)
  }

  function cycleFilter(direction) {
    var keys = ["top", "tracks", "artists", "albums", "playlists"]
    var idx = keys.indexOf(root.filter)
    if (idx < 0) idx = 0
    root.filter = keys[(idx + direction + keys.length) % keys.length]
  }

  function pageCursor(direction) {
    root.beginKeyboardNav()
    if (root.searchQuery === "") {
      var rows = root.preSearchMap.rows
      if (rows.length === 0) return
      if (root.cursorIndex < 1) {
        root.cursorIndex = root.firstVisibleIndex()
        root.ensureCursorVisible()
        return
      }
      var pos = root.preSearchPosition(root.cursorIndex)
      if (pos.row < 0) return
      var targetRow = Math.max(0, Math.min(rows.length - 1, pos.row + direction * 2))
      root.cursorIndex = rows[targetRow][Math.min(pos.col, rows[targetRow].length - 1)]
      root.ensureCursorVisible()
      return
    }
    var count = root.resultRows.length
    if (count === 0) return
    var rowsCount = Math.max(1, Math.floor(searchFlickable.height / 54) - 1)
    if (root.cursorIndex < 1) root.cursorIndex = root.firstVisibleIndex()
    else root.cursorIndex = Math.max(1, Math.min(count, root.cursorIndex + direction * rowsCount))
    root.ensureCursorVisible()
  }

  function homeEndCursor(toEnd) {
    root.beginKeyboardNav()
    if (root.searchQuery === "") {
      var count = root.preSearchMap.entries.length
      if (count === 0) return
      root.cursorIndex = toEnd ? count : 1
      root.ensureCursorVisible()
      return
    }
    var rCount = root.resultRows.length
    if (rCount === 0) return
    root.cursorIndex = toEnd ? rCount : 1
    root.ensureCursorVisible()
  }

  function activateCursor() {
    if (root.searchQuery === "") {
      var idx = root.cursorIndex - 1
      var entries = root.preSearchMap.entries
      if (idx < 0 || idx >= entries.length) return
      var entry = entries[idx]
      if (entry.kind === "recent") {
        var q = typeof entry.data === "string" ? entry.data : (entry.data.title || "")
        if (q === "") return
        root.queryRequested(q)
        root.performSearch(q)
      } else if (entry.kind === "track") {
        root.playDiscoverTrack(entry.section, entry.itemIndex)
      } else if (entry.kind === "albums") {
        var a = entry.data
        root.albumSelected(String(a.id || ""), String(a.title || ""), String(a.art_url || ""))
      } else if (entry.kind === "playlists") {
        var p = entry.data
        root.playlistSelected(String(p.id || ""), String(p.title || ""), String(p.art_url || ""))
      } else if (entry.kind === "artists") {
        var ar = entry.data
        root.artistSelected(String(ar.id || ""), String(ar.name || ""), String(ar.art_url || ""))
      }
      return
    }
    var rowIndex = root.cursorIndex - 1
    if (rowIndex < 0 || rowIndex >= root.resultRows.length) return
    root.activateRow(root.resultRows[rowIndex])
  }

  function ensureCursorVisible() {
    var item = root.searchQuery === ""
      ? root.preSearchDelegate(root.cursorIndex)
      : (root.cursorIndex === 0
        ? filterPills
        : (root.cursorIndex >= 1 ? resultRepeater.itemAt(root.cursorIndex - 1) : null))
    if (!item) return
    var top = item.mapToItem(searchFlickable.contentItem, 0, 0).y
    var bottom = top + item.height
    var viewTop = searchFlickable.contentY + root.topBarHeight
    // Keep the row above the collapsed player docked at the bottom.
    var viewBottom = searchFlickable.contentY + searchFlickable.height - root.bottomInset
    var margin = Style.space(8)
    var target = searchFlickable.contentY
    if (top - margin < viewTop) target = top - margin - root.topBarHeight
    else if (bottom + margin > viewBottom) target = bottom + margin - (searchFlickable.height - root.bottomInset)
    var maxY = Math.max(0, searchFlickable.contentHeight - searchFlickable.height)
    target = Math.max(0, Math.min(maxY, target))
    if (Math.abs(target - searchFlickable.contentY) < 1) return
    scrollHandler.reset()
    searchFlickable.contentY = target
  }

  onFilterChanged: {
    if (root.cursorIndex > 0) root.cursorIndex = -1
    root.scrollToTop()
  }

  onSearchQueryChanged: {
    if (root.searchQuery === "") {
      root.filter = "top"
      root.scrollToTop()
      if (root.visible) root.refreshDiscover()
    }
    root.cursorIndex = -1
    searchTimer.restart()
  }

  Timer {
    id: searchTimer
    interval: 300
    repeat: false
    onTriggered: if (root.alive) root.performSearch(root.searchQuery)
  }

  onSvcChanged: if (root.svc && root.visible && root.searchQuery.trim() === "") root.refreshDiscover()

  onVisibleChanged: {
    if (!root.visible) {
      searchTimer.stop()
      root.searchGeneration++
      root.searching = false
      return
    }
    searchTimer.stop()
    var q = root.searchQuery.trim()
    if (!q) {
      root.searchGeneration++
      root.results = { tracks: [], artists: [], albums: [], playlists: [] }
      root.resultsQuery = ""
      root.searching = false
      root.refreshDiscover()
    } else if (root.resultsQuery !== q) {
      root.performSearch(q)
    }
  }

  Component.onCompleted: {
    if (root.visible && root.searchQuery.trim() === "") root.refreshDiscover()
  }

  Flickable {
    id: searchFlickable
    anchors.fill: parent
    contentHeight: Design.scrollContentHeight(contentCol.y + contentCol.implicitHeight, searchFlickable.height, root.bottomInset, 24)
    clip: true
    boundsBehavior: Flickable.StopAtBounds

    SmoothScrollHandler { id: scrollHandler }

    Column {
      id: contentCol
      // Start below the floating PlayerHeader and scroll underneath its
      // frosted-glass back button and search bar.
      y: root.topBarHeight + (filterPills.visible ? Style.space(12) : Style.space(16))
      // Inset so headings and pills sit on the content line; track and result
      // rows escape it to the panel edges and 3-column cards overhang by their
      // own padding (see Design.pageGutter).
      x: Design.pageGutter
      width: searchFlickable.width - 2 * Design.pageGutter
      spacing: filterPills.visible ? Style.space(12) : Style.space(18)

      // Filter pills below the search bar while a query is active. "All" is
      // the mixed list. Living inside the Flickable lets results scroll
      // cleanly beneath the floating glass header with no hard seam.
      RowLayout {
        id: filterPills
        width: parent.width
        spacing: 8
        visible: root.searchQuery !== ""

        Repeater {
          model: root.filterPillsModel

          Rectangle {
            id: pill
            required property var modelData
            Layout.fillWidth: true
            Layout.preferredWidth: pillText.implicitWidth + 16
            Layout.preferredHeight: 30
            radius: 15
            readonly property bool hasCursor: root.keyboardNav && root.cursorOnPills && root.filter === pill.modelData.key
            border.color: hasCursor ? Color.accent : "transparent"
            border.width: hasCursor ? 1 : 0
            color: root.filter === pill.modelData.key
              ? Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.25)
              : (pillMa.containsMouse ? Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.16) : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.09))

            Text {
              id: pillText
              textFormat: Text.PlainText
              anchors.centerIn: parent
              text: pill.modelData.label
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall || 12
              font.weight: Font.DemiBold
            }

            MouseArea {
              id: pillMa
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.filter = pill.modelData.key
            }
          }
        }
      }

      // Case A: Pre-search view (Recent Searches pills + Discover shelves)
      Column {
        width: parent.width
        spacing: Style.space(18)
        visible: root.searchQuery === ""

        // 1. Recent Searches as compact wrapping pills so Discover starts
        // immediately above the fold.
        Column {
          width: parent.width
          spacing: Style.space(8)
          visible: root.recentSearches.length > 0

          RowLayout {
            width: parent.width

            Text {
              textFormat: Text.PlainText
              Layout.fillWidth: true
              Layout.fillHeight: true
              verticalAlignment: Text.AlignVCenter
              text: "Recent searches"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.subtitle || 15
              font.weight: Font.Bold
            }

            Rectangle {
              Layout.preferredWidth: 28
              Layout.preferredHeight: 28
              Layout.alignment: Qt.AlignVCenter
              radius: 14
              color: clearAllMa.containsMouse ? Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12) : "transparent"

              SvgIcon {
                anchors.centerIn: parent
                size: 14
                color: root.foreground
                opacity: 0.6
                source: Qt.resolvedUrl("../../assets/icons/close.svg")
              }

              MouseArea {
                id: clearAllMa
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: if (root.svc) root.svc.clearRecentSearches()
              }

              ButtonToolTip {
                host: clearAllMa
                text: "Clear recent searches"
                fontFamily: root.fontFamily
              }
            }
          }

          Flow {
            id: recentFlow
            width: parent.width
            spacing: 6

            Repeater {
              id: recentRepeater
              model: root.recentSearches

              Rectangle {
                id: recentPill
                required property var modelData
                required property int index
                readonly property string queryText: typeof recentPill.modelData === "string"
                  ? recentPill.modelData : (recentPill.modelData.title || "")
                readonly property int slotIndex: recentPill.index + 1
                readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === recentPill.slotIndex
                readonly property bool hovered: recentMa.containsMouse && !root.keyboardNav

                width: Math.min(recentFlow.width, recentPillRow.implicitWidth + 20)
                height: 30
                radius: 15
                border.color: recentPill.hasCursor ? Color.accent : "transparent"
                border.width: recentPill.hasCursor ? 1 : 0
                color: recentPill.hasCursor
                  ? Style.hoverFillFor(root.foreground, Color.accent)
                  : (recentPill.hovered
                    ? Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.16)
                    : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.09))

                Row {
                  id: recentPillRow
                  anchors.verticalCenter: parent.verticalCenter
                  x: 10
                  spacing: 6

                  SvgIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    size: 12
                    color: root.foreground
                    opacity: 0.65
                    source: Qt.resolvedUrl("../../assets/icons/search.svg")
                  }

                  Text {
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    text: recentPill.queryText
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall || 12
                    font.weight: Font.Medium
                    elide: Text.ElideRight
                    width: Math.min(implicitWidth, Math.max(0, recentFlow.width - 40))
                  }
                }

                MouseArea {
                  id: recentMa
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onEntered: root.rowHovered(recentPill.slotIndex)
                  onExited: root.rowUnhovered(recentPill.slotIndex)
                  onClicked: {
                    root.queryRequested(recentPill.queryText)
                    root.performSearch(recentPill.queryText)
                  }
                }
              }
            }
          }
        }

        // 2. Discover loading spinner (only while cold; never blocks typing)
        Item {
          width: parent.width
          height: root.discoverLoading && root.discoverSections.length === 0
            ? Math.max(80, searchFlickable.height - contentCol.y - y - root.bottomInset - Style.space(24))
            : 0
          visible: height > 0

          TidalLogo {
            anchors.centerIn: parent
            size: 32
            color: root.foreground
            pulsing: root.discoverLoading
          }
        }

        // 3. Discover sections: single rows of 3 per category + Artists at bottom
        Repeater {
          id: discoverSectionRepeater
          model: root.discoverSections

          Column {
            id: discoverSection
            required property var modelData
            required property int index
            readonly property string sectionKind: discoverSection.modelData.kind || ""
            readonly property var sectionList: root.sectionItems(discoverSection.modelData).slice(0, root.shelfPreviewLimit)
            readonly property bool hasViewAll: Boolean(
              discoverSection.modelData
              && discoverSection.modelData.view_all
              && discoverSection.modelData.view_all.length > 0
            )

            width: parent.width
            spacing: discoverSection.sectionKind === "tracks" ? Style.space(6) : Style.space(8)
            visible: discoverSection.sectionList.length > 0

            function delegateAt(itemIndex) {
              if (discoverSection.sectionKind === "tracks") return discoverTrackRepeater.itemAt(itemIndex)
              if (discoverSection.sectionKind === "artists") return discoverArtistRepeater.itemAt(itemIndex)
              return discoverCardRepeater.itemAt(itemIndex)
            }

            RowLayout {
              width: parent.width
              spacing: 8

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: discoverSection.modelData.title || ""
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle || 15
                font.weight: Font.Bold
                elide: Text.ElideRight
              }

              ViewAllButton {
                text: "View more"
                visible: discoverSection.hasViewAll
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: root.discoverSectionSelected(discoverSection.modelData)
              }
            }

            // Track shelf: 3 full-bleed rows
            Column {
              width: parent.width
              spacing: 0
              visible: discoverSection.sectionKind === "tracks"

              Repeater {
                id: discoverTrackRepeater
                model: discoverSection.sectionKind === "tracks" ? discoverSection.sectionList : []

                Rectangle {
                  id: dTrackRow
                  required property var modelData
                  required property int index
                  readonly property int slotIndex: root.preSearchSlotFor(discoverSection.index, dTrackRow.index)
                  readonly property bool isCurrent: root.isCurrentTrack(dTrackRow.modelData)
                  readonly property bool isAvailable: Format.isTrackAvailable(dTrackRow.modelData)
                  readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === dTrackRow.slotIndex
                  readonly property bool hovered: dTrackHover.hovered && !root.keyboardNav

                  x: -Design.pageGutter
                  width: contentCol.width + 2 * Design.pageGutter
                  height: 50
                  radius: 0
                  color: dTrackRow.hasCursor
                    ? Style.hoverFillFor(root.foreground, Color.accent)
                    : (dTrackRow.isCurrent
                      ? Qt.rgba(Color.accent.r, Color.accent.g, Color.accent.b, 0.15)
                      : "transparent")

                  HoverFill {
                    anchors.fill: parent
                    tint: dTrackRow.isCurrent ? Color.accent : root.foreground
                    strength: 0.08
                    active: dTrackRow.hovered && dTrackRow.isAvailable
                    instant: root.keyboardNav
                  }

                  RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: Design.pageGutter
                    anchors.rightMargin: Design.pageGutter
                    spacing: 10
                    opacity: dTrackRow.isAvailable ? 1.0 : 0.4

                    Rectangle {
                      Layout.alignment: Qt.AlignVCenter
                      Layout.preferredWidth: 36
                      Layout.preferredHeight: 36
                      radius: 2
                      color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
                      border.width: 1
                      border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

                      RoundedImage {
                        id: dTrackArt
                        anchors.fill: parent
                        radius: 2
                        borderWidth: 1
                        borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
                        source: dTrackRow.modelData.art_url || ""
                        sourceSize.width: 80
                        sourceSize.height: 80
                        visible: source !== ""
                      }

                      TidalLogo {
                        anchors.centerIn: parent
                        size: 16
                        color: root.foreground
                        faint: true
                        visible: !dTrackArt.showingImage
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
                          id: dTrackTitle
                          textFormat: Text.PlainText
                          text: dTrackRow.modelData.title || ""
                          color: dTrackRow.isCurrent ? Color.accent : root.foreground
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.bodySmall || 12
                          font.weight: dTrackRow.isCurrent ? Font.Bold : Font.DemiBold
                          width: Math.min(implicitWidth, Math.max(0, parent.width - (dTrackRow.modelData.explicit ? 18 : 0)))
                        }

                        Rectangle {
                          width: 12
                          height: 12
                          radius: 2
                          anchors.verticalCenter: dTrackTitle.verticalCenter
                          color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.2)
                          visible: !!dTrackRow.modelData.explicit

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
                        enabled: dTrackRow.isAvailable
                        interactive: dTrackRow.isAvailable
                        artists: dTrackRow.modelData.artists || []
                        fallbackText: dTrackRow.modelData.artist || ""
                        fallbackArtistId: dTrackRow.modelData.artist_id || ""
                        foreground: root.foreground
                        textOpacity: dTrackRow.isCurrent ? 0.85 : 0.6
                        fontFamily: root.fontFamily
                        fontPixelSize: Style.font.caption || 10
                        onArtistClicked: function(id, name) { root.artistSelected(id, name, "") }
                      }
                    }

                    EqualizerBars {
                      Layout.alignment: Qt.AlignVCenter
                      visible: dTrackRow.isCurrent && Boolean(root.svc && root.svc.playing)
                      playing: Boolean(root.svc && root.svc.playing)
                      barColor: Color.accent
                      width: 12
                      height: 12
                    }

                    Text {
                      Layout.alignment: Qt.AlignVCenter
                      Layout.preferredWidth: implicitWidth
                      textFormat: Text.PlainText
                      text: dTrackRow.modelData.duration ? Format.formatDuration(dTrackRow.modelData.duration) : ""
                      color: root.foreground
                      opacity: 0.5
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption || 10
                      visible: text !== ""
                    }
                  }

                  CursorRules {
                    anchors.fill: parent
                    shown: dTrackRow.hasCursor
                  }

                  HoverHandler {
                    id: dTrackHover
                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                    onHoveredChanged: {
                      if (hovered) root.rowHovered(dTrackRow.slotIndex)
                      else root.rowUnhovered(dTrackRow.slotIndex)
                    }
                  }

                  MouseArea {
                    anchors.fill: parent
                    z: -1
                    hoverEnabled: true
                    cursorShape: dTrackRow.isAvailable ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: if (dTrackRow.isAvailable) root.playDiscoverTrack(discoverSection.modelData, dTrackRow.index)
                  }
                }
              }
            }

            // Album / Playlist shelf: single row of 3 overhanging square cards
            Grid {
              id: discoverCardsGrid
              readonly property int cardPadding: Style.space(6)
              x: -cardPadding
              width: parent.width + 2 * cardPadding
              columns: 3
              spacing: Style.space(4)
              visible: discoverSection.sectionKind === "albums" || discoverSection.sectionKind === "playlists"

              Repeater {
                id: discoverCardRepeater
                model: (discoverSection.sectionKind === "albums" || discoverSection.sectionKind === "playlists")
                  ? discoverSection.sectionList : []

                Rectangle {
                  id: dCard
                  required property var modelData
                  required property int index
                  readonly property int slotIndex: root.preSearchSlotFor(discoverSection.index, dCard.index)
                  readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === dCard.slotIndex
                  readonly property bool hovered: dCardMa.containsMouse && !root.keyboardNav

                  width: Design.cardWidth(discoverCardsGrid.width, discoverCardsGrid.spacing, 3)
                  height: dCardCol.implicitHeight + 2 * discoverCardsGrid.cardPadding
                  radius: 0
                  border.color: dCard.hasCursor ? Color.accent : "transparent"
                  border.width: dCard.hasCursor ? 1 : 0
                  color: dCard.hasCursor
                    ? Style.hoverFillFor(root.foreground, Color.accent)
                    : "transparent"

                  HoverFill {
                    anchors.fill: parent
                    tint: root.foreground
                    strength: 0.1
                    active: dCard.hovered
                    instant: root.keyboardNav
                  }

                  Column {
                    id: dCardCol
                    anchors.fill: parent
                    anchors.margins: discoverCardsGrid.cardPadding
                    spacing: Style.space(3)

                    Rectangle {
                      width: parent.width
                      height: width
                      radius: 0
                      color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
                      border.width: 1
                      border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

                      RoundedImage {
                        id: dCardArt
                        anchors.fill: parent
                        radius: 0
                        borderWidth: 1
                        borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
                        source: dCard.modelData.art_url || ""
                        sourceSize.width: 220
                        sourceSize.height: 220
                        visible: source !== ""
                      }

                      TidalLogo {
                        anchors.centerIn: parent
                        size: 24
                        color: root.foreground
                        faint: true
                        visible: !dCardArt.showingImage
                      }
                    }

                    FadeText {
                      textFormat: Text.PlainText
                      width: parent.width
                      text: dCard.modelData.title || ""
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
                        if (discoverSection.sectionKind === "albums") {
                          return dCard.modelData.artist || ""
                        }
                        var count = dCard.modelData.track_count
                        return (count !== undefined && count !== null && Number(count) > 0)
                          ? (count + (Number(count) === 1 ? " track" : " tracks"))
                          : "Playlist"
                      }
                      color: root.foreground
                      opacity: 0.6
                      font.family: root.fontFamily
                      font.pixelSize: 10
                      elide: Text.ElideRight
                      maximumLineCount: 1
                    }
                  }

                  CursorRules {
                    anchors.fill: parent
                    shown: dCard.hasCursor
                  }

                  MouseArea {
                    id: dCardMa
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onEntered: root.rowHovered(dCard.slotIndex)
                    onExited: root.rowUnhovered(dCard.slotIndex)
                    onClicked: {
                      var id = String(dCard.modelData.id || "")
                      var title = String(dCard.modelData.title || "")
                      var art = String(dCard.modelData.art_url || "")
                      if (discoverSection.sectionKind === "albums") {
                        root.albumSelected(id, title, art)
                      } else {
                        root.playlistSelected(id, title, art)
                      }
                    }
                  }
                }
              }
            }

            // Artists shelf: single row of 3 overhanging circular artist cards
            Grid {
              id: discoverArtistsGrid
              readonly property int cardPadding: Style.space(6)
              x: -cardPadding
              width: parent.width + 2 * cardPadding
              columns: 3
              spacing: Style.space(4)
              visible: discoverSection.sectionKind === "artists"

              Repeater {
                id: discoverArtistRepeater
                model: discoverSection.sectionKind === "artists" ? discoverSection.sectionList : []

                Rectangle {
                  id: dArtistCard
                  required property var modelData
                  required property int index
                  readonly property int slotIndex: root.preSearchSlotFor(discoverSection.index, dArtistCard.index)
                  readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === dArtistCard.slotIndex
                  readonly property bool hovered: dArtistMa.containsMouse && !root.keyboardNav

                  width: Design.cardWidth(discoverArtistsGrid.width, discoverArtistsGrid.spacing, 3)
                  height: dArtistCol.implicitHeight + 2 * discoverArtistsGrid.cardPadding
                  radius: 0
                  border.color: dArtistCard.hasCursor ? Color.accent : "transparent"
                  border.width: dArtistCard.hasCursor ? 1 : 0
                  color: dArtistCard.hasCursor
                    ? Style.hoverFillFor(root.foreground, Color.accent)
                    : "transparent"

                  HoverFill {
                    anchors.fill: parent
                    tint: root.foreground
                    strength: 0.1
                    active: dArtistCard.hovered
                    instant: root.keyboardNav
                  }

                  Column {
                    id: dArtistCol
                    anchors.fill: parent
                    anchors.margins: discoverArtistsGrid.cardPadding
                    spacing: Style.space(3)

                    Rectangle {
                      width: parent.width
                      height: width
                      radius: width / 2
                      color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
                      border.width: 1
                      border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

                      RoundedImage {
                        id: dArtistArt
                        anchors.fill: parent
                        radius: width / 2
                        borderWidth: 1
                        borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
                        source: dArtistCard.modelData.art_url || ""
                        sourceSize.width: 220
                        sourceSize.height: 220
                        visible: source !== ""
                      }

                      TidalLogo {
                        anchors.centerIn: parent
                        size: 28
                        color: root.foreground
                        faint: true
                        visible: !dArtistArt.showingImage
                      }
                    }

                    FadeText {
                      textFormat: Text.PlainText
                      width: parent.width
                      text: dArtistCard.modelData.name || dArtistCard.modelData.title || ""
                      color: root.foreground
                      font.family: root.fontFamily
                      font.pixelSize: 11
                      font.weight: Font.DemiBold
                      horizontalAlignment: Text.AlignHCenter
                      maximumLineCount: 1
                    }
                  }

                  CursorRules {
                    anchors.fill: parent
                    shown: dArtistCard.hasCursor
                  }

                  MouseArea {
                    id: dArtistMa
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onEntered: root.rowHovered(dArtistCard.slotIndex)
                    onExited: root.rowUnhovered(dArtistCard.slotIndex)
                    onClicked: {
                      root.artistSelected(
                        String(dArtistCard.modelData.id || ""),
                        String(dArtistCard.modelData.name || dArtistCard.modelData.title || ""),
                        String(dArtistCard.modelData.art_url || "")
                      )
                    }
                  }
                }
              }
            }
          }
        }
      }

      // Case B: search results (mixed "Top" list or one type from the pills)
      Column {
        width: parent.width
        // Rows are flush; the 6 px the Column used to put between them is
        // split into 3 px of extra padding above and below each row's content.
        spacing: 0
        visible: root.searchQuery !== ""

        // Loading spinner — centered in the blank results area for a fresh
        // search, a small hint above existing results otherwise.
        Item {
          width: parent.width
          readonly property bool hasResults: root.resultRows.length > 0
          height: !root.searching ? 0
            : (hasResults ? 40 : Math.max(40, searchFlickable.height - contentCol.y - y - root.bottomInset - Style.space(24)))
          visible: root.searching

          TidalLogo {
            anchors.centerIn: parent
            size: 32
            color: root.foreground
            pulsing: root.searching
          }
        }

        // Half the removed Column spacing, so the first row's content stays
        // where it was.
        Item {
          width: parent.width
          height: root.searching && root.resultRows.length > 0 ? 3 : 0
        }

        Repeater {
          id: resultRepeater
          model: root.resultRows

          Rectangle {
            id: resultRow
            required property var modelData
            required property int index
            readonly property bool isAvailable: resultRow.modelData.available !== false
            readonly property bool hasCursor: root.keyboardNav && root.cursorIndex === resultRow.index + 1
            readonly property bool hovered: rowMa.containsMouse && !root.keyboardNav
            // Full-bleed band: the fill and the click target reach the panel
            // edges, the row's content stays on Design.pageGutter.
            x: -Design.pageGutter
            width: contentCol.width + 2 * Design.pageGutter
            height: 54
            radius: 0
            readonly property bool isCurrent: resultRow.modelData.kind === "track" && root.svc
              && String(root.svc.currentTrackId || "") === String(resultRow.modelData.id || "")
            color: resultRow.hasCursor
              ? Style.hoverFillFor(root.foreground, Color.accent)
              : (resultRow.isCurrent
                ? Qt.rgba(Color.accent.r, Color.accent.g, Color.accent.b, 0.15)
                : "transparent")

            HoverFill {
              anchors.fill: parent
              tint: resultRow.isCurrent ? Color.accent : root.foreground
              strength: resultRow.isCurrent ? 0.08 : 0.1
              active: resultRow.hovered && resultRow.isAvailable
              instant: root.keyboardNav
            }

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Design.pageGutter
              anchors.rightMargin: Design.pageGutter
              spacing: 10
              opacity: resultRow.isAvailable ? 1.0 : 0.4

              Rectangle {
                Layout.alignment: Qt.AlignVCenter
                Layout.preferredWidth: 36
                Layout.preferredHeight: 36
                radius: resultRow.modelData.kind === "artist" ? 18 : 2
                color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
                border.width: resultRow.modelData.kind === "artist" ? 0 : 1
                border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)

                RoundedImage {
                  id: resultArt
                  anchors.fill: parent
                  radius: resultRow.modelData.kind === "artist" ? 18 : 2
                  borderWidth: resultRow.modelData.kind === "artist" ? 0 : 1
                  borderColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
                  source: resultRow.modelData.artUrl || ""
                  sourceSize.width: 80
                  sourceSize.height: 80
                  visible: source !== ""
                }

                TidalLogo {
                  anchors.centerIn: parent
                  size: 16
                  color: root.foreground
                  faint: true
                  visible: !resultArt.showingImage
                }
              }

              Column {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                spacing: 2
                clip: true

                FadeText {
                  textFormat: Text.PlainText
                  width: parent.width
                  text: resultRow.modelData.title
                  color: resultRow.isCurrent ? Color.accent : root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: 12
                  font.weight: Font.DemiBold
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  text: resultRow.modelData.subtitle || ""
                  visible: text !== ""
                  color: root.foreground
                  opacity: 0.65
                  font.family: root.fontFamily
                  font.pixelSize: 10
                  elide: Text.ElideRight
                }
              }
            }

            CursorRules {
              anchors.fill: parent
              shown: resultRow.hasCursor
            }

            MouseArea {
              id: rowMa
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: resultRow.isAvailable ? Qt.PointingHandCursor : Qt.ArrowCursor
              onEntered: root.rowHovered(resultRow.index + 1)
              onExited: root.rowUnhovered(resultRow.index + 1)
              onClicked: if (resultRow.isAvailable) root.activateRow(resultRow.modelData)
            }
          }
        }

        Text {
          textFormat: Text.PlainText
          width: parent.width
          visible: root.resultsLoaded && root.resultRows.length === 0
          text: root.emptyMessage
          color: root.foreground
          opacity: 0.6
          font.family: root.fontFamily
          font.pixelSize: Style.font.body || 13
          horizontalAlignment: Text.AlignHCenter
          topPadding: 24
        }
      }
    }
  }
}
