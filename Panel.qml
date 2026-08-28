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
  readonly property bool hasServer: service && service.hasApiKey && cfg.serverUrl !== ""

  // Bar icon dims while nothing is configured or rotation is paused.
  readonly property bool active: ready && service && !service.paused && service.poolSize > 0
  readonly property color barIconColor: active ? barForeground : Qt.darker(barForeground, 1.55)

  property bool editingConnection: false
  property int tickCount: 0

  function save(patch) {
    if (service) service.saveSettings(patch)
  }

  // Sections remember whether they were left open, in settings.json.
  function setSectionOpen(key, open) {
    var next = cfg.openSections.filter(function(k) { return k !== key })
    if (open) next.push(key)
    save({ openSections: next })
  }

  function serverSummary() {
    if (!service) return ""
    if (cfg.serverUrl === "") return "not configured"
    var host = cfg.serverUrl.replace(/^https?:\/\//, "")
    if (service.connectionError !== "") return host + " · " + service.connectionError
    if (!service.hasApiKey) return host + " · no API key"
    if (!service.connected) return host
    var perms = Model.permissionSummary(service.permissions)
    return host + " · connected" + (perms !== "" && perms !== "all permissions granted" ? " · " + perms : "")
  }

  function openFromHotkey() { open() }

  function open() {
    controller.show()
    if (service) {
      service.refreshKeyState()
      if (hasServer && !service.albumsLoaded) service.loadAlbums()
    }
    editingConnection = !ready && cfg.sharedLinks.length === 0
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

  function addSharedLink() {
    var parsed = Model.parseSharedLink(shareField.text)
    if (!parsed) { shareError.visible = true; return }
    shareError.visible = false
    var next = cfg.sharedLinks.slice()
    var clean = parsed.url + "/share/" + parsed.key
    if (next.indexOf(clean) === -1) next.push(clean)
    save({ sharedLinks: next })
    shareField.text = ""
  }

  function removeSharedLink(link) {
    save({ sharedLinks: cfg.sharedLinks.filter(function(l) { return l !== link }) })
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "\uf03e"
    tooltipText: root.service ? root.service.statusText : "Immich background"
    slotSize: Style.bar.statusSlot
    onPressed: function(b) {
      if (!root.service) { root.toggle(); return }
      if (b === Qt.MiddleButton) root.service.showNext(true)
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

  component SectionHeader: PanelSectionHeader {
    foreground: root.dim
    fontFamily: root.fontFamily
  }

  component Setting: Toggle {
    width: parent ? parent.width : implicitWidth
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  component Choice: Dropdown {
    width: parent ? parent.width : implicitWidth
    fontFamily: root.fontFamily
  }

  component Caption: Text {
    width: parent ? parent.width : implicitWidth
    wrapMode: Text.WordWrap
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
  }

  component Action: Button {
    bordered: true
    foreground: root.foreground
  }

  // A collapsible group of settings. The header row shows a one-line summary
  // while collapsed; the body animates its height the way the network
  // panel's band pills do. `forced` keeps a section open when it needs
  // attention (nothing configured, connection error) regardless of what the
  // user last chose.
  component Section: Column {
    id: sec
    property string key: ""
    property string title: ""
    property string summary: ""
    property bool forced: false
    readonly property bool expanded: forced || root.cfg.openSections.indexOf(key) !== -1
    default property alias content: body.data

    width: parent ? parent.width : implicitWidth
    spacing: Style.space(8)

    Item {
      width: parent.width
      height: headerRow.implicitHeight

      Row {
        id: headerRow
        width: parent.width
        spacing: Style.space(6)

        Text {
          id: chevron
          anchors.verticalCenter: parent.verticalCenter
          text: sec.expanded ? "\uf078" : "\uf054"
          color: sec.forced ? Qt.darker(root.dim, 1.3) : root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
        SectionHeader {
          id: header
          anchors.verticalCenter: parent.verticalCenter
          text: sec.title
        }
        Text {
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, parent.width - chevron.width - header.width - parent.spacing * 2)
          visible: !sec.expanded && sec.summary !== ""
          text: sec.summary
          elide: Text.ElideRight
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      MouseArea {
        anchors.fill: parent
        enabled: !sec.forced
        cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: root.setSectionOpen(sec.key, !sec.expanded)
      }
    }

    Item {
      width: parent.width
      clip: true
      visible: height > 0
      height: sec.expanded ? body.implicitHeight : 0
      opacity: sec.expanded ? 1 : 0

      Behavior on height { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
      Behavior on opacity { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }

      Column {
        id: body
        width: parent.width
        spacing: Style.space(8)
      }
    }
  }

  // One line of the permission readout: glyph, permission id, what it unlocks.
  component PermissionRow: Row {
    property var row: ({})
    width: parent ? parent.width : implicitWidth
    spacing: Style.space(8)
    Text {
      width: Style.space(14)
      text: row.state === "yes" ? "\uf00c" : row.state === "no" ? "\uf00d" : "\uf128"
      color: row.state === "yes" ? root.foreground : row.state === "no" && row.required ? root.urgent : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Text {
      width: Style.space(118)
      text: row.id
      elide: Text.ElideRight
      color: row.state === "no" ? (row.required ? root.urgent : root.dim) : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Caption {
      width: parent.width - Style.space(132) - parent.spacing * 2
      text: row.state === "no" ? row.without : row.state === "unknown" ? row.feature + " — could not check" : row.feature
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(480))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(720))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: urlField.activeFocus || keyField.activeFocus || shareField.activeFocus
        || afterField.activeFocus || beforeField.activeFocus || caField.activeFocus
        || albumSelect.popupOpen || peopleSelect.popupOpen || tagSelect.popupOpen
        || intervalDropdown.popupOpen || orderDropdown.popupOpen || batteryDropdown.popupOpen
        || transitionDropdown.popupOpen || durationDropdown.popupOpen || fillDropdown.popupOpen
        || lockDropdown.popupOpen || qualityDropdown.popupOpen || prefetchDropdown.popupOpen
        || ratingDropdown.popupOpen
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (!root.service) return
        if (t === "n" || t === "N") root.service.showNext(true)
        else if (t === "p" || t === "P") root.service.setPaused(!root.service.paused)
        else if (t === "o" || t === "O") root.service.openCurrent()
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
                text: "\uf03e"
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
              Action { text: "Let Immich draw the background"; onClicked: root.service.takeOver() }
            }
          }

          // ---- now showing
          Column {
            visible: root.service && root.service.currentAssetId !== ""
            width: parent.width
            spacing: Style.space(8)

            SectionHeader { text: "Now showing" }

            Row {
              width: parent.width
              spacing: Style.space(10)

              Rectangle {
                width: Style.space(120)
                height: Style.space(68)
                color: "transparent"
                border.width: Style.normalBorderWidth
                border.color: Style.normalBorderColor
                radius: Style.cornerRadius
                clip: true
                Image {
                  anchors.fill: parent
                  anchors.margins: 1
                  source: root.service && root.service.currentPath !== "" ? Util.fileUrl(root.service.currentPath) : ""
                  sourceSize: Qt.size(240, 136)
                  fillMode: Image.PreserveAspectCrop
                  asynchronous: true
                  cache: false
                }
              }

              Column {
                width: parent.width - Style.space(130)
                spacing: Style.space(4)
                anchors.verticalCenter: parent.verticalCenter
                Text {
                  width: parent.width
                  wrapMode: Text.WordWrap
                  text: root.service ? (root.service.currentCaption || root.service.currentAssetId) : ""
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }
                Caption {
                  text: root.service && root.service.currentAsset ? String(root.service.currentAsset.name || "")
                    + (root.cfg.perMonitor && root.service.screenNames.length > 1 ? " · one photo per screen" : "") : ""
                }
              }
            }

            Flow {
              width: parent.width
              spacing: Style.space(6)
              Action { text: "Next"; onClicked: root.service.showNext(true) }
              Action { text: "Open in Immich…"; enabled: root.service && root.service.currentUrl !== ""; onClicked: root.service.openCurrent() }
              Action { text: "Copy link"; enabled: root.service && root.service.currentUrl !== ""; onClicked: root.service.copyCurrentLink() }
              Button { text: "Never show again"; foreground: root.urgent; onClicked: root.service.excludeCurrent() }
            }
          }

          // ---- connection
          Section {
            key: "server"
            title: "Server"
            summary: { root.tickCount; return root.serverSummary() }
            forced: root.editingConnection || !root.hasServer || (root.service && root.service.connectionError !== "")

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
                Caption {
                  text: root.service
                    ? (root.service.connectionError !== "" ? root.service.connectionError
                      : (root.service.hasApiKey ? "API key stored in the keyring" : "No API key stored"))
                    : ""
                  color: root.service && root.service.connectionError !== "" ? root.urgent : root.dim
                }
              }
              Action {
                id: editButton
                anchors.verticalCenter: parent.verticalCenter
                text: "Edit…"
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
              Caption {
                text: "Create the key in Immich under Account settings → API keys with album.read, asset.read, asset.view and asset.download. Optional: user.read (names the account), person.read and tag.read (filters)."
              }
              Row {
                spacing: Style.space(8)
                Action { text: "Connect"; enabled: urlField.text.trim() !== ""; onClicked: root.connectNow() }
                Button { text: "Cancel"; foreground: root.foreground; onClicked: root.editingConnection = false }
                Button {
                  visible: root.service && root.service.hasApiKey
                  text: "Forget key"
                  foreground: root.urgent
                  onClicked: { root.service.forgetKey(); root.editingConnection = false }
                }
              }
            }

            // ---- what the stored key can do
            Row {
              visible: !root.editingConnection
              width: parent.width
              spacing: Style.space(8)
              Action {
                text: root.service && root.service.permissionsChecking ? "Checking…" : "Check permissions"
                enabled: root.hasServer && root.service && !root.service.permissionsChecking
                onClicked: root.service.checkPermissions()
              }
              Caption {
                width: parent.width - Style.space(150)
                anchors.verticalCenter: parent.verticalCenter
                text: root.service && root.service.permissions ? Model.permissionSummary(root.service.permissions)
                  : "Shows which features this API key can use"
              }
            }
            Column {
              visible: !root.editingConnection && root.service && root.service.permissions !== null
              width: parent.width
              spacing: Style.space(3)
              Repeater {
                model: Model.permissionRows(root.service ? root.service.permissions : null)
                PermissionRow { required property var modelData; row: modelData }
              }
            }

            Setting {
              label: "Accept self-signed certificate"
              description: "Skips TLS verification for this server. Prefer a CA file below."
              checked: root.cfg.insecureTls
              onClicked: root.save({ insecureTls: !root.cfg.insecureTls })
            }
            TextField {
              id: caField
              width: parent.width
              placeholderText: "CA certificate file (optional), e.g. /etc/ssl/certs/home-ca.pem"
              text: root.cfg.caCertPath
              foreground: root.foreground
              font.family: root.fontFamily
              onEditingFinished: if (text.trim() !== root.cfg.caCertPath) root.save({ caCertPath: text.trim() })
            }
          }

          // ---- sources
          Section {
            key: "sources"
            title: "Photos to draw from"
            summary: Model.sourceSummary(root.cfg, root.service ? root.service.albums : [])
            forced: !Model.hasSource(root.cfg)

            MultiSelect {
              id: albumSelect
              width: parent.width
              showLabel: false
              values: root.cfg.albumIds
              options: root.service ? Model.albumOptions(root.service.albums) : []
              placeholderText: "Filter albums…"
              emptyText: root.service && root.service.albumsLoaded ? "No albums on this server" : "Connect to load albums"
              noSelectionText: root.cfg.includeFavorites || root.cfg.notInAlbum ? "No albums (other sources selected)" : "Choose one or more albums"
              foreground: root.foreground
              fontFamily: root.fontFamily
              onChanged: function(values) { root.save({ albumIds: values }) }
            }

            Row {
              spacing: Style.space(8)
              Action {
                text: root.service && root.service.albumsLoaded ? "Reload albums" : "Load albums"
                enabled: root.hasServer
                onClicked: root.service.loadAlbums()
              }
              Caption {
                width: implicitWidth
                anchors.verticalCenter: parent.verticalCenter
                text: root.cfg.albumIds.length === 0 ? ""
                  : root.cfg.albumIds.length + (root.cfg.albumIds.length === 1 ? " album" : " albums") + " selected"
              }
            }

            Setting {
              label: "Include favourites"
              description: "Add every photo you have marked as a favourite, from any album"
              checked: root.cfg.includeFavorites
              onClicked: root.save({ includeFavorites: !root.cfg.includeFavorites })
            }

            Setting {
              label: "Include photos not in any album"
              description: "The loose photos in your library"
              checked: root.cfg.notInAlbum
              onClicked: root.save({ notInAlbum: !root.cfg.notInAlbum })
            }

            Caption { text: "Shared links — paste a link someone sent you (https://…/share/…). No account or API key is needed for these." }

            Row {
              width: parent.width
              spacing: Style.space(6)
              TextField {
                id: shareField
                width: parent.width - addShare.width - parent.spacing
                placeholderText: "https://photos.example.com/share/AbC123…"
                foreground: root.foreground
                font.family: root.fontFamily
                Keys.onPressed: function(event) {
                  if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) { root.addSharedLink(); event.accepted = true }
                }
              }
              Action { id: addShare; text: "Add"; enabled: shareField.text.trim() !== ""; onClicked: root.addSharedLink() }
            }
            Caption { id: shareError; visible: false; text: "That does not look like an Immich shared link."; color: root.urgent }

            Repeater {
              model: root.cfg.sharedLinks
              Row {
                required property string modelData
                width: column.width
                spacing: Style.space(6)
                Text {
                  width: parent.width - removeShare.width - parent.spacing
                  elide: Text.ElideMiddle
                  text: modelData
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  anchors.verticalCenter: parent.verticalCenter
                }
                Button { id: removeShare; text: "Remove"; foreground: root.urgent; onClicked: root.removeSharedLink(modelData) }
              }
            }
          }

          // ---- filters
          Section {
            key: "filters"
            title: "Filters"
            summary: Model.filterSummary(root.cfg)

            Caption { text: "Filters narrow every source above. With no source ticked they apply to your whole library." }

            Row {
              width: parent.width
              spacing: Style.space(6)
              MultiSelect {
                id: peopleSelect
                width: parent.width - loadPeople.width - parent.spacing
                enabled: !root.service || root.service.can("person.read")
                opacity: enabled ? 1 : 0.5
                showLabel: false
                values: root.cfg.personIds
                options: root.service ? Model.namedOptions(root.service.people, "") : []
                placeholderText: "Filter people…"
                emptyText: root.service && root.service.peopleLoaded ? "No named people" : "Load people (needs person.read)"
                noSelectionText: enabled ? "Anyone" : "Key lacks person.read"
                foreground: root.foreground
                fontFamily: root.fontFamily
                onChanged: function(values) { root.save({ personIds: values }) }
              }
              Action { id: loadPeople; text: "People"; enabled: root.hasServer && root.service.can("person.read"); onClicked: root.service.loadPeople() }
            }

            Row {
              width: parent.width
              spacing: Style.space(6)
              MultiSelect {
                id: tagSelect
                width: parent.width - loadTags.width - parent.spacing
                enabled: !root.service || root.service.can("tag.read")
                opacity: enabled ? 1 : 0.5
                showLabel: false
                values: root.cfg.tagIds
                options: root.service ? Model.namedOptions(root.service.tags, "") : []
                placeholderText: "Filter tags…"
                emptyText: root.service && root.service.tagsLoaded ? "No tags" : "Load tags (needs tag.read)"
                noSelectionText: enabled ? "Any tag" : "Key lacks tag.read"
                foreground: root.foreground
                fontFamily: root.fontFamily
                onChanged: function(values) { root.save({ tagIds: values }) }
              }
              Action { id: loadTags; text: "Tags"; enabled: root.hasServer && root.service.can("tag.read"); onClicked: root.service.loadTags() }
            }

            Choice {
              id: ratingDropdown
              label: "Minimum rating"
              value: String(root.cfg.minRating)
              options: Model.RATINGS
              onChanged: function(v) { root.save({ minRating: parseInt(v, 10) }) }
            }

            Row {
              width: parent.width
              spacing: Style.space(6)
              TextField {
                id: afterField
                width: (parent.width - parent.spacing) / 2
                placeholderText: "Taken after (YYYY-MM-DD)"
                text: root.cfg.takenAfter
                foreground: root.foreground
                font.family: root.fontFamily
                onEditingFinished: root.save({ takenAfter: text.trim() })
              }
              TextField {
                id: beforeField
                width: (parent.width - parent.spacing) / 2
                placeholderText: "Taken before (YYYY-MM-DD)"
                text: root.cfg.takenBefore
                foreground: root.foreground
                font.family: root.fontFamily
                onEditingFinished: root.save({ takenBefore: text.trim() })
              }
            }

            Setting {
              label: "Landscape photos only"
              description: "Skip portrait shots, which crop badly on a wide screen"
              checked: root.cfg.landscapeOnly
              onClicked: root.save({ landscapeOnly: !root.cfg.landscapeOnly })
            }

            Row {
              visible: root.service && root.service.excludedCount > 0
              spacing: Style.space(8)
              Caption {
                width: implicitWidth
                anchors.verticalCenter: parent.verticalCenter
                text: root.service ? root.service.excludedCount + " photo" + (root.service.excludedCount === 1 ? "" : "s") + " marked never show again" : ""
              }
              Button { text: "Clear"; foreground: root.foreground; onClicked: root.service.clearExcluded() }
            }
          }

          // ---- rotation
          Section {
            key: "rotation"
            title: "Rotation"
            summary: Model.rotationSummary(root.cfg)

            Choice {
              id: intervalDropdown
              label: "Change the background"
              value: String(root.cfg.intervalMinutes)
              options: Model.INTERVALS
              onChanged: function(v) { root.save({ intervalMinutes: parseInt(v, 10) }) }
            }
            Choice {
              id: orderDropdown
              label: "Order"
              value: root.cfg.order
              options: Model.ORDERS
              onChanged: function(v) { root.save({ order: v }) }
            }
            Choice {
              id: batteryDropdown
              label: "On battery"
              value: root.cfg.onBattery
              options: Model.BATTERY
              onChanged: function(v) { root.save({ onBattery: v }) }
            }
            Setting {
              label: "Only change when the desktop can be seen"
              description: "Wait while the screen is off or a window is fullscreen"
              checked: root.cfg.skipWhenHidden
              onClicked: root.save({ skipWhenHidden: !root.cfg.skipWhenHidden })
            }
            Setting {
              label: "New photo on wake or unlock"
              description: "Change right after resuming from sleep or unlocking"
              checked: root.cfg.changeOnWake
              onClicked: root.save({ changeOnWake: !root.cfg.changeOnWake })
            }
            Setting {
              label: "Pause downloads on metered connections"
              description: "On tethering, rotate through already-downloaded photos"
              checked: root.cfg.pauseOnMetered
              onClicked: root.save({ pauseOnMetered: !root.cfg.pauseOnMetered })
            }
          }

          // ---- display
          Section {
            key: "display"
            title: "Display"
            summary: Model.displaySummary(root.cfg)

            Choice {
              id: transitionDropdown
              label: "Animation"
              value: root.cfg.transition
              options: Model.TRANSITIONS
              onChanged: function(v) { root.save({ transition: v }) }
            }
            Choice {
              id: durationDropdown
              label: "Duration"
              enabled: root.cfg.transition !== "none"
              opacity: enabled ? 1 : 0.5
              value: String(root.cfg.transitionMs)
              options: Model.DURATIONS
              onChanged: function(v) { root.save({ transitionMs: parseInt(v, 10) }) }
            }
            Choice {
              id: fillDropdown
              label: "Fit"
              value: root.cfg.fillMode
              options: Model.FILL_MODES
              onChanged: function(v) { root.save({ fillMode: v }) }
            }
            Setting {
              label: "Slow zoom while displayed (Ken Burns)"
              description: "Keeps the GPU busy, so it only runs on mains power"
              checked: root.cfg.kenBurns
              onClicked: root.save({ kenBurns: !root.cfg.kenBurns })
            }
            Setting {
              visible: root.service && root.service.screenNames.length > 1
              label: "A different photo on each screen"
              description: root.service ? root.service.screenNames.join(", ") : ""
              checked: root.cfg.perMonitor
              onClicked: root.save({ perMonitor: !root.cfg.perMonitor })
            }
            Choice {
              id: lockDropdown
              label: "Lock screen"
              value: root.cfg.lockScreen
              options: Model.LOCK_MODES
              onChanged: function(v) { root.save({ lockScreen: v }) }
            }
            Caption {
              visible: root.cfg.lockScreen === "fixed"
              text: "Pick the lock-screen image with `omarchy theme bg set <file>`; the desktop keeps rotating."
            }
            Setting {
              label: "Notify on change"
              description: "A short notification with where and when the photo was taken"
              checked: root.cfg.notifyOnChange
              onClicked: root.save({ notifyOnChange: !root.cfg.notifyOnChange })
            }
          }

          // ---- network
          Section {
            key: "downloads"
            title: "Downloads"
            summary: Model.downloadSummary(root.cfg)

            Choice {
              id: qualityDropdown
              label: "Image size"
              value: root.cfg.quality
              options: Model.qualityOptions(root.service ? root.service.permissions : null, root.cfg.quality)
              onChanged: function(v) { root.save({ quality: v }) }
            }
            Caption {
              visible: root.service && !root.service.can("asset.download")
              text: root.cfg.quality === "original"
                ? "This key lacks asset.download, so Original downloads will fail — pick Full size or add the permission."
                : "Original file is hidden: this key lacks asset.download."
              color: root.cfg.quality === "original" ? root.urgent : root.dim
            }
            Choice {
              id: prefetchDropdown
              label: "Download ahead"
              value: String(root.cfg.prefetchCount)
              options: Model.PREFETCH
              onChanged: function(v) { root.save({ prefetchCount: parseInt(v, 10) }) }
            }
            Caption { text: "Photos downloaded ahead keep the rotation going offline. The cache keeps the newest " + root.cfg.cacheKeep + " files." }
          }

          // ---- actions
          PanelSeparator { width: parent.width }

          Flow {
            width: parent.width
            spacing: Style.space(8)
            Action {
              text: root.service && root.service.paused ? "Resume" : "Pause"
              enabled: root.ready
              onClicked: root.service.setPaused(!root.service.paused)
            }
            Button {
              text: "Re-index"
              foreground: root.foreground
              enabled: root.ready && !root.service.busy
              tooltipText: "Rebuild the list of photos from the sources and filters above"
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

          Caption { text: "Double-click the desktop for the next photo, right double-click for the theme switcher. Keys: n next, p pause, o open in Immich." }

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
