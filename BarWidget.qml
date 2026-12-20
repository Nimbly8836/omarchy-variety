import QtQuick
import QtQuick.Layouts
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "wallflow.wallpaper"

  property bool popupOpen: false
  property bool windowRequested: false
  property string pendingWindowTab: ""
  property bool busy: false
  property bool paused: false
  property bool randomOrder: true
  property bool isFavorite: false
  property bool canPrev: false
  property bool hasImmichKey: false
  property bool hasImmichApiKey: false
  property int intervalMinutes: 30
  property bool randomInterval: false
  property int blockedCount: 0
  property string currentTitle: ""
  property string currentSource: ""
  property string currentAlbum: ""
  property string currentPath: ""
  property string lastError: ""
  property bool srcLocal: true
  property bool srcImmich: true
  property bool srcWallhaven: false
  property bool srcBing: false
  property int localCount: 0
  property int immichCount: 0
  property int wallhavenCount: 0
  property int bingCount: 0

  // Synced non-secret config for VarietyWindow's settings editor
  property string cfgImmichUrl: ""
  property string cfgImmichAlbums: ""
  property string cfgImmichShares: ""
  property bool cfgImmichLandscapeOnly: true
  property bool cfgImmichUseOriginal: false
  property string cfgLocalFolders: ""
  property bool cfgLocalIncludeTheme: true
  property string cfgFavoritesDir: ""
  property string cfgWallhavenQuery: ""
  property string cfgWallhavenSorting: "toplist"

  property var pendingRequest: null
  property string activeStdinPayload: ""
  property var activeCallback: null

  readonly property string scriptPath: String(Qt.resolvedUrl("scripts/variety.py")).replace(/^(?:file|qs):\/\//, "")

  function close() {
    popupOpen = false
  }

  function openManagerWindow(tabName) {
    popupOpen = false
    if (windowLoader.item) {
      windowLoader.item.openWithTab(tabName)
    } else {
      pendingWindowTab = tabName
      windowRequested = true
    }
  }

  function safePlain(s) {
    return String(s || "").replace(/[<>]/g, "").replace(/[\r\n\t]+/g, " ").trim()
  }

  function sourceLabel(src) {
    if (src === "local") return strings.t("source.local")
    if (src === "immich") return strings.t("source.immich")
    if (src === "wallhaven") return strings.t("source.wallhaven")
    if (src === "bing") return strings.t("source.bing")
    return ""
  }

  function applyStatus(data) {
    if (!data || typeof data !== "object") return
    root.paused = data.paused === true
    root.randomOrder = data.random_order !== false
    root.randomInterval = data.random_interval === true
    if (typeof data.interval_minutes === "number" && data.interval_minutes > 0) {
      root.intervalMinutes = Math.round(data.interval_minutes)
    }
    var cur = data.current || {}
    root.currentTitle = safePlain(cur.title || "")
    root.currentSource = safePlain(cur.source || "")
    root.currentAlbum = safePlain(cur.album || "")
    root.currentPath = String(cur.path || "")
    root.isFavorite = cur.is_favorite === true
    var hist = data.history || {}
    root.canPrev = hist.can_prev === true
    var srcs = data.sources || {}
    root.srcLocal = srcs.local === true
    root.srcImmich = srcs.immich === true
    root.srcWallhaven = srcs.wallhaven === true
    root.srcBing = srcs.bing === true
    var counts = data.pool_counts || {}
    root.localCount = Number(counts.local) || 0
    root.immichCount = Number(counts.immich) || 0
    root.wallhavenCount = Number(counts.wallhaven) || 0
    root.bingCount = Number(counts.bing) || 0
    root.hasImmichKey = data.has_immich_key === true
    root.hasImmichApiKey = data.has_immich_api_key === true
    root.blockedCount = Number(data.blocked_count) || 0
    root.lastError = safePlain(data.last_error || "")

    var cfg = data.config || {}
    if (typeof cfg.immich_url === "string") root.cfgImmichUrl = cfg.immich_url
    if (typeof cfg.immich_albums === "string") root.cfgImmichAlbums = cfg.immich_albums
    if (typeof cfg.immich_shared_links === "string") root.cfgImmichShares = cfg.immich_shared_links
    if (typeof cfg.immich_landscape_only === "boolean") root.cfgImmichLandscapeOnly = cfg.immich_landscape_only
    if (typeof cfg.immich_use_original === "boolean") root.cfgImmichUseOriginal = cfg.immich_use_original
    if (typeof cfg.local_folders === "string") root.cfgLocalFolders = cfg.local_folders
    if (typeof cfg.local_include_theme === "boolean") root.cfgLocalIncludeTheme = cfg.local_include_theme
    if (typeof cfg.favorites_dir === "string") root.cfgFavoritesDir = cfg.favorites_dir
    if (typeof cfg.wallhaven_query === "string") root.cfgWallhavenQuery = cfg.wallhaven_query
    if (typeof cfg.wallhaven_sorting === "string") root.cfgWallhavenSorting = cfg.wallhaven_sorting
  }

  function runAction(args, stdinText, callback) {
    if (actionProc.running) {
      root.pendingRequest = { args: args, stdinText: stdinText || "", callback: callback || null }
      return
    }
    root.busy = true
    root.activeStdinPayload = stdinText || ""
    root.activeCallback = callback || null
    actionProc.command = ["/usr/bin/python3", root.scriptPath].concat(args)
    actionProc.running = true
  }

  Component.onCompleted: {
    Qt.callLater(function() { root.runAction(["status"]) })
  }

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // Spacious centered gallery & settings window — loaded only when opened.
  Loader {
    id: windowLoader
    active: root.windowRequested
    source: Qt.resolvedUrl("VarietyWindow.qml")
    onLoaded: {
      item.host = root
      if (root.pendingWindowTab !== "") {
        var tab = root.pendingWindowTab
        root.pendingWindowTab = ""
        item.openWithTab(tab)
      }
    }
    onStatusChanged: {
      if (status === Loader.Error) {
        root.lastError = "Failed to load VarietyWindow.qml"
        Qt.callLater(function() { root.windowRequested = false })
      }
    }
  }

  Process {
    id: actionProc
    stdinEnabled: true
    onRunningChanged: {
      if (running && root.activeStdinPayload !== "") {
        var payload = root.activeStdinPayload
        root.activeStdinPayload = ""
        actionProc.write(payload + "\n")
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        var parsed = null
        if (raw) {
          try {
            parsed = JSON.parse(raw)
            root.applyStatus(parsed)
          } catch (e) {
            root.lastError = "Invalid status response"
          }
        }
        var cb = root.activeCallback
        root.activeCallback = null
        if (typeof cb === "function") cb(parsed)
      }
    }
    onExited: {
      root.busy = false
      root.activeStdinPayload = ""
      var cb = root.activeCallback
      root.activeCallback = null
      if (typeof cb === "function") cb(null)
      if (root.pendingRequest) {
        var next = root.pendingRequest
        root.pendingRequest = null
        root.runAction(next.args, next.stdinText, next.callback)
      }
    }
  }

  // Only runs while rotation is active; checks once per minute so suspend/resume
  // catches up without tight polling or idle background processes.
  Timer {
    id: scheduleTimer
    interval: 60000
    repeat: true
    running: !root.paused && root.intervalMinutes > 0
    onTriggered: root.runAction(["tick"])
  }

  implicitWidth: root.vertical ? (root.barSize || button.implicitWidth) : button.implicitWidth
  implicitHeight: root.vertical ? button.implicitHeight : (root.barSize || button.implicitHeight)

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.paused ? "󰥶" : "󰸉"
    active: root.busy
    tooltipText: strings.t("tooltip").arg(
      root.paused
        ? strings.t("status.paused")
        : (root.randomInterval
          ? strings.t("status.randomInterval")
          : strings.t("status.running").arg(Commons.I18n.formatNumber(root.intervalMinutes)))
    )
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) {
        root.runAction(["next"])
      } else if (mouseButton === Qt.MiddleButton) {
        root.runAction(["toggle-pause"])
      } else {
        root.popupOpen = !root.popupOpen
        if (root.popupOpen) root.runAction(["status"])
      }
    }
  }

  // Compact quick-control dropdown anchored to the bar icon
  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(320))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      width: parent.width
      spacing: Style.space(10)

      // Header row
      Item {
        width: parent.width
        height: Math.max(headerTitles.implicitHeight, refreshBtn.implicitHeight)

        Row {
          id: headerTitles
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(8)

          Text {
            textFormat: Text.PlainText
            text: strings.t("title")
            color: Commons.Color.popups.text
            font.family: Style.font.family
            font.pixelSize: Style.font.subtitle
            font.bold: true
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            textFormat: Text.PlainText
            text: root.busy
              ? strings.t("status.busy")
              : (root.paused
                ? strings.t("status.paused")
                : (root.randomInterval
                  ? strings.t("status.randomInterval")
                  : strings.t("status.running").arg(Commons.I18n.formatNumber(root.intervalMinutes))))
            color: Qt.darker(Commons.Color.popups.text, 1.35)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            anchors.verticalCenter: parent.verticalCenter
          }
        }

        Button {
          id: refreshBtn
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          iconText: "󰑐"
          tooltipText: strings.t("action.refresh")
          foreground: Commons.Color.popups.text
          enabled: !root.busy
          opacity: enabled ? 1.0 : 0.45
          onClicked: root.runAction(["refresh"])
        }
      }

      // Current wallpaper preview
      BorderSurface {
        width: parent.width
        height: Style.space(146)
        radius: Style.spacing.labelGap
        color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
        borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, Commons.Color.accent)

        SizedImage {
          id: previewImg
          anchors.fill: parent
          anchors.margins: Style.space(2)
          crop: true
          url: popup.visible && root.currentPath !== "" ? ("file://" + root.currentPath) : ""
          visible: String(url) !== ""
        }

        Text {
          textFormat: Text.PlainText
          anchors.centerIn: parent
          visible: previewImg.status !== Image.Ready
          text: "󰸉"
          color: Qt.darker(Commons.Color.popups.text, 1.4)
          font.family: Style.font.family
          font.pixelSize: Style.font.displayLarge
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: root.openManagerWindow("gallery")
        }
      }

      Column {
        width: parent.width
        spacing: Style.space(2)

        Text {
          textFormat: Text.PlainText
          width: parent.width
          elide: Text.ElideRight
          text: root.currentTitle !== "" ? root.currentTitle : strings.t("empty")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          font.bold: true
        }

        Text {
          textFormat: Text.PlainText
          width: parent.width
          elide: Text.ElideRight
          visible: text !== ""
          text: {
            var lbl = root.sourceLabel(root.currentSource)
            if (lbl && root.currentAlbum) return lbl + " · " + root.currentAlbum
            return lbl
          }
          color: Qt.darker(Commons.Color.popups.text, 1.35)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      // Quick transport controls — strictly symmetrical around center axis:
      // [Favorite] [Prev] [Pause/Play (center)] [Next] [Block]
      RowLayout {
        id: transportRow
        width: parent.width
        spacing: Style.space(6)
        LayoutMirroring.enabled: false
        LayoutMirroring.childrenInherit: true

        readonly property int btnHeight: Style.space(30)

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: transportRow.btnHeight
          iconText: root.isFavorite ? "󰋑" : "󰋕"
          tooltipText: root.isFavorite ? strings.t("action.unfavorite") : strings.t("action.favorite")
          foreground: Commons.Color.popups.text
          selected: root.isFavorite
          bordered: true
          enabled: !root.busy && root.currentPath !== ""
          opacity: enabled ? 1.0 : 0.4
          onClicked: root.runAction(["favorite"])
        }

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: transportRow.btnHeight
          iconText: "󰒮"
          tooltipText: strings.t("action.prev")
          foreground: Commons.Color.popups.text
          bordered: true
          enabled: !root.busy && root.canPrev
          opacity: enabled ? 1.0 : 0.4
          onClicked: root.runAction(["prev"])
        }

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: transportRow.btnHeight
          iconText: root.paused ? "󰐊" : "󰏤"
          tooltipText: root.paused ? strings.t("action.resume") : strings.t("action.pause")
          foreground: Commons.Color.popups.text
          selected: !root.paused
          bordered: true
          enabled: !root.busy
          onClicked: root.runAction(["toggle-pause"])
        }

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: transportRow.btnHeight
          iconText: "󰒭"
          tooltipText: strings.t("action.next")
          foreground: Commons.Color.popups.text
          bordered: true
          enabled: !root.busy
          onClicked: root.runAction(["next"])
        }

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: transportRow.btnHeight
          iconText: "󰆴"
          tooltipText: strings.t("action.block")
          foreground: Commons.Color.popups.text
          bordered: true
          enabled: !root.busy && root.currentPath !== ""
          opacity: enabled ? 1.0 : 0.4
          onClicked: root.runAction(["trash"])
        }
      }

      PanelSeparator {
        width: parent.width
        foreground: Commons.Color.popups.text
      }

      // Interval + Order rows — strictly flush 5-col presets + 2-col mode toggles
      Column {
        width: parent.width
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: strings.t("section.interval")
          color: Qt.darker(Commons.Color.popups.text, 1.35)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }

        RowLayout {
          id: intervalRow
          width: parent.width
          spacing: Style.space(4)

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
              Layout.preferredHeight: Style.space(28)
              text: modelData.label
              foreground: Commons.Color.popups.text
              selected: !root.randomInterval && root.intervalMinutes === modelData.mins
              bordered: true
              fontSize: Style.font.caption
              enabled: !root.busy && !root.randomInterval
              opacity: enabled ? 1.0 : 0.4
              onClicked: root.runAction(["set-interval", String(modelData.mins)])
            }
          }
        }

        RowLayout {
          id: scheduleModeRow
          width: parent.width
          spacing: Style.space(6)

          Button {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            Layout.preferredHeight: Style.space(28)
            iconText: root.randomOrder ? "󰒝" : "󰑖"
            text: root.randomOrder ? strings.t("order.random") : strings.t("order.sequential")
            foreground: Commons.Color.popups.text
            bordered: true
            fontSize: Style.font.caption
            enabled: !root.busy
            onClicked: root.runAction(["toggle-order"])
          }

          Button {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            Layout.preferredHeight: Style.space(28)
            iconText: root.randomInterval ? "󰄬" : "󰅐"
            text: strings.t("settings.randomInterval")
            foreground: Commons.Color.popups.text
            selected: root.randomInterval
            bordered: true
            fontSize: Style.font.caption
            enabled: !root.busy
            onClicked: root.runAction(["toggle-random-interval"])
          }
        }
      }

      // Sources toggles — 2x2 strictly symmetrical edge-to-edge grid
      Column {
        width: parent.width
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: strings.t("section.sources")
          color: Qt.darker(Commons.Color.popups.text, 1.35)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }

        GridLayout {
          id: sourceGrid
          width: parent.width
          columns: 2
          rowSpacing: Style.space(6)
          columnSpacing: Style.space(6)

          readonly property int cellHeight: Style.space(28)

          Button {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            Layout.preferredHeight: sourceGrid.cellHeight
            text: strings.t("source.local") + (root.localCount > 0 ? " (" + Commons.I18n.formatNumber(root.localCount) + ")" : "")
            foreground: Commons.Color.popups.text
            selected: root.srcLocal
            bordered: true
            fontSize: Style.font.caption
            enabled: !root.busy
            onClicked: root.runAction(["toggle-source", "local"])
          }

          Button {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            Layout.preferredHeight: sourceGrid.cellHeight
            text: strings.t("source.immich") + (root.immichCount > 0 ? " (" + Commons.I18n.formatNumber(root.immichCount) + ")" : "")
            foreground: Commons.Color.popups.text
            selected: root.srcImmich
            bordered: true
            fontSize: Style.font.caption
            enabled: !root.busy
            onClicked: root.runAction(["toggle-source", "immich"])
          }

          Button {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            Layout.preferredHeight: sourceGrid.cellHeight
            text: strings.t("source.wallhaven") + (root.wallhavenCount > 0 ? " (" + Commons.I18n.formatNumber(root.wallhavenCount) + ")" : "")
            foreground: Commons.Color.popups.text
            selected: root.srcWallhaven
            bordered: true
            fontSize: Style.font.caption
            enabled: !root.busy
            onClicked: root.runAction(["toggle-source", "wallhaven"])
          }

          Button {
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            Layout.preferredHeight: sourceGrid.cellHeight
            text: strings.t("source.bing") + (root.bingCount > 0 ? " (" + Commons.I18n.formatNumber(root.bingCount) + ")" : "")
            foreground: Commons.Color.popups.text
            selected: root.srcBing
            bordered: true
            fontSize: Style.font.caption
            enabled: !root.busy
            onClicked: root.runAction(["toggle-source", "bing"])
          }
        }
      }

      PanelSeparator {
        width: parent.width
        foreground: Commons.Color.popups.text
      }

      // Open standalone Gallery / Settings window — strictly 50/50 edge-to-edge
      RowLayout {
        id: footerRow
        width: parent.width
        spacing: Style.space(6)

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: Style.space(32)
          iconText: "󰋹"
          text: strings.t("action.gallery")
          foreground: Commons.Color.popups.text
          bordered: true
          fontSize: Style.font.caption
          onClicked: root.openManagerWindow("gallery")
        }

        Button {
          Layout.fillWidth: true
          Layout.preferredWidth: 1
          Layout.preferredHeight: Style.space(32)
          iconText: "󰒓"
          text: strings.t("action.settings")
          foreground: Commons.Color.popups.text
          bordered: true
          fontSize: Style.font.caption
          onClicked: root.openManagerWindow("settings")
        }
      }

      // Compact error / hint line
      Text {
        textFormat: Text.PlainText
        width: parent.width
        wrapMode: Text.Wrap
        visible: text !== ""
        text: root.lastError !== ""
          ? root.lastError
          : (root.srcImmich && !root.hasImmichKey ? strings.t("immich.keyMissing") : "")
        color: root.lastError !== "" ? Commons.Color.urgent : Qt.darker(Commons.Color.popups.text, 1.35)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }
  }
}
