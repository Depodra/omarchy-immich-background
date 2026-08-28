import QtQuick
import QtQuick.Controls
import Quickshell
import qs.Commons
import qs.Ui
import "Model.js" as Model

// Bar icon plus the settings popout. All state lives in the service; this
// panel only draws it and writes changes back through service.saveSettings.
Panel {
  id: root
  moduleName: "immich-background"
  ipcTarget: ""
  manageIpc: false

  readonly property var service: bar && bar.shell && typeof bar.shell.serviceFor === "function"
    ? bar.shell.serviceFor("immich-background") : null

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color background: bar ? bar.background : Color.background
  readonly property color dim: Qt.rgba(
    foreground.r * 0.62 + background.r * 0.38,
    foreground.g * 0.62 + background.g * 0.38,
    foreground.b * 0.62 + background.b * 0.38, 1)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property var cfg: service ? service.settings : Model.normalize({})
  readonly property bool ready: service ? service.ready : false
  readonly property bool serviceMissing: service === null

  // Bar icon dims while nothing is configured or rotation is paused.
  readonly property bool active: ready && service && !service.paused && service.poolSize > 0
  readonly property color barIconColor: active ? barForeground : Qt.darker(barForeground, 1.55)

  property bool editingConnection: false
  property int tickCount: 0

  function save(patch) {
    if (service) service.saveSettings(patch)
  }

  function openFromHotkey() { open() }

  function open() {
    controller.show()
    if (service) {
      service.refreshKeyState()
      if (service.ready && !service.albumsLoaded) service.loadAlbums()
    }
    editingConnection = !ready
    urlField.text = cfg.serverUrl
    keyField.text = ""
  }

  function close() {
    controller.hide()
    editingConnection = false
  }

  function toggle() { opened ? close() : open() }

  function connectNow() {
    if (!service) return
    service.connect(urlField.text, keyField.text)
    keyField.text = ""
    editingConnection = false
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: ""
    tooltipText: root.service ? root.service.statusText : "Immich background"
    slotSize: Style.bar.statusSlot
    onPressed: function(b) {
      if (!root.service) { root.toggle(); return }
      if (b === Qt.MiddleButton) root.service.showNext()
      else if (b === Qt.RightButton) root.service.setPaused(!root.service.paused)
      else root.toggle()
    }
  }

  // Keeps the "next in N min" line honest while the panel is open.
  Timer {
    interval: 30000
    repeat: true
    running: root.opened
    onTriggered: root.tickCount++
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(460))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(680))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: urlField.activeFocus || keyField.activeFocus
        || albumSelect.popupOpen || intervalDropdown.popupOpen || transitionDropdown.popupOpen
        || durationDropdown.popupOpen || qualityDropdown.popupOpen || batteryDropdown.popupOpen
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (!root.service) return
        if (t === "n" || t === "N") root.service.showNext()
        else if (t === "p" || t === "P") root.service.setPaused(!root.service.paused)
      }

      Flickable {
        id: flick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: flick.width
          spacing: Style.space(12)

          // ---- hero
          PanelHero {
            width: parent.width
            title: "Immich background"
            meta: {
              root.tickCount
              if (root.serviceMissing) return "Service not loaded — enable the plugin"
              return root.service.statusText
            }
            detail: root.service && root.service.connected
              ? ("Immich " + root.service.serverVersion + (root.service.accountName ? " · " + root.service.accountName : ""))
              : ""
            foreground: root.foreground
            fontFamily: root.fontFamily
            iconComponent: Component {
              Text {
                text: ""
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          // ---- stock renderer still on: takeover did not happen
          Rectangle {
            visible: root.service && root.service.stockBackgroundEnabled
            width: parent.width
            implicitHeight: takeoverRow.implicitHeight + Style.space(16)
            color: Style.selectedFillFor(root.foreground, Color.accent)
            radius: Style.cornerRadius

            Column {
              id: takeoverRow
              anchors.fill: parent
              anchors.margins: Style.space(8)
              spacing: Style.space(6)

              Text {
                width: parent.width
                wrapMode: Text.WordWrap
                text: "Omarchy's own background renderer is still enabled, so two things are drawing the desktop."
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
              Button {
                text: "Let Immich draw the background"
                bordered: true
                foreground: root.foreground
                onClicked: root.service.takeOver()
              }
            }
          }

          // ---- connection
          PanelSectionHeader { text: "Server"; foreground: root.dim; fontFamily: root.fontFamily }

          Column {
            width: parent.width
            spacing: Style.space(8)

            Row {
              visible: !root.editingConnection
              width: parent.width
              spacing: Style.space(8)

              Column {
                width: parent.width - editButton.width - parent.spacing
                spacing: Style.space(2)
                Text {
                  width: parent.width
                  elide: Text.ElideMiddle
                  text: root.cfg.serverUrl || "No server configured"
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }
                Text {
                  width: parent.width
                  wrapMode: Text.WordWrap
                  text: root.service
                    ? (root.service.connectionError !== "" ? root.service.connectionError
                      : (root.service.hasApiKey ? "API key stored in the keyring" : "No API key stored"))
                    : ""
                  color: root.service && root.service.connectionError !== "" ? root.urgent : root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }
              Button {
                id: editButton
                anchors.verticalCenter: parent.verticalCenter
                text: "Edit…"
                bordered: true
                foreground: root.foreground
                onClicked: {
                  urlField.text = root.cfg.serverUrl
                  keyField.text = ""
                  root.editingConnection = true
                  Qt.callLater(function() { urlField.forceActiveFocus() })
                }
              }
            }

            Column {
              visible: root.editingConnection
              width: parent.width
              spacing: Style.space(8)

              TextField {
                id: urlField
                width: parent.width
                placeholderText: "https://photos.example.com"
                foreground: root.foreground
                font.family: root.fontFamily
                Keys.onPressed: function(event) {
                  if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) { keyField.forceActiveFocus(); event.accepted = true }
                  else if (event.key === Qt.Key_Escape) { root.editingConnection = false; event.accepted = true }
                }
              }
              TextField {
                id: keyField
                width: parent.width
                password: true
                placeholderText: root.service && root.service.hasApiKey ? "API key (leave blank to keep the stored one)" : "API key"
                foreground: root.foreground
                font.family: root.fontFamily
                Keys.onPressed: function(event) {
                  if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) { root.connectNow(); event.accepted = true }
                  else if (event.key === Qt.Key_Escape) { root.editingConnection = false; event.accepted = true }
                }
              }
              Text {
                width: parent.width
                wrapMode: Text.WordWrap
                text: "Create the key in Immich under Account settings → API keys with album.read, asset.read, asset.view and asset.download (user.read is optional, it only names the account here)."
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
              Row {
                spacing: Style.space(8)
                Button {
                  text: "Connect"
                  bordered: true
                  foreground: root.foreground
                  enabled: urlField.text.trim() !== ""
                  onClicked: root.connectNow()
                }
                Button {
                  text: "Cancel"
                  foreground: root.foreground
                  onClicked: root.editingConnection = false
                }
                Button {
                  visible: root.service && root.service.hasApiKey
                  text: "Forget key"
                  foreground: root.urgent
                  onClicked: { root.service.forgetKey(); root.editingConnection = false }
                }
              }
            }
          }

          // ---- albums
          PanelSectionHeader { text: "Albums"; foreground: root.dim; fontFamily: root.fontFamily }

          Column {
            width: parent.width
            spacing: Style.space(8)

            MultiSelect {
              id: albumSelect
              width: parent.width
              showLabel: false
              values: root.cfg.albumIds
              options: root.service ? Model.albumOptions(root.service.albums) : []
              placeholderText: "Filter albums…"
              emptyText: root.service && root.service.albumsLoaded ? "No albums on this server" : "Connect to load albums"
              noSelectionText: root.cfg.includeFavorites ? "Favourites only (no albums)" : "Choose one or more albums"
              foreground: root.foreground
              fontFamily: root.fontFamily
              onChanged: function(values) { root.save({ albumIds: values }) }
            }

            Row {
              spacing: Style.space(8)
              Button {
                text: root.service && root.service.albumsLoaded ? "Reload albums" : "Load albums"
                bordered: true
                foreground: root.foreground
                enabled: root.service && root.service.hasApiKey && root.cfg.serverUrl !== ""
                onClicked: root.service.loadAlbums()
              }
              Text {
                anchors.verticalCenter: parent.verticalCenter
                text: root.cfg.albumIds.length === 0 ? ""
                  : root.cfg.albumIds.length + (root.cfg.albumIds.length === 1 ? " album" : " albums") + " selected"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }

            Toggle {
              width: parent.width
              label: "Include favourites"
              description: "Add every photo you have marked as a favourite, from any album"
              checked: root.cfg.includeFavorites
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.save({ includeFavorites: !root.cfg.includeFavorites })
            }

            Toggle {
              width: parent.width
              label: "Landscape photos only"
              description: "Skip portrait shots, which crop badly on a wide screen"
              checked: root.cfg.landscapeOnly
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.save({ landscapeOnly: !root.cfg.landscapeOnly })
            }
          }

          // ---- rotation
          PanelSectionHeader { text: "Rotation"; foreground: root.dim; fontFamily: root.fontFamily }

          Column {
            width: parent.width
            spacing: Style.space(8)

            Dropdown {
              id: intervalDropdown
              width: parent.width
              label: "Change the background"
              value: String(root.cfg.intervalMinutes)
              options: Model.INTERVALS
              fontFamily: root.fontFamily
              onChanged: function(v) { root.save({ intervalMinutes: parseInt(v, 10) }) }
            }

            Dropdown {
              id: batteryDropdown
              width: parent.width
              label: "On battery"
              value: root.cfg.onBattery
              options: Model.BATTERY
              fontFamily: root.fontFamily
              onChanged: function(v) { root.save({ onBattery: v }) }
            }

            Dropdown {
              id: qualityDropdown
              width: parent.width
              label: "Image size to download"
              value: root.cfg.quality
              options: Model.QUALITIES
              fontFamily: root.fontFamily
              onChanged: function(v) { root.save({ quality: v }) }
            }
          }

          // ---- transition
          PanelSectionHeader { text: "Animation"; foreground: root.dim; fontFamily: root.fontFamily }

          Column {
            width: parent.width
            spacing: Style.space(8)

            Dropdown {
              id: transitionDropdown
              width: parent.width
              label: "Style"
              value: root.cfg.transition
              options: Model.TRANSITIONS
              fontFamily: root.fontFamily
              onChanged: function(v) { root.save({ transition: v }) }
            }

            Dropdown {
              id: durationDropdown
              width: parent.width
              label: "Duration"
              enabled: root.cfg.transition !== "none"
              opacity: enabled ? 1 : 0.5
              value: String(root.cfg.transitionMs)
              options: Model.DURATIONS
              fontFamily: root.fontFamily
              onChanged: function(v) { root.save({ transitionMs: parseInt(v, 10) }) }
            }
          }

          // ---- actions
          PanelSeparator { width: parent.width }

          Row {
            spacing: Style.space(8)
            Button {
              text: "Next photo"
              bordered: true
              foreground: root.foreground
              enabled: root.ready && root.service.poolSize > 0
              onClicked: root.service.showNext()
            }
            Button {
              text: root.service && root.service.paused ? "Resume" : "Pause"
              bordered: true
              foreground: root.foreground
              enabled: root.ready
              onClicked: root.service.setPaused(!root.service.paused)
            }
            Button {
              text: "Re-index"
              foreground: root.foreground
              enabled: root.ready && !root.service.busy
              tooltipText: "Rebuild the list of photos from the chosen albums"
              onClicked: root.service.refreshPool(true)
            }
          }

          Text {
            visible: root.service && root.service.lastError !== ""
            width: parent.width
            wrapMode: Text.WordWrap
            text: root.service ? root.service.lastError : ""
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Text {
            width: parent.width
            wrapMode: Text.WordWrap
            text: "Double-click the desktop for the next photo, right double-click for the theme switcher. Keys: n next, p pause."
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Button {
            text: "Hand the background back to Omarchy…"
            foreground: root.dim
            tooltipText: "Re-enables Omarchy's renderer and disables this plugin. Settings are kept."
            onClicked: { root.close(); root.service.handBack() }
          }
        }
      }
    }
  }
}
