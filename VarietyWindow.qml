import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Item {
  id: win

  property bool shown: false
  property var host: null

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  ListModel {
    id: galleryModel
  }

  property string activeTab: "gallery" // "gallery" | "settings"
  property string sourceFilter: "all"
  property string searchText: ""
  property int modelRevision: 0
  property int totalMatched: 0
  property bool hasMore: false
  property bool listAppending: false
  property bool filterSourceEnabled: true
  property string listError: ""
  property int selectedIndex: 0
  property bool listLoading: false
  property bool thumbLoading: false
  property string thumbStdinPayload: ""
  property var thumbQueue: []

  // Fullscreen & detail full-resolution preview state
  property bool fullscreenOpen: false
  property bool fullLoading: false
  property string fullscreenItemId: ""
  property string fullscreenPath: ""
  property var pendingPreviewItem: null

  // Settings draft fields
  property int draftIntervalMinutes: 30
  property bool draftRandomInterval: false
  property bool intervalInputOpen: false
  property string intervalInputText: "30"
  property string draftImmichUrl: ""
  property string draftImmichKey: ""
  property bool draftClearKey: false
  property bool draftKeyRevealed: false
  property string draftImmichAlbums: ""
  property string draftImmichShares: ""
  property bool draftImmichLandscapeOnly: true
  property bool draftImmichUseOriginal: false
  property string draftLocalFolders: ""
  property bool draftLocalIncludeTheme: true
  property string draftFavoritesDir: ""
  property string draftWallhavenQuery: ""
  property string draftWallhavenSorting: "toplist"
  property string feedbackMsg: ""
  property bool feedbackIsError: false

  readonly property var selectedItem: {
    var _rev = modelRevision
    var cnt = galleryModel.count
    if (selectedIndex < 0 || selectedIndex >= cnt) return null
    var m = galleryModel.get(selectedIndex)
    if (!m) return null
    return {
      id: m.itemId,
      title: m.title,
      source: m.source,
      album: m.album,
      preview_path: m.preview_path,
      full_path: m.full_path,
      needs_thumb: m.needs_thumb,
      is_current: m.is_current,
      is_favorite: m.is_favorite
    }
  }

  function normalizeModelItem(raw) {
    return {
      itemId: String(raw.id || ""),
      title: String(raw.title || ""),
      source: String(raw.source || ""),
      album: String(raw.album || ""),
      preview_path: String(raw.preview_path || ""),
      full_path: String(raw.full_path || ""),
      needs_thumb: raw.needs_thumb === true,
      is_current: raw.is_current === true,
      is_favorite: raw.is_favorite === true
    }
  }

  readonly property bool isSingleToggleableSource: sourceFilter === "local"
    || sourceFilter === "immich"
    || sourceFilter === "wallhaven"
    || sourceFilter === "bing"

  function openWithTab(tabName) {
    activeTab = tabName || "gallery"
    fullscreenOpen = false
    feedbackMsg = ""
    feedbackIsError = false
    loadDraftFromHost()
    shown = true
    if (activeTab === "gallery") {
      Qt.callLater(function() { fetchGallery(false) })
      Qt.callLater(function() { keyScope.forceActiveFocus() })
    } else {
      Qt.callLater(function() { settingsKeyScope.forceActiveFocus() })
    }
  }

  function switchTab(tabName) {
    if (tabName === "settings") {
      loadDraftFromHost()
      feedbackMsg = ""
      activeTab = "settings"
      Qt.callLater(function() { settingsKeyScope.forceActiveFocus() })
    } else {
      intervalInputOpen = false
      activeTab = "gallery"
      fetchGallery(false)
      Qt.callLater(function() { keyScope.forceActiveFocus() })
    }
  }

  function dismiss() {
    fullscreenOpen = false
    shown = false
    pendingPreviewItem = null
    if (previewProc.running) previewProc.running = false
    draftImmichKey = ""
    draftKeyRevealed = false
    feedbackMsg = ""
  }

  function openFullscreen() {
    if (!selectedItem) return
    fullscreenOpen = true
    requestFullPreview(selectedItem)
    Qt.callLater(function() { lightboxKeyScope.forceActiveFocus() })
  }

  function closeFullscreen() {
    fullscreenOpen = false
    Qt.callLater(function() { keyScope.forceActiveFocus() })
  }

  function stepSelection(delta) {
    if (galleryModel.count === 0) return
    var next = Math.max(0, Math.min(galleryModel.count - 1, selectedIndex + delta))
    if (next !== selectedIndex) {
      selectedIndex = next
      grid.positionViewAtIndex(selectedIndex, GridView.Contain)
      if (fullscreenOpen && selectedItem) {
        requestFullPreview(selectedItem)
      }
    }
  }

  function requestFullPreview(item) {
    if (!host || !item || !item.id) return
    fullscreenItemId = item.id
    if (item.full_path) {
      pendingPreviewItem = null
      fullscreenPath = item.full_path
      fullLoading = false
      return
    }
    fullscreenPath = item.preview_path || ""
    fullLoading = true
    if (previewProc.running) {
      pendingPreviewItem = item
      previewProc.running = false
      return
    }
    pendingPreviewItem = null
    previewProc.command = ["/usr/bin/python3", host.scriptPath, "preview", item.id]
    previewProc.running = true
  }

  function loadDraftFromHost() {
    if (!host) return
    draftIntervalMinutes = host.intervalMinutes > 0 ? host.intervalMinutes : 30
    draftRandomInterval = host.randomInterval === true
    intervalInputOpen = false
    intervalInputText = String(draftIntervalMinutes)
    draftImmichUrl = host.cfgImmichUrl || ""
    draftImmichKey = ""
    draftClearKey = false
    draftKeyRevealed = false
    draftImmichAlbums = host.cfgImmichAlbums || ""
    draftImmichShares = host.cfgImmichShares || ""
    draftImmichLandscapeOnly = host.cfgImmichLandscapeOnly === true
    draftImmichUseOriginal = host.cfgImmichUseOriginal === true
    draftLocalFolders = host.cfgLocalFolders || ""
    draftLocalIncludeTheme = host.cfgLocalIncludeTheme !== false
    draftFavoritesDir = host.cfgFavoritesDir || ""
    draftWallhavenQuery = host.cfgWallhavenQuery || ""
    draftWallhavenSorting = host.cfgWallhavenSorting || "toplist"
  }

  function fetchGallery(forceRefresh, append) {
    if (!host) return
    var isAppend = append === true
    if (isAppend && (listLoading || !hasMore)) return
    if (listProc.running) listProc.running = false
    listLoading = true
    listAppending = isAppend
    if (!isAppend) listError = ""
    var offset = isAppend ? galleryModel.count : 0
    var cmd = [
      "/usr/bin/python3", host.scriptPath,
      "list", "--source", sourceFilter,
      "--limit", "60", "--offset", String(offset)
    ]
    if (forceRefresh === true && !isAppend) cmd.push("--force")
    if (searchText.trim() !== "") {
      cmd.push("--query")
      cmd.push(searchText.trim())
    }
    listProc.command = cmd
    listProc.running = true
  }

  function enqueueMissingThumbs(items, append) {
    var missing = append ? thumbQueue.slice() : []
    var seen = {}
    for (var j = 0; j < missing.length; j++) seen[missing[j]] = true
    for (var i = 0; i < items.length; i++) {
      if (items[i].needs_thumb && !items[i].preview_path && !seen[items[i].id]) {
        missing.push(items[i].id)
        seen[items[i].id] = true
      }
    }
    thumbQueue = missing
    drainThumbQueue()
  }

  function drainThumbQueue() {
    if (!shown || !host || thumbProc.running || thumbQueue.length === 0) return
    var batch = thumbQueue.slice(0, 18)
    thumbQueue = thumbQueue.slice(18)
    thumbLoading = true
    thumbStdinPayload = JSON.stringify(batch)
    thumbProc.command = ["/usr/bin/python3", host.scriptPath, "thumbs"]
    thumbProc.running = true
  }

  function applyThumbMap(thumbMap) {
    if (!thumbMap || typeof thumbMap !== "object") return
    var selChanged = false
    for (var i = 0; i < galleryModel.count; i++) {
      var item = galleryModel.get(i)
      var nextPath = thumbMap[item.itemId]
      if (nextPath && item.preview_path !== nextPath) {
        galleryModel.setProperty(i, "preview_path", String(nextPath))
        galleryModel.setProperty(i, "needs_thumb", false)
        if (i === selectedIndex) selChanged = true
      }
    }
    if (selChanged) modelRevision++
  }

  function updateItemFullPath(itemId, path) {
    if (!itemId || !path) return
    var selChanged = false
    for (var i = 0; i < galleryModel.count; i++) {
      var item = galleryModel.get(i)
      if (item.itemId === itemId && item.full_path !== path) {
        galleryModel.setProperty(i, "full_path", String(path))
        if (!item.preview_path) galleryModel.setProperty(i, "preview_path", String(path))
        galleryModel.setProperty(i, "needs_thumb", false)
        if (i === selectedIndex) selChanged = true
      }
    }
    if (selChanged) modelRevision++
  }

  function formatIntervalLabel(mins) {
    var m = Math.max(1, Math.round(Number(mins) || 30))
    if (m >= 60 && m % 60 === 0) return String(m / 60) + "h"
    if (m > 60) return String(Math.floor(m / 60)) + "h " + String(m % 60) + "m"
    return String(m) + "m"
  }

  function commitCustomInterval() {
    var parsed = parseInt(String(intervalInputText || "").trim(), 10)
    if (!isNaN(parsed) && parsed >= 1) {
      draftIntervalMinutes = Math.max(1, Math.min(1440, parsed))
    }
    intervalInputText = String(draftIntervalMinutes)
    intervalInputOpen = false
  }

  function saveSettings() {
    if (!host) return
    if (intervalInputOpen) commitCustomInterval()
    var payload = {
      interval_minutes: draftIntervalMinutes,
      random_interval: draftRandomInterval,
      immich_url: draftImmichUrl,
      immich_albums: draftImmichAlbums,
      immich_shared_links: draftImmichShares,
      immich_landscape_only: draftImmichLandscapeOnly,
      immich_use_original: draftImmichUseOriginal,
      local_folders: draftLocalFolders,
      local_include_theme: draftLocalIncludeTheme,
      favorites_dir: draftFavoritesDir,
      wallhaven_query: draftWallhavenQuery,
      wallhaven_sorting: draftWallhavenSorting,
      clear_immich_key: draftClearKey
    }
    if (!draftClearKey && draftImmichKey.trim() !== "") {
      payload.immich_api_key = draftImmichKey.trim()
    }
    feedbackMsg = strings.t("status.busy")
    feedbackIsError = false
    host.runAction(["save-settings"], JSON.stringify(payload), function(data) {
      if (data && data.last_error) {
        win.feedbackMsg = data.last_error
        win.feedbackIsError = true
      } else {
        win.feedbackMsg = strings.t("settings.saved")
        win.feedbackIsError = false
        win.loadDraftFromHost()
        if (win.shown) win.fetchGallery(true)
      }
    })
    draftImmichKey = ""
    draftClearKey = false
    draftKeyRevealed = false
  }

  function applySelected(item) {
    if (!host || !item) return
    var targetId = item.id
    host.runAction(["select", targetId], "", function() {
      if (!win.shown) return
      for (var i = 0; i < galleryModel.count; i++) {
        var row = galleryModel.get(i)
        var isCur = row.itemId === targetId
        if (row.is_current !== isCur) galleryModel.setProperty(i, "is_current", isCur)
      }
      win.modelRevision++
    })
  }

  function favoriteSelected(item) {
    if (!host || !item) return
    var targetId = item.id
    host.runAction(["favorite-item", targetId], "", function() {
      if (!win.shown) return
      for (var i = 0; i < galleryModel.count; i++) {
        var row = galleryModel.get(i)
        if (row.itemId === targetId) {
          var nextFav = !row.is_favorite
          if (win.sourceFilter === "favorites" && !nextFav) {
            galleryModel.remove(i)
            win.totalMatched = Math.max(0, win.totalMatched - 1)
            if (win.selectedIndex >= galleryModel.count) {
              win.selectedIndex = galleryModel.count - 1
            }
          } else {
            galleryModel.setProperty(i, "is_favorite", nextFav)
          }
          win.modelRevision++
          break
        }
      }
    })
  }

  function blockSelected(item) {
    if (!host || !item) return
    var targetId = item.id
    host.runAction(["block-item", targetId], "", function() {
      if (!win.shown) return
      for (var i = 0; i < galleryModel.count; i++) {
        if (galleryModel.get(i).itemId === targetId) {
          galleryModel.remove(i)
          win.totalMatched = Math.max(0, win.totalMatched - 1)
          if (win.selectedIndex >= galleryModel.count) {
            win.selectedIndex = galleryModel.count - 1
          }
          win.modelRevision++
          break
        }
      }
      if (win.fullscreenOpen && win.selectedItem) {
        win.requestFullPreview(win.selectedItem)
      }
    })
  }

  Timer {
    id: searchDebounce
    interval: 220
    repeat: false
    onTriggered: win.fetchGallery(false)
  }

  Process {
    id: listProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (!raw) return
        try {
          var parsed = JSON.parse(raw)
          if (parsed && Array.isArray(parsed.items)) {
            var isAppend = win.listAppending
            var prevId = win.selectedItem ? win.selectedItem.id : ""
            if (!isAppend) {
              galleryModel.clear()
            }
            var existingIds = {}
            if (isAppend) {
              for (var e = 0; e < galleryModel.count; e++) {
                existingIds[galleryModel.get(e).itemId] = true
              }
            }
            for (var k = 0; k < parsed.items.length; k++) {
              var rawItem = parsed.items[k]
              var rid = String(rawItem.id || "")
              if (!rid || existingIds[rid]) continue
              existingIds[rid] = true
              galleryModel.append(win.normalizeModelItem(rawItem))
            }
            win.totalMatched = Number(parsed.total) || galleryModel.count
            win.hasMore = parsed.has_more === true
            win.filterSourceEnabled = parsed.source_enabled !== false
            win.listError = parsed.error ? String(parsed.error) : ""
            if (!isAppend) {
              var nextIdx = 0
              if (prevId) {
                for (var i = 0; i < galleryModel.count; i++) {
                  if (galleryModel.get(i).itemId === prevId) {
                    nextIdx = i
                    break
                  }
                }
              }
              win.selectedIndex = galleryModel.count > 0 ? nextIdx : -1
              grid.contentY = 0
            }
            win.modelRevision++
            win.enqueueMissingThumbs(parsed.items, isAppend)
            if (win.fullscreenOpen && win.selectedItem) {
              win.requestFullPreview(win.selectedItem)
            }
          }
        } catch (e) {
          win.listError = "Failed to load gallery list"
        }
      }
    }
    onExited: {
      win.listLoading = false
      win.listAppending = false
    }
  }

  Process {
    id: thumbProc
    stdinEnabled: true
    onRunningChanged: {
      if (running && win.thumbStdinPayload !== "") {
        var payload = win.thumbStdinPayload
        win.thumbStdinPayload = ""
        thumbProc.write(payload + "\n")
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (!raw) return
        try {
          var parsed = JSON.parse(raw)
          if (parsed && parsed.thumbs) win.applyThumbMap(parsed.thumbs)
        } catch (e) {}
      }
    }
    onExited: {
      win.thumbLoading = false
      win.thumbStdinPayload = ""
      Qt.callLater(win.drainThumbQueue)
    }
  }

  Process {
    id: previewProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (!raw) return
        try {
          var parsed = JSON.parse(raw)
          if (parsed && parsed.ok && parsed.path) {
            win.updateItemFullPath(parsed.id, parsed.path)
            if (win.fullscreenItemId === parsed.id) {
              win.fullscreenPath = parsed.path
            }
          } else if (parsed && parsed.error) {
            win.listError = String(parsed.error)
          }
        } catch (e) {}
      }
    }
    onExited: {
      if (win.pendingPreviewItem) {
        var next = win.pendingPreviewItem
        win.pendingPreviewItem = null
        win.requestFullPreview(next)
      } else {
        win.fullLoading = false
      }
    }
  }

  // ==================== GALLERY WINDOW (NORMAL FLOATING WINDOW) ====================
  // Real XDG toplevel window so Hyprland treats Gallery like a regular window
  // (tile/float, Super+drag/resize/close).
  FloatingWindow {
    id: galleryWin
    title: strings.t("title")
    color: Commons.Color.popups.background
    implicitWidth: Math.round(Style.space(980))
    implicitHeight: Math.round(Style.space(660))
    minimumSize: Qt.size(Math.round(Style.space(780)), Math.round(Style.space(520)))
    visible: win.shown && win.activeTab === "gallery"

    onVisibleChanged: {
      if (!visible && win.shown && win.activeTab === "gallery") win.dismiss()
    }

    FocusScope {
      id: keyScope
      anchors.fill: parent
      focus: true
      Keys.onEscapePressed: {
        if (win.fullscreenOpen) win.closeFullscreen()
        else win.dismiss()
      }
      Keys.onPressed: function(event) {
        if (searchField.activeFocus) return
        if (event.key === Qt.Key_Left) {
          win.stepSelection(-1)
          event.accepted = true
        } else if (event.key === Qt.Key_Right) {
          win.stepSelection(1)
          event.accepted = true
        } else if (!win.fullscreenOpen && event.key === Qt.Key_Up) {
          win.stepSelection(-3)
          event.accepted = true
        } else if (!win.fullscreenOpen && event.key === Qt.Key_Down) {
          win.stepSelection(3)
          event.accepted = true
        } else if (event.key === Qt.Key_Space) {
          if (win.fullscreenOpen) win.closeFullscreen()
          else win.openFullscreen()
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          if (win.selectedItem) win.applySelected(win.selectedItem)
          event.accepted = true
        }
      }

      Item {
        id: dialog
        anchors.fill: parent
        anchors.margins: Style.space(16)

        Column {
          id: rootCol
          anchors.fill: parent
          spacing: Style.space(12)

          // ================= TOP BAR =================
          Item {
            id: topBar
            width: parent.width
            height: Style.space(34)

            Row {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: "󰸉  " + strings.t("title")
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.title
                font.bold: true
                anchors.verticalCenter: parent.verticalCenter
              }

              Item { width: Style.space(4); height: 1 }

              Button {
                width: Style.space(116)
                height: Style.space(32)
                iconText: "󰋹"
                text: strings.t("tab.gallery")
                foreground: Commons.Color.popups.text
                selected: true
                bordered: true
                onClicked: win.switchTab("gallery")
              }

              Button {
                width: Style.space(116)
                height: Style.space(32)
                iconText: "󰒓"
                text: strings.t("tab.settings")
                foreground: Commons.Color.popups.text
                selected: false
                bordered: true
                onClicked: win.switchTab("settings")
              }
            }

            Row {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              Button {
                width: Style.space(32)
                height: Style.space(32)
                iconText: "󰑐"
                tooltipText: strings.t("action.refresh")
                foreground: Commons.Color.popups.text
                bordered: true
                enabled: !(host && host.busy) && !win.listLoading
                opacity: enabled ? 1.0 : 0.45
                onClicked: win.fetchGallery(true)
              }

              Button {
                width: Style.space(32)
                height: Style.space(32)
                iconText: "󰅙"
                tooltipText: strings.t("action.close")
                foreground: Commons.Color.popups.text
                bordered: true
                onClicked: win.dismiss()
              }
            }
          }

        PanelSeparator {
          width: parent.width
          foreground: Commons.Color.popups.text
        }

        // ================= TAB 1: GALLERY PREVIEW =================
        Column {
          width: parent.width
          height: parent.height - topBar.height - Style.space(26)
          visible: win.activeTab === "gallery"
          spacing: Style.space(10)

          // Filter & Search Row
          Item {
            id: filterRow
            width: parent.width
            height: Style.space(34)

            Row {
              id: filterButtons
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(4)

              Repeater {
                model: [
                  { id: "all", key: "filter.all" },
                  { id: "local", key: "source.local" },
                  { id: "immich", key: "source.immich" },
                  { id: "wallhaven", key: "source.wallhaven" },
                  { id: "bing", key: "source.bing" },
                  { id: "favorites", key: "filter.favorites" }
                ]
                delegate: Button {
                  required property var modelData
                  width: Math.max(implicitWidth, Style.space(62))
                  height: Style.space(30)
                  text: strings.t(modelData.key)
                  foreground: Commons.Color.popups.text
                  selected: win.sourceFilter === modelData.id
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: {
                    win.sourceFilter = modelData.id
                    win.fetchGallery(false)
                  }
                }
              }

              Button {
                visible: win.isSingleToggleableSource
                height: Style.space(30)
                iconText: win.filterSourceEnabled ? "󰗠" : "󰝦"
                text: win.filterSourceEnabled ? strings.t("action.inRotation") : strings.t("action.addToRotation")
                foreground: Commons.Color.popups.text
                selected: win.filterSourceEnabled
                bordered: true
                fontSize: Style.font.caption
                enabled: !(host && host.busy)
                onClicked: {
                  if (!host) return
                  host.runAction(["toggle-source", win.sourceFilter], "", function() {
                    win.fetchGallery(false)
                  })
                }
              }
            }

            Row {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(8)

              TextField {
                id: searchField
                width: Style.space(185)
                height: Style.space(30)
                foreground: Commons.Color.popups.text
                text: win.searchText
                placeholderText: strings.t("gallery.search")
                onTextEdited: {
                  win.searchText = text
                  searchDebounce.restart()
                }
              }

              Text {
                textFormat: Text.PlainText
                anchors.verticalCenter: parent.verticalCenter
                text: win.listLoading && !win.listAppending
                  ? strings.t("status.busy")
                  : (win.hasMore
                    ? strings.t("gallery.countPartial")
                        .arg(Commons.I18n.formatNumber(galleryModel.count))
                        .arg(Commons.I18n.formatNumber(win.totalMatched))
                    : strings.t("gallery.count").arg(Commons.I18n.formatNumber(win.totalMatched)))
                color: Qt.darker(Commons.Color.popups.text, 1.35)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }
          }

          // Two-column split: GridView (left) + Large Preview (right)
          Row {
            width: parent.width
            height: parent.height - filterRow.height - Style.space(10)
            spacing: Style.space(14)

            // Left: Scrollable Thumbnail Grid
            Item {
              id: gridPane
              width: Math.round(parent.width * 0.63)
              height: parent.height

              GridView {
                id: grid
                anchors.fill: parent
                clip: true
                model: galleryModel
                cellWidth: Math.floor(width / 3)
                cellHeight: Math.round(cellWidth * 0.68)
                boundsBehavior: Flickable.StopAtBounds

                WheelHandler {
                  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                  target: null
                  onWheel: function(event) {
                    var factor = Style.touchpadScrollFactor || 3.0
                    var delta = event.pixelDelta.y * factor
                      || event.angleDelta.y / 120 * grid.cellHeight * 1.15
                    if (delta === 0) {
                      event.accepted = false
                      return
                    }
                    var bottom = grid.originY + Math.max(0, grid.contentHeight - grid.height)
                    grid.contentY = Math.max(grid.originY, Math.min(bottom, grid.contentY - delta))
                    event.accepted = true
                  }
                }

                onContentYChanged: {
                  if (win.hasMore && !win.listLoading && galleryModel.count > 0
                      && contentHeight > height
                      && (contentY + height >= contentHeight - cellHeight * 1.5)) {
                    win.fetchGallery(false, true)
                  }
                }
                footer: Item {
                  width: grid.width
                  height: win.hasMore ? Style.space(44) : 0
                  visible: win.hasMore

                  Button {
                    anchors.centerIn: parent
                    text: win.listAppending
                      ? strings.t("status.busy")
                      : strings.t("gallery.loadMore")
                          .arg(Commons.I18n.formatNumber(galleryModel.count))
                          .arg(Commons.I18n.formatNumber(win.totalMatched))
                    foreground: Commons.Color.popups.text
                    bordered: true
                    fontSize: Style.font.caption
                    enabled: !win.listLoading
                    onClicked: win.fetchGallery(false, true)
                  }
                }

                delegate: Item {
                  required property int index
                  required property string itemId
                  required property string title
                  required property string source
                  required property string album
                  required property string preview_path
                  required property string full_path
                  required property bool is_current
                  required property bool is_favorite
                  width: grid.cellWidth
                  height: grid.cellHeight

                  readonly property bool isSel: win.selectedIndex === index

                  BorderSurface {
                    anchors.fill: parent
                    anchors.margins: Style.space(4)
                    radius: Style.spacing.labelGap
                    color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
                    borderSpec: Border.controlSpec(
                      isSel ? "focus" : (tileArea.containsMouse ? "hover-cursor" : "normal"),
                      Commons.Color.popups.text,
                      Commons.Color.accent
                    )

                    SizedImage {
                      id: tileImg
                      anchors.fill: parent
                      anchors.margins: Style.space(2)
                      crop: true
                      url: win.shown && preview_path !== "" ? ("file://" + preview_path) : ""
                      visible: String(url) !== ""
                    }

                    Text {
                      textFormat: Text.PlainText
                      anchors.centerIn: parent
                      visible: tileImg.status !== Image.Ready
                      text: "󰸉"
                      color: Qt.darker(Commons.Color.popups.text, 1.5)
                      font.family: Style.font.family
                      font.pixelSize: Style.font.title
                    }

                    Rectangle {
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.bottom: parent.bottom
                      anchors.margins: Style.space(2)
                      height: Style.space(22)
                      color: Qt.rgba(0, 0, 0, 0.58)

                      Text {
                        textFormat: Text.PlainText
                        anchors.fill: parent
                        anchors.leftMargin: Style.space(6)
                        anchors.rightMargin: Style.space(6)
                        verticalAlignment: Text.AlignVCenter
                        elide: Text.ElideRight
                        text: title
                        color: "#ffffff"
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                      }
                    }

                    Row {
                      anchors.top: parent.top
                      anchors.right: parent.right
                      anchors.margins: Style.space(6)
                      spacing: Style.space(4)

                      Rectangle {
                        visible: is_current === true
                        width: activeTxt.implicitWidth + Style.space(8)
                        height: Style.space(18)
                        radius: Style.space(4)
                        color: Commons.Color.accent

                        Text {
                          id: activeTxt
                          textFormat: Text.PlainText
                          anchors.centerIn: parent
                          text: strings.t("gallery.currentBadge")
                          color: Commons.Color.background
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                          font.bold: true
                        }
                      }

                      Rectangle {
                        visible: is_favorite === true
                        width: Style.space(20)
                        height: Style.space(18)
                        radius: Style.space(4)
                        color: Qt.rgba(0, 0, 0, 0.65)

                        Text {
                          textFormat: Text.PlainText
                          anchors.centerIn: parent
                          text: "󰋑"
                          color: Commons.Color.accent
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                        }
                      }
                    }

                    MouseArea {
                      id: tileArea
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: {
                        win.selectedIndex = index
                        keyScope.forceActiveFocus()
                        win.requestFullPreview(win.selectedItem)
                      }
                      onDoubleClicked: {
                        win.selectedIndex = index
                        win.applySelected({
                          id: itemId,
                          title: title,
                          source: source,
                          album: album,
                          preview_path: preview_path,
                          full_path: full_path,
                          is_current: is_current,
                          is_favorite: is_favorite
                        })
                      }
                    }
                  }
                }
              }

              Text {
                textFormat: Text.PlainText
                anchors.centerIn: parent
                visible: win.listLoading && galleryModel.count === 0
                text: strings.t("gallery.loading")
                color: Qt.darker(Commons.Color.popups.text, 1.35)
                font.family: Style.font.family
                font.pixelSize: Style.font.body
              }

              Text {
                textFormat: Text.PlainText
                anchors.centerIn: parent
                visible: !win.listLoading && galleryModel.count === 0
                text: win.listError !== "" ? win.listError : strings.t("gallery.empty")
                color: win.listError !== "" ? Commons.Color.urgent : Qt.darker(Commons.Color.popups.text, 1.35)
                font.family: Style.font.family
                font.pixelSize: Style.font.body
              }
            }

            // Right: Large Preview + Actions
            BorderSurface {
              width: parent.width - gridPane.width - Style.space(14)
              height: parent.height
              radius: Style.cornerRadius
              color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
              borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, Commons.Color.accent)
              padding: Style.space(12)

              Column {
                anchors.fill: parent
                anchors.margins: Style.space(12)
                spacing: Style.space(10)

                BorderSurface {
                  width: parent.width
                  height: Math.round(parent.width * 0.62)
                  radius: Style.spacing.labelGap
                  color: Commons.Color.popups.background
                  borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, Commons.Color.accent)

                  SizedImage {
                    id: detailImg
                    anchors.fill: parent
                    anchors.margins: Style.space(2)
                    crop: true
                    url: {
                      if (!win.shown || !win.selectedItem) return ""
                      var p = win.selectedItem.full_path || win.selectedItem.preview_path || ""
                      return p ? ("file://" + p) : ""
                    }
                    visible: String(url) !== ""
                  }

                  Text {
                    textFormat: Text.PlainText
                    anchors.centerIn: parent
                    visible: detailImg.status !== Image.Ready
                    text: "󰸉"
                    color: Qt.darker(Commons.Color.popups.text, 1.4)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.displayLarge
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: win.selectedItem ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: if (win.selectedItem) win.openFullscreen()
                  }

                  // Corner loading badge while fetching full-resolution image on click
                  Rectangle {
                    visible: win.fullLoading
                      && !!win.selectedItem
                      && win.fullscreenItemId === win.selectedItem.id
                      && !win.selectedItem.full_path
                    anchors.left: parent.left
                    anchors.bottom: parent.bottom
                    anchors.margins: Style.space(6)
                    width: detailLoadTxt.implicitWidth + Style.space(12)
                    height: Style.space(22)
                    radius: Style.space(4)
                    color: Qt.rgba(0, 0, 0, 0.70)

                    Text {
                      id: detailLoadTxt
                      textFormat: Text.PlainText
                      anchors.centerIn: parent
                      text: strings.t("gallery.loadingFull")
                      color: Commons.Color.accent
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                    }
                  }

                  // Corner fullscreen badge on preview
                  Rectangle {
                    visible: !!win.selectedItem
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    anchors.margins: Style.space(6)
                    width: Style.space(28)
                    height: Style.space(24)
                    radius: Style.space(4)
                    color: Qt.rgba(0, 0, 0, 0.62)

                    Text {
                      textFormat: Text.PlainText
                      anchors.centerIn: parent
                      text: "󰊓"
                      color: "#ffffff"
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                    }
                  }
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  wrapMode: Text.Wrap
                  maximumLineCount: 2
                  elide: Text.ElideRight
                  text: win.selectedItem ? win.selectedItem.title : strings.t("empty")
                  color: Commons.Color.popups.text
                  font.family: Style.font.family
                  font.pixelSize: Style.font.subtitle
                  font.bold: true
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  elide: Text.ElideRight
                  visible: text !== ""
                  text: {
                    if (!win.selectedItem || !host) return ""
                    var lbl = host.sourceLabel(win.selectedItem.source)
                    if (lbl && win.selectedItem.album) return lbl + " · " + win.selectedItem.album
                    return lbl
                  }
                  color: Qt.darker(Commons.Color.popups.text, 1.35)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }

                GridLayout {
                  id: detailActionGrid
                  width: parent.width
                  columns: 2
                  rowSpacing: Style.space(6)
                  columnSpacing: Style.space(6)

                  readonly property int btnHeight: Style.space(32)

                  Button {
                    Layout.fillWidth: true
                    Layout.preferredWidth: 1
                    Layout.preferredHeight: detailActionGrid.btnHeight
                    iconText: "󰄬"
                    text: strings.t("action.apply")
                    foreground: Commons.Color.popups.text
                    selected: true
                    bordered: true
                    fontSize: Style.font.caption
                    enabled: !(host && host.busy) && !!win.selectedItem
                    opacity: enabled ? 1.0 : 0.45
                    onClicked: win.applySelected(win.selectedItem)
                  }

                  Button {
                    Layout.fillWidth: true
                    Layout.preferredWidth: 1
                    Layout.preferredHeight: detailActionGrid.btnHeight
                    iconText: "󰊓"
                    text: strings.t("action.fullscreen")
                    foreground: Commons.Color.popups.text
                    bordered: true
                    fontSize: Style.font.caption
                    enabled: !!win.selectedItem
                    opacity: enabled ? 1.0 : 0.45
                    onClicked: win.openFullscreen()
                  }

                  Button {
                    Layout.fillWidth: true
                    Layout.preferredWidth: 1
                    Layout.preferredHeight: detailActionGrid.btnHeight
                    iconText: win.selectedItem && win.selectedItem.is_favorite ? "󰋑" : "󰋕"
                    text: win.selectedItem && win.selectedItem.is_favorite
                      ? strings.t("action.unfavorite")
                      : strings.t("action.favorite")
                    foreground: Commons.Color.popups.text
                    selected: !!(win.selectedItem && win.selectedItem.is_favorite)
                    bordered: true
                    fontSize: Style.font.caption
                    enabled: !(host && host.busy) && !!win.selectedItem
                    opacity: enabled ? 1.0 : 0.45
                    onClicked: win.favoriteSelected(win.selectedItem)
                  }

                  Button {
                    Layout.fillWidth: true
                    Layout.preferredWidth: 1
                    Layout.preferredHeight: detailActionGrid.btnHeight
                    iconText: "󰆴"
                    text: strings.t("action.block")
                    foreground: Commons.Color.popups.text
                    bordered: true
                    fontSize: Style.font.caption
                    enabled: !(host && host.busy) && !!win.selectedItem
                    opacity: enabled ? 1.0 : 0.45
                    onClicked: win.blockSelected(win.selectedItem)
                  }
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  wrapMode: Text.Wrap
                  text: strings.t("gallery.selectHint")
                  color: Qt.darker(Commons.Color.popups.text, 1.45)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  wrapMode: Text.Wrap
                  visible: text !== ""
                  text: win.listError !== "" ? win.listError : (host ? host.lastError : "")
                  color: Commons.Color.urgent
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }
            }
          }
        }
        }
      }
    }
  }

  // ==================== SETTINGS OVERLAY (CENTERED MODAL) ====================
  // Centered modal overlay matching Omarchy's native settings dialogs.
  OverlayWindow {
    id: settingsWin
    shown: win.shown && win.activeTab === "settings"

    Rectangle {
      anchors.fill: parent
      color: Qt.rgba(0, 0, 0, 0.45)

      MouseArea {
        anchors.fill: parent
        onClicked: win.dismiss()
      }
    }

    FocusScope {
      id: settingsKeyScope
      anchors.fill: parent
      focus: true
      Keys.onEscapePressed: {
        if (win.intervalInputOpen) win.intervalInputOpen = false
        else win.dismiss()
      }

      BorderSurface {
        id: settingsDialog
        anchors.centerIn: parent
        width: Math.round(Math.min(Math.max(Style.space(780), settingsWin.width * 0.74), Style.space(1080)))
        height: Math.round(Math.min(Math.max(Style.space(540), settingsWin.height * 0.78), Style.space(720)))
        color: Commons.Color.popups.background
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(2)))
        radius: Style.cornerRadius
        padding: Style.space(16)

        MouseArea {
          anchors.fill: parent
          z: -1
        }

        Column {
          id: settingsRootCol
          anchors.fill: parent
          anchors.margins: settingsDialog.padding
          spacing: Style.space(12)

          // ================= SETTINGS TOP BAR =================
          Item {
            id: settingsTopBar
            width: parent.width
            height: Style.space(34)

            Row {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: "󰸉  " + strings.t("title")
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.title
                font.bold: true
                anchors.verticalCenter: parent.verticalCenter
              }

              Item { width: Style.space(4); height: 1 }

              Button {
                width: Style.space(116)
                height: Style.space(32)
                iconText: "󰋹"
                text: strings.t("tab.gallery")
                foreground: Commons.Color.popups.text
                selected: false
                bordered: true
                onClicked: win.switchTab("gallery")
              }

              Button {
                width: Style.space(116)
                height: Style.space(32)
                iconText: "󰒓"
                text: strings.t("tab.settings")
                foreground: Commons.Color.popups.text
                selected: true
                bordered: true
                onClicked: win.switchTab("settings")
              }
            }

            Row {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              Button {
                width: Style.space(32)
                height: Style.space(32)
                iconText: "󰑐"
                tooltipText: strings.t("action.refresh")
                foreground: Commons.Color.popups.text
                bordered: true
                enabled: !(host && host.busy) && !win.listLoading
                opacity: enabled ? 1.0 : 0.45
                onClicked: {
                  if (host) host.runAction(["refresh"], "", function() { win.fetchGallery(false) })
                }
              }

              Button {
                width: Style.space(32)
                height: Style.space(32)
                iconText: "󰅙"
                tooltipText: strings.t("action.close")
                foreground: Commons.Color.popups.text
                bordered: true
                onClicked: win.dismiss()
              }
            }
          }

          PanelSeparator {
            width: parent.width
            foreground: Commons.Color.popups.text
          }

          Column {
            width: parent.width
            height: parent.height - settingsTopBar.height - Style.space(26)
            spacing: Style.space(10)

          Flickable {
            id: settingsScroll
            width: parent.width
            height: parent.height - settingsFooter.height - Style.space(10)
            contentWidth: width
            contentHeight: settingsForm.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            WheelHandler {
              acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
              target: null
              onWheel: function(event) {
                var factor = Style.touchpadScrollFactor || 3.0
                var delta = event.pixelDelta.y * factor
                  || event.angleDelta.y / 120 * Style.space(90)
                if (delta === 0) {
                  event.accepted = false
                  return
                }
                var bottom = settingsScroll.originY + Math.max(0, settingsScroll.contentHeight - settingsScroll.height)
                settingsScroll.contentY = Math.max(settingsScroll.originY, Math.min(bottom, settingsScroll.contentY - delta))
                event.accepted = true
              }
            }

            Column {
              id: settingsForm
              width: settingsScroll.width
              spacing: Style.space(12)

              // --- Enabled Sources ---
              PanelSectionHeader {
                width: parent.width
                foreground: Commons.Color.popups.text
                text: strings.t("settings.activeSources")
              }

              RowLayout {
                id: settingsSourcesRow
                width: parent.width
                spacing: Style.space(8)

                readonly property int btnHeight: Style.space(32)

                Button {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  Layout.preferredHeight: settingsSourcesRow.btnHeight
                  text: strings.t("source.local")
                  iconText: host && host.srcLocal ? "󰄬" : ""
                  foreground: Commons.Color.popups.text
                  selected: !!(host && host.srcLocal)
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: if (host) host.runAction(["toggle-source", "local"])
                }

                Button {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  Layout.preferredHeight: settingsSourcesRow.btnHeight
                  text: strings.t("source.immich")
                  iconText: host && host.srcImmich ? "󰄬" : ""
                  foreground: Commons.Color.popups.text
                  selected: !!(host && host.srcImmich)
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: if (host) host.runAction(["toggle-source", "immich"])
                }

                Button {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  Layout.preferredHeight: settingsSourcesRow.btnHeight
                  text: strings.t("source.wallhaven")
                  iconText: host && host.srcWallhaven ? "󰄬" : ""
                  foreground: Commons.Color.popups.text
                  selected: !!(host && host.srcWallhaven)
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: if (host) host.runAction(["toggle-source", "wallhaven"])
                }

                Button {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  Layout.preferredHeight: settingsSourcesRow.btnHeight
                  text: strings.t("source.bing")
                  iconText: host && host.srcBing ? "󰄬" : ""
                  foreground: Commons.Color.popups.text
                  selected: !!(host && host.srcBing)
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: if (host) host.runAction(["toggle-source", "bing"])
                }
              }

              PanelSeparator {
                width: parent.width
                foreground: Commons.Color.popups.text
              }

              // --- Rotation Interval (Slider + Hidden Custom Input + Presets + Random) ---
              PanelSectionHeader {
                width: parent.width
                foreground: Commons.Color.popups.text
                text: strings.t("settings.interval")
              }

              Column {
                width: parent.width
                spacing: Style.space(8)

                Row {
                  id: intervalControlRow
                  width: parent.width
                  spacing: Style.space(8)

                  readonly property int valueWidth: Style.space(96)
                  readonly property int randomWidth: Style.space(128)
                  readonly property int rowHeight: Style.space(30)

                  PanelSlider {
                    id: intervalSlider
                    width: Math.max(Style.space(120), parent.width - intervalControlRow.valueWidth - intervalControlRow.randomWidth - intervalControlRow.spacing * 2)
                    height: intervalControlRow.rowHeight
                    anchors.verticalCenter: parent.verticalCenter
                    minimum: 1
                    maximum: 180
                    step: 1
                    integer: true
                    value: Math.max(1, Math.min(180, win.draftIntervalMinutes))
                    trackColor: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
                    fillColor: Commons.Color.accent
                    knobColor: Commons.Color.popups.text
                    enabled: !win.draftRandomInterval
                    opacity: enabled ? 1.0 : 0.35
                    onMoved: function(v) {
                      win.draftIntervalMinutes = Math.max(1, Math.round(v))
                      win.intervalInputText = String(win.draftIntervalMinutes)
                    }
                    onReleased: function(v) {
                      win.draftIntervalMinutes = Math.max(1, Math.round(v))
                      win.intervalInputText = String(win.draftIntervalMinutes)
                    }
                  }

                  Item {
                    width: intervalControlRow.valueWidth
                    height: intervalControlRow.rowHeight

                    Button {
                      anchors.fill: parent
                      visible: !win.intervalInputOpen || win.draftRandomInterval
                      iconText: "󰏫"
                      text: win.formatIntervalLabel(win.draftIntervalMinutes)
                      tooltipText: strings.t("settings.customIntervalHint")
                      foreground: Commons.Color.popups.text
                      bordered: true
                      fontSize: Style.font.caption
                      enabled: !win.draftRandomInterval
                      opacity: enabled ? 1.0 : 0.35
                      onClicked: {
                        win.intervalInputText = String(win.draftIntervalMinutes)
                        win.intervalInputOpen = true
                        Qt.callLater(function() {
                          customIntervalField.forceActiveFocus()
                          customIntervalField.selectAll()
                        })
                      }
                    }

                    TextField {
                      id: customIntervalField
                      anchors.fill: parent
                      visible: win.intervalInputOpen && !win.draftRandomInterval
                      foreground: Commons.Color.popups.text
                      text: win.intervalInputText
                      placeholderText: "1-1440"
                      inputMethodHints: Qt.ImhDigitsOnly
                      onTextEdited: win.intervalInputText = text.replace(/[^0-9]/g, "")
                      onAccepted: win.commitCustomInterval()
                      onActiveFocusChanged: {
                        if (!activeFocus && win.intervalInputOpen) win.commitCustomInterval()
                      }
                    }
                  }

                  Button {
                    width: intervalControlRow.randomWidth
                    height: intervalControlRow.rowHeight
                    iconText: win.draftRandomInterval ? "󰄬" : "󰅐"
                    text: strings.t("settings.randomInterval")
                    foreground: Commons.Color.popups.text
                    selected: win.draftRandomInterval
                    bordered: true
                    fontSize: Style.font.caption
                    onClicked: {
                      win.draftRandomInterval = !win.draftRandomInterval
                      if (win.draftRandomInterval) win.intervalInputOpen = false
                    }
                  }
                }

                RowLayout {
                  id: settingsPresetRow
                  width: parent.width
                  spacing: Style.space(6)

                  Repeater {
                    model: [
                      { mins: 5, label: "5m" },
                      { mins: 15, label: "15m" },
                      { mins: 30, label: "30m" },
                      { mins: 60, label: "1h" },
                      { mins: 180, label: "3h" }
                    ]
                    delegate: Button {
                      required property var modelData
                      Layout.fillWidth: true
                      Layout.preferredWidth: 1
                      Layout.preferredHeight: Style.space(30)
                      text: modelData.label
                      foreground: Commons.Color.popups.text
                      selected: !win.draftRandomInterval && win.draftIntervalMinutes === modelData.mins
                      bordered: true
                      fontSize: Style.font.caption
                      enabled: !win.draftRandomInterval
                      opacity: enabled ? 1.0 : 0.35
                      onClicked: {
                        win.draftIntervalMinutes = modelData.mins
                        win.intervalInputText = String(modelData.mins)
                        win.intervalInputOpen = false
                      }
                    }
                  }
                }
              }

              PanelSeparator {
                width: parent.width
                foreground: Commons.Color.popups.text
              }

              // --- Immich ---
              PanelSectionHeader {
                width: parent.width
                foreground: Commons.Color.popups.text
                text: strings.t("settings.immich")
              }

              Row {
                width: parent.width
                spacing: Style.space(12)

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.immichUrl")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  TextField {
                    width: parent.width
                    foreground: Commons.Color.popups.text
                    text: win.draftImmichUrl
                    placeholderText: "https://immich.example.com"
                    onTextEdited: win.draftImmichUrl = text
                  }
                }

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.immichKey")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  Row {
                    width: parent.width
                    spacing: Style.space(4)

                    TextField {
                      id: keyField
                      width: parent.width - eyeBtn.width - (clearKeyBtn.visible ? clearKeyBtn.width + Style.space(4) : 0) - Style.space(4)
                      foreground: Commons.Color.popups.text
                      password: !win.draftKeyRevealed
                      text: win.draftImmichKey
                      placeholderText: host && host.hasImmichApiKey && !win.draftClearKey
                        ? strings.t("settings.immichKeySet")
                        : strings.t("settings.immichKeyEmpty")
                      onTextEdited: {
                        win.draftImmichKey = text
                        if (text.length > 0) win.draftClearKey = false
                      }
                    }

                    Button {
                      id: eyeBtn
                      width: keyField.height
                      height: keyField.height
                      iconText: win.draftKeyRevealed ? "󰈉" : "󰈈"
                      foreground: Commons.Color.popups.text
                      bordered: true
                      onClicked: win.draftKeyRevealed = !win.draftKeyRevealed
                    }

                    Button {
                      id: clearKeyBtn
                      visible: !!(host && host.hasImmichApiKey) && !win.draftClearKey
                      width: Math.max(implicitWidth, Style.space(64))
                      height: keyField.height
                      text: strings.t("action.clearKey")
                      foreground: Commons.Color.popups.text
                      bordered: true
                      fontSize: Style.font.caption
                      onClicked: {
                        win.draftClearKey = true
                        win.draftImmichKey = ""
                      }
                    }
                  }
                }
              }

              Row {
                width: parent.width
                spacing: Style.space(12)

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.immichAlbums")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  TextField {
                    width: parent.width
                    foreground: Commons.Color.popups.text
                    text: win.draftImmichAlbums
                    placeholderText: "Wallpapers, Favorites"
                    onTextEdited: win.draftImmichAlbums = text
                  }
                }

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.immichShares")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  TextField {
                    width: parent.width
                    foreground: Commons.Color.popups.text
                    text: win.draftImmichShares
                    placeholderText: "https://immich.example.com/share/..."
                    onTextEdited: win.draftImmichShares = text
                  }
                }
              }

              RowLayout {
                width: parent.width
                spacing: Style.space(12)

                Button {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  Layout.preferredHeight: Style.space(32)
                  text: strings.t("settings.landscapeOnly")
                  iconText: win.draftImmichLandscapeOnly ? "󰄬" : ""
                  foreground: Commons.Color.popups.text
                  selected: win.draftImmichLandscapeOnly
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: win.draftImmichLandscapeOnly = !win.draftImmichLandscapeOnly
                }

                Button {
                  Layout.fillWidth: true
                  Layout.preferredWidth: 1
                  Layout.preferredHeight: Style.space(32)
                  text: strings.t("settings.useOriginal")
                  iconText: win.draftImmichUseOriginal ? "󰄬" : ""
                  foreground: Commons.Color.popups.text
                  selected: win.draftImmichUseOriginal
                  bordered: true
                  fontSize: Style.font.caption
                  onClicked: win.draftImmichUseOriginal = !win.draftImmichUseOriginal
                }
              }

              PanelSeparator {
                width: parent.width
                foreground: Commons.Color.popups.text
              }

              // --- Local & Favorites ---
              PanelSectionHeader {
                width: parent.width
                foreground: Commons.Color.popups.text
                text: strings.t("settings.local")
              }

              Row {
                width: parent.width
                spacing: Style.space(12)

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.localFolders")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  TextField {
                    width: parent.width
                    foreground: Commons.Color.popups.text
                    text: win.draftLocalFolders
                    placeholderText: "~/Pictures/Wallpapers"
                    onTextEdited: win.draftLocalFolders = text
                  }
                }

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.favoritesDir")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  TextField {
                    width: parent.width
                    foreground: Commons.Color.popups.text
                    text: win.draftFavoritesDir
                    placeholderText: "~/Pictures/Wallpapers/Favorites"
                    onTextEdited: win.draftFavoritesDir = text
                  }
                }
              }

              Button {
                width: Math.floor((parent.width - Style.space(12)) / 2)
                height: Style.space(32)
                text: strings.t("settings.includeTheme")
                iconText: win.draftLocalIncludeTheme ? "󰄬" : ""
                foreground: Commons.Color.popups.text
                selected: win.draftLocalIncludeTheme
                bordered: true
                fontSize: Style.font.caption
                onClicked: win.draftLocalIncludeTheme = !win.draftLocalIncludeTheme
              }

              PanelSeparator {
                width: parent.width
                foreground: Commons.Color.popups.text
              }

              // --- Wallhaven & Blocklist ---
              PanelSectionHeader {
                width: parent.width
                foreground: Commons.Color.popups.text
                text: strings.t("settings.wallhaven")
              }

              Row {
                width: parent.width
                spacing: Style.space(12)

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("settings.wallhavenQuery")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  TextField {
                    width: parent.width
                    foreground: Commons.Color.popups.text
                    text: win.draftWallhavenQuery
                    placeholderText: "landscape / anime / minimal"
                    onTextEdited: win.draftWallhavenQuery = text
                  }
                }

                Column {
                  width: Math.floor((parent.width - Style.space(12)) / 2)
                  spacing: Style.space(4)

                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("order.sequential")
                    color: Qt.darker(Commons.Color.popups.text, 1.3)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  RowLayout {
                    id: wallhavenSortRow
                    width: parent.width
                    spacing: Style.space(6)

                    Repeater {
                      model: ["toplist", "hot", "random"]
                      delegate: Button {
                        required property string modelData
                        Layout.fillWidth: true
                        Layout.preferredWidth: 1
                        Layout.preferredHeight: Style.space(30)
                        text: modelData
                        foreground: Commons.Color.popups.text
                        selected: win.draftWallhavenSorting === modelData
                        bordered: true
                        fontSize: Style.font.caption
                        onClicked: win.draftWallhavenSorting = modelData
                      }
                    }
                  }
                }
              }

              Button {
                visible: !!(host && host.blockedCount > 0)
                width: Math.floor((parent.width - Style.space(12)) / 2)
                height: Style.space(32)
                iconText: "󰆴"
                text: strings.t("action.clearBlocked").arg(Commons.I18n.formatNumber(host ? host.blockedCount : 0))
                foreground: Commons.Color.popups.text
                bordered: true
                fontSize: Style.font.caption
                enabled: !(host && host.busy)
                onClicked: if (host) host.runAction(["clear-blocked"])
              }
            }
          }

          // Sticky footer for settings
          Item {
            id: settingsFooter
            width: parent.width
            height: Style.space(36)

            Row {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(8)

              Button {
                width: Style.space(116)
                height: Style.space(34)
                text: strings.t("action.save")
                iconText: "󰆓"
                foreground: Commons.Color.popups.text
                selected: true
                bordered: true
                enabled: !(host && host.busy)
                onClicked: win.saveSettings()
              }

              Button {
                width: Style.space(116)
                height: Style.space(34)
                text: strings.t("action.cancel")
                iconText: "󰜺"
                foreground: Commons.Color.popups.text
                bordered: true
                onClicked: win.loadDraftFromHost()
              }
            }

            Text {
              textFormat: Text.PlainText
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              visible: win.feedbackMsg !== ""
              text: win.feedbackMsg
              color: win.feedbackIsError ? Commons.Color.urgent : Commons.Color.accent
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall || Style.font.caption
            }
          }
        }
      }
    }
    }
  }

  // ==================== FULLSCREEN LIGHTBOX PREVIEW ====================
  // Dedicated fullscreen OverlayWindow only active during full-res image preview.
  OverlayWindow {
    id: lightboxWin
    shown: win.fullscreenOpen

    Rectangle {
      anchors.fill: parent
      color: Qt.rgba(0, 0, 0, 0.90)

      MouseArea {
        anchors.fill: parent
        onClicked: win.closeFullscreen()
      }
    }

    FocusScope {
      id: lightboxKeyScope
      anchors.fill: parent
      focus: true
      Keys.onEscapePressed: win.closeFullscreen()
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Left) {
          win.stepSelection(-1)
          event.accepted = true
        } else if (event.key === Qt.Key_Right) {
          win.stepSelection(1)
          event.accepted = true
        } else if (event.key === Qt.Key_Space) {
          win.closeFullscreen()
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          if (win.selectedItem) win.applySelected(win.selectedItem)
          event.accepted = true
        }
      }

      // Fullscreen image (preserve aspect ratio, decode bounded to monitor physical size)
      Image {
        id: fullImage
        anchors.fill: parent
        anchors.margins: Style.space(28)
        fillMode: Image.PreserveAspectFit
        asynchronous: true
        cache: false
        smooth: true
        readonly property int maxDecodeWidth: Math.min(4096, Math.max(1, Math.ceil(width * Screen.devicePixelRatio)))
        readonly property int maxDecodeHeight: Math.min(4096, Math.max(1, Math.ceil(height * Screen.devicePixelRatio)))
        sourceSize.width: maxDecodeWidth
        sourceSize.height: maxDecodeHeight
        source: win.fullscreenOpen && win.fullscreenPath !== "" && width > 0 && height > 0
          ? ("file://" + win.fullscreenPath)
          : ""
      }

      // Floating top info pill
      BorderSurface {
        anchors.top: parent.top
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.topMargin: Style.space(18)
        width: Math.min(parent.width - Style.space(48), topInfoRow.implicitWidth + Style.space(28))
        height: Style.space(36)
        radius: Style.cornerRadius
        color: Qt.rgba(Commons.Color.popups.background.r, Commons.Color.popups.background.g, Commons.Color.popups.background.b, 0.92)
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, 1)

        Row {
          id: topInfoRow
          anchors.centerIn: parent
          spacing: Style.space(10)

          Text {
            textFormat: Text.PlainText
            text: win.selectedItem ? win.selectedItem.title : ""
            color: Commons.Color.popups.text
            font.family: Style.font.family
            font.pixelSize: Style.font.body
            font.bold: true
            elide: Text.ElideRight
            maximumLineCount: 1
          }

          Text {
            textFormat: Text.PlainText
            text: (win.selectedIndex + 1) + " / " + galleryModel.count
            color: Qt.darker(Commons.Color.popups.text, 1.3)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            textFormat: Text.PlainText
            visible: win.fullLoading
            text: strings.t("gallery.loadingFull")
            color: Commons.Color.accent
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            anchors.verticalCenter: parent.verticalCenter
          }
        }
      }

      // Floating bottom action bar — uniform heights & symmetrical icon/action sizing
      BorderSurface {
        anchors.bottom: parent.bottom
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottomMargin: Style.space(22)
        width: bottomBarRow.implicitWidth + Style.space(20)
        height: bottomBarRow.implicitHeight + Style.space(14)
        radius: Style.cornerRadius
        color: Qt.rgba(Commons.Color.popups.background.r, Commons.Color.popups.background.g, Commons.Color.popups.background.b, 0.92)
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, 1)

        Row {
          id: bottomBarRow
          anchors.centerIn: parent
          spacing: Style.space(6)
          LayoutMirroring.enabled: false
          LayoutMirroring.childrenInherit: true

          readonly property int iconBtnWidth: Style.space(36)
          readonly property int textBtnWidth: Style.space(132)
          readonly property int btnHeight: Style.space(34)

          // Symmetrical around center axis:
          // [Prev] [Favorite] [Set Wallpaper] | [Exit Fullscreen] [Block] [Next]
          Button {
            width: bottomBarRow.iconBtnWidth
            height: bottomBarRow.btnHeight
            iconText: "󰒮"
            tooltipText: strings.t("action.prev")
            foreground: Commons.Color.popups.text
            bordered: true
            enabled: win.selectedIndex > 0
            opacity: enabled ? 1.0 : 0.4
            onClicked: win.stepSelection(-1)
          }

          Button {
            width: bottomBarRow.iconBtnWidth
            height: bottomBarRow.btnHeight
            iconText: win.selectedItem && win.selectedItem.is_favorite ? "󰋑" : "󰋕"
            tooltipText: win.selectedItem && win.selectedItem.is_favorite
              ? strings.t("action.unfavorite")
              : strings.t("action.favorite")
            foreground: Commons.Color.popups.text
            selected: !!(win.selectedItem && win.selectedItem.is_favorite)
            bordered: true
            enabled: !(host && host.busy) && !!win.selectedItem
            onClicked: win.favoriteSelected(win.selectedItem)
          }

          Button {
            width: bottomBarRow.textBtnWidth
            height: bottomBarRow.btnHeight
            iconText: "󰄬"
            text: strings.t("action.apply")
            foreground: Commons.Color.popups.text
            selected: true
            bordered: true
            fontSize: Style.font.caption
            enabled: !(host && host.busy) && !!win.selectedItem
            onClicked: win.applySelected(win.selectedItem)
          }

          Button {
            width: bottomBarRow.textBtnWidth
            height: bottomBarRow.btnHeight
            iconText: "󰊔"
            text: strings.t("action.exitFullscreen")
            foreground: Commons.Color.popups.text
            bordered: true
            fontSize: Style.font.caption
            onClicked: win.closeFullscreen()
          }

          Button {
            width: bottomBarRow.iconBtnWidth
            height: bottomBarRow.btnHeight
            iconText: "󰆴"
            tooltipText: strings.t("action.block")
            foreground: Commons.Color.popups.text
            bordered: true
            enabled: !(host && host.busy) && !!win.selectedItem
            onClicked: win.blockSelected(win.selectedItem)
          }

          Button {
            width: bottomBarRow.iconBtnWidth
            height: bottomBarRow.btnHeight
            iconText: "󰒭"
            tooltipText: strings.t("action.next")
            foreground: Commons.Color.popups.text
            bordered: true
            enabled: win.selectedIndex >= 0 && win.selectedIndex + 1 < galleryModel.count
            opacity: enabled ? 1.0 : 0.4
            onClicked: win.stepSelection(1)
          }
        }
      }
    }
  }
}
