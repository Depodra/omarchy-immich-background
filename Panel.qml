import QtQuick
import QtQuick.Controls
import Quickshell
import qs.Commons
import qs.Ui
import "Model.js" as Model
import "Link.js" as Link

// Bar icon plus the settings popout. All state lives in the service; this
// panel only draws it and writes changes back through service.saveSettings.
//
// Layout — stage and shelf. The photos on screen are the hero, with the
// status line and the pause/next transport on the same row. Anything that
// needs attention takes one slot right under it. The settings groups sit on
// a two-column shelf of tiles whose summaries are the groups' values, so the
// whole configuration reads at a glance; opening a group replaces the shelf
// (a breadcrumb leads back) rather than growing under it, so the panel never
// outgrows its cap. Inside a group the shell's own grammar holds: rows are
// glyph · title/detail · trailing icon actions, secondary actions sit as
// quiet text buttons under the rows they act on.
Panel {
  id: root
  moduleName: Model.PLUGIN_ID
  ipcTarget: ""
  manageIpc: false

  readonly property var service: bar && bar.shell && typeof bar.shell.serviceFor === "function"
    ? bar.shell.serviceFor(Model.PLUGIN_ID) : null

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color background: bar ? bar.background : Color.background
  // Muted text: the foreground pulled toward the background. The shell's
  // panels use Qt.darker(foreground, 1.45), which divides HSV value and so
  // dims a light foreground on a dark theme but *darkens* a dark foreground
  // on a light one (Catppuccin Latte, Flexoki Light…), where muted text
  // comes out bolder than the body. Mixing toward the background by the
  // matching fraction paints the same colour on dark themes and stays muted
  // on light ones.
  readonly property color dim: fade(foreground, 0.38)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property var cfg: service ? service.settings : Model.normalize({})
  readonly property bool ready: service ? service.ready : false
  readonly property bool serviceMissing: service === null
  readonly property bool hasServer: service ? service.hasServer : false
  readonly property var link: service ? service.link : ({ phase: "unconfigured", detail: "" })

  // Bar icon dims while nothing is configured or rotation is paused.
  readonly property bool active: service ? service.active : false
  readonly property color barIconColor: active ? barForeground : fade(barForeground, 0.44)

  property bool editingConnection: false

  // The settings groups, in shelf order, and the one whose controls replace
  // the shelf: a group the panel opened because it needs attention (never
  // written to ui.json), else the one the user left open.
  readonly property var groupKeys: ["server", "sources", "filters", "rotation", "display", "downloads"]
  readonly property var groupTitles: ({ server: "Server", sources: "Photos to draw from", filters: "Filters",
    rotation: "Rotation", display: "Display", downloads: "Downloads" })
  property string forcedGroup: ""
  readonly property string openGroup: forcedGroup !== "" ? forcedGroup
    : groupKeys.indexOf(ui.openSection) !== -1 ? ui.openSection : ""

  function save(patch) {
    if (service) service.saveSettings(patch)
  }

  function tint(c, a) { return Qt.rgba(c.r, c.g, c.b, a) }
  function fade(c, f) {
    var b = root.background
    return Qt.rgba(c.r + (b.r - c.r) * f, c.g + (b.g - c.g) * f, c.b + (b.b - c.b) * f, c.a)
  }
  function host(url) { return String(url || "").replace(/^https?:\/\//, "").replace(/\/+$/, "") }
  // Plain http to anything but this machine sends the API key in the clear.
  readonly property bool plainHttp: /^http:\/\//i.test(cfg.serverUrl)
    && !/^http:\/\/(localhost|127\.[0-9.]+|\[::1\])(:|\/|$)/i.test(cfg.serverUrl)

  // The open group is remembered in ui.json.
  UiState { id: ui; service: root.service }

  function openFromHotkey() { open() }

  function open() {
    controller.show()
    if (service) {
      service.refreshKeyState()
      if (hasServer && !service.albumsLoaded) service.loadAlbums()
    }
    // Nothing usable yet: land in the group that needs filling in.
    var needs = (cfg.serverUrl === "" || link.phase === "no-key") && cfg.sharedLinks.length === 0 ? "server"
      : !Model.hasSource(cfg) ? "sources" : ""
    forcedGroup = needs
    editingConnection = needs === "server"
    urlField.text = cfg.serverUrl
    keyField.text = ""
  }

  function close() {
    controller.hide()
    editingConnection = false
    forcedGroup = ""
  }

  function toggle() { opened ? close() : open() }

  function showGroup(key) { forcedGroup = ""; ui.setOpen(key) }
  function showShelf() { forcedGroup = ""; editingConnection = false; ui.setOpen("") }

  function editConnection() {
    urlField.text = cfg.serverUrl
    keyField.text = ""
    if (openGroup !== "server") forcedGroup = "server"
    editingConnection = true
    Qt.callLater(function() { urlField.forceActiveFocus() })
  }

  function connectNow() {
    if (!service) return
    service.connect(urlField.text, keyField.text)
    keyField.text = ""
    editingConnection = false
  }

  function addSharedLink() {
    var clean = Model.canonicalSharedLink(shareField.text)
    if (clean === "") { shareError.visible = true; return }
    shareError.visible = false
    var next = cfg.sharedLinks.slice()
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
    foreground: root.barIconColor
    tooltipText: root.service ? root.service.statusText : "Immich background"
    slotSize: Style.bar.statusSlot
    onPressed: function(b) {
      if (!root.service) { root.toggle(); return }
      if (b === Qt.MiddleButton) root.service.showNext()
      else if (b === Qt.RightButton) root.service.setPaused(!root.service.paused)
      else root.toggle()
    }
  }

  // Keeps the "next in N min" countdown honest while the panel is open.
  Timer {
    interval: 30000
    repeat: true
    running: root.opened && root.service !== null
    onTriggered: root.service.refreshClock()
  }

  // ---------------------------------------------------------------- kit

  component SectionTitle: PanelSectionHeader {
    foreground: root.foreground
    fontFamily: root.fontFamily
    font.letterSpacing: 1.1
    color: root.dim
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
    textFormat: Text.PlainText
    wrapMode: Text.WordWrap
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
  }

  // Primary action: bordered, body size.
  component Action: Button {
    bordered: true
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  // Secondary action: quiet caption-size text, used in section footers.
  component Quiet: Button {
    foreground: root.foreground
    fontFamily: root.fontFamily
    fontSize: Style.font.caption
    verticalPadding: Style.spacing.controlPaddingY
  }

  // Small icon button at the trailing edge of a row.
  component IconAction: PanelActionButton {
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  // Centred strip of quiet actions under a group's rows.
  component Footer: Item {
    default property alias content: strip.data
    width: parent ? parent.width : implicitWidth
    implicitHeight: strip.implicitHeight
    Row {
      id: strip
      anchors.horizontalCenter: parent.horizontalCenter
      spacing: Style.space(14)
    }
  }

  // The attention slot: something that needs the user, tinted urgent or
  // accent, with a leading glyph. Optional actions flow under the message.
  component Notice: BorderSurface {
    id: notice
    property string text: ""
    property string glyph: ""
    property bool urgentTone: true
    default property alias actions: noticeActions.data
    readonly property color tone: urgentTone ? root.urgent : Color.accent
    width: parent ? parent.width : implicitWidth
    implicitHeight: noticeRow.implicitHeight + Style.space(20)
    color: root.tint(tone, 0.10)
    borderSpec: Border.flat(root.tint(tone, 0.35), 1)
    radius: Style.cornerRadius

    Row {
      id: noticeRow
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.margins: Style.space(10)
      spacing: Style.space(10)
      Text {
        id: noticeGlyph
        visible: notice.glyph !== ""
        text: notice.glyph
        topPadding: 1
        color: notice.urgentTone ? root.urgent : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
      }
      Column {
        width: parent.width - (noticeGlyph.visible ? noticeGlyph.width + parent.spacing : 0)
        spacing: Style.space(8)
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          text: notice.text
          textFormat: Text.PlainText
          color: notice.urgentTone ? root.urgent : root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
        }
        Flow {
          id: noticeActions
          width: parent.width
          spacing: Style.space(8)
        }
      }
    }
  }

  // One row: glyph · title over detail · trailing icon actions. Rows that
  // do something on click get the hover fill; static rows stay flat.
  component InfoRow: CursorSurface {
    id: row
    property string glyph: ""
    property string title: ""
    property string detail: ""
    property bool danger: false
    property bool interactive: false
    default property alias trailing: trailingStrip.data
    signal clicked()

    width: parent ? parent.width : implicitWidth
    foreground: root.foreground
    hasCursor: interactive && rowMouse.containsMouse
    implicitHeight: rowBody.implicitHeight + Style.space(14)

    MouseArea {
      id: rowMouse
      anchors.fill: parent
      enabled: row.interactive
      hoverEnabled: row.interactive
      cursorShape: row.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: row.clicked()
    }

    Row {
      id: rowBody
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(8)
      anchors.rightMargin: Style.space(4)
      spacing: Style.space(10)

      Text {
        width: Style.space(18)
        anchors.verticalCenter: parent.verticalCenter
        text: row.glyph
        horizontalAlignment: Text.AlignHCenter
        color: row.danger ? root.urgent : root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
      }
      Column {
        width: parent.width - Style.space(18) - trailingStrip.width - parent.spacing * 2
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)
        Text {
          width: parent.width
          text: row.title
          textFormat: Text.PlainText
          elide: Text.ElideMiddle
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
        }
        Text {
          visible: row.detail !== ""
          width: parent.width
          text: row.detail
          textFormat: Text.PlainText
          elide: Text.ElideRight
          color: row.danger ? root.urgent : root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
      Row {
        id: trailingStrip
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(2)
      }
    }
  }

  // One photo on screen. The thumbnail carries the screen badge and the
  // place · date caption on a scrim — the same treatment the desktop overlay
  // uses, and photo-relative on purpose: white on black reads on any photo
  // whatever the theme. The file name and the icon actions sit under it.
  component ShowingCard: Column {
    id: card
    property var entry: ({})
    readonly property string place: entry.asset ? Model.placeOf(entry.asset) : ""
    readonly property string taken: entry.asset && root.service ? Model.formatTaken(entry.asset, root.service.formatDate) : ""
    spacing: Style.space(6)

    Rectangle {
      id: thumb
      width: card.width
      height: Math.round(card.width * 9 / 16)
      color: root.tint(root.foreground, 0.06)
      border.width: Style.normalBorderWidth
      border.color: Style.normalBorderColor
      radius: Style.cornerRadius
      clip: true

      Image {
        anchors.fill: parent
        anchors.margins: 1
        source: card.entry.path ? Util.fileUrl(card.entry.path) : ""
        sourceSize: Qt.size(1024, 576)
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        cache: false
      }

      Rectangle {
        visible: card.entry.screen !== ""
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.margins: Style.space(6)
        width: screenLabel.implicitWidth + Style.space(10)
        height: screenLabel.implicitHeight + Style.space(4)
        radius: Style.cornerRadius
        color: Qt.rgba(0, 0, 0, 0.55)
        Text {
          id: screenLabel
          anchors.centerIn: parent
          text: card.entry.screen || ""
          textFormat: Text.PlainText
          color: "white"
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      Rectangle {
        visible: captionLines.visible
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.margins: 1
        height: Style.space(56)
        gradient: Gradient {
          GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0) }
          GradientStop { position: 0.62; color: Qt.rgba(0, 0, 0, 0.52) }
          GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.80) }
        }
      }

      Column {
        id: captionLines
        visible: card.place !== "" || card.taken !== ""
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.leftMargin: Style.space(8)
        anchors.rightMargin: Style.space(8)
        anchors.bottomMargin: Style.space(7)
        spacing: Style.space(2)
        Text {
          visible: card.place !== ""
          width: parent.width
          text: card.place
          textFormat: Text.PlainText
          elide: Text.ElideRight
          color: "white"
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
        }
        Text {
          visible: card.taken !== ""
          width: parent.width
          text: card.taken
          textFormat: Text.PlainText
          elide: Text.ElideRight
          color: Qt.rgba(1, 1, 1, 0.75)
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }

    Row {
      width: card.width
      spacing: Style.space(6)
      Caption {
        width: parent.width - cardActions.width - parent.spacing
        anchors.verticalCenter: parent.verticalCenter
        text: card.entry.name || card.entry.caption || card.entry.id || ""
        elide: Text.ElideMiddle
        wrapMode: Text.NoWrap
      }
      Row {
        id: cardActions
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(2)
        IconAction { iconText: "\u{f03cc}"; tooltipText: "Open in Immich (o)"; enabled: card.entry.url !== ""; onClicked: root.service.openPhoto(card.entry.id) }
        IconAction { iconText: "\u{f018f}"; tooltipText: "Copy link"; enabled: card.entry.url !== ""; onClicked: root.service.copyPhotoLink(card.entry.id) }
        IconAction { iconText: "\u{f06d1}"; tooltipText: "Never show this photo again"; hoverColor: root.urgent; onClicked: root.service.excludePhoto(card.entry.id) }
      }
    }
  }

  // A settings group on the shelf: small-caps title, its values as tokens,
  // a chevron. Flagged — urgent tint and an alert glyph — while it needs
  // attention, so the shelf itself says what is wrong.
  component Tile: BorderSurface {
    id: tile
    property string title: ""
    property var chips: []
    property bool attention: false
    signal clicked()

    readonly property bool hot: tileMouse.containsMouse
    color: hot ? Style.hoverFillFor(root.foreground, Color.accent)
      : attention ? root.tint(root.urgent, 0.10) : Style.normalFillFor(root.foreground, Color.accent)
    borderSpec: attention && !hot ? Border.flat(root.tint(root.urgent, 0.35), 1)
      : Border.controlSpec(hot ? "hover-cursor" : "normal", root.foreground, Color.accent)
    radius: Style.cornerRadius
    implicitHeight: tileBody.implicitHeight + Style.space(16)

    Behavior on color { ColorAnimation { duration: 60 } }

    Column {
      id: tileBody
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      anchors.topMargin: Style.space(8)
      spacing: Style.space(4)

      Row {
        width: parent.width
        spacing: Style.space(6)
        Text {
          id: flag
          visible: tile.attention
          anchors.verticalCenter: parent.verticalCenter
          text: "\u{f0026}"
          color: root.urgent
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
        SectionTitle {
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, parent.width - chevron.width - parent.spacing - (flag.visible ? flag.width + parent.spacing : 0))
          text: tile.title.toUpperCase()
          color: tile.attention ? root.urgent : root.dim
          elide: Text.ElideRight
        }
        Text {
          id: chevron
          anchors.verticalCenter: parent.verticalCenter
          text: "\u{f0142}"
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      Flow {
        id: chipFlow
        width: parent.width
        spacing: Style.space(4)
        Repeater {
          model: tile.chips
          Rectangle {
            required property string modelData
            width: Math.min(chipText.implicitWidth + Style.space(12), chipFlow.width)
            height: chipText.implicitHeight + 4
            radius: Style.cornerRadius
            color: root.tint(root.foreground, 0.08)
            Text {
              id: chipText
              anchors.left: parent.left
              anchors.leftMargin: Style.space(6)
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - Style.space(12)
              text: modelData
              textFormat: Text.PlainText
              elide: Text.ElideRight
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }
        }
      }
    }

    MouseArea {
      id: tileMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: tile.clicked()
    }
  }

  // Two tiles side by side, both as tall as the taller one.
  component Pair: Row {
    width: parent ? parent.width : implicitWidth
    spacing: Style.space(8)
    readonly property real tileWidth: Math.floor((width - spacing) / 2)
    readonly property real tileHeight: Math.max(children[0].implicitHeight, children[1].implicitHeight)
  }

  // The way back from an open group: ‹ SETTINGS › GROUP, clickable as a row.
  component Crumb: CursorSurface {
    id: crumb
    property string title: ""
    width: parent ? parent.width : implicitWidth
    implicitHeight: Style.space(30)
    foreground: root.foreground
    hasCursor: crumbMouse.containsMouse

    MouseArea {
      id: crumbMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.showShelf()
    }

    Row {
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(8)
      spacing: Style.space(6)
      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: "\u{f0141}"
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }
      SectionTitle { anchors.verticalCenter: parent.verticalCenter; text: "SETTINGS" }
      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: "\u{f0142}"
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }
      SectionTitle { anchors.verticalCenter: parent.verticalCenter; text: crumb.title.toUpperCase(); color: root.foreground }
    }
  }

  // One group's controls; shown in place of the shelf while it is open.
  component Group: Column {
    property string key: ""
    visible: root.openGroup === key
    width: parent ? parent.width : implicitWidth
    spacing: Style.space(8)
    topPadding: Style.space(2)
    bottomPadding: Style.space(6)
  }

  // One line of the permission readout: state glyph, permission id, what
  // it unlocks (or what is lost without it).
  component PermissionRow: Row {
    property var row: ({})
    readonly property bool missing: row.state === "no"
    width: parent ? parent.width : implicitWidth
    spacing: Style.space(10)
    leftPadding: Style.space(8)
    Text {
      width: Style.space(18)
      horizontalAlignment: Text.AlignHCenter
      text: row.state === "yes" ? "\u{f012c}" : missing ? "\u{f0156}" : "\u{f02d6}"
      color: row.state === "yes" ? root.foreground : missing && row.required ? root.urgent : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Text {
      width: Style.space(112)
      text: row.id
      elide: Text.ElideRight
      color: missing ? (row.required ? root.urgent : root.dim) : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Caption {
      width: parent.width - Style.space(138) - parent.spacing * 2
      text: missing ? row.without : row.state === "unknown" ? row.feature + " — could not check" : row.feature
    }
  }

  // One line of the checklist under the connect form: permission id and
  // what it is for, in the order Immich's key dialog lists them.
  component KeyRow: Row {
    property var perm: ({})
    width: parent ? parent.width : implicitWidth
    spacing: Style.space(10)
    leftPadding: Style.space(28)
    Text {
      width: Style.space(112)
      text: perm.id
      elide: Text.ElideRight
      color: perm.required ? root.foreground : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Caption {
      width: parent.width - parent.leftPadding - Style.space(112) - parent.spacing
      text: perm.feature
    }
  }

  // ---------------------------------------------------------------- panel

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
        || lockDropdown.popupOpen || qualityDropdown.popupOpen || prefetchDropdown.popupOpen || captionDropdown.popupOpen
        || ratingDropdown.popupOpen
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (!root.service) return
        if (t === "n" || t === "N") root.service.showNext()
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
          spacing: Style.space(10)

          // ---- hero: glyph · title + version pill / status line · transport
          Item {
            id: hero
            width: parent.width
            implicitHeight: Math.max(heroGlyph.implicitHeight, heroLabels.implicitHeight, transport.implicitHeight)
            // The status line turns urgent when the link is the problem; a
            // panel that is merely not set up yet stays quiet.
            readonly property bool alarm: root.service && root.cfg.serverUrl !== "" && Link.serverAttention(root.link, root.cfg)

            Text {
              id: heroGlyph
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: "\uf03e"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
            }

            Column {
              id: heroLabels
              anchors.left: heroGlyph.right
              anchors.leftMargin: Style.space(14)
              anchors.right: transport.left
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Row {
                width: parent.width
                spacing: Style.space(8)
                Text {
                  id: heroTitle
                  anchors.verticalCenter: parent.verticalCenter
                  width: Math.min(implicitWidth, Math.max(0, parent.width - (versionPill.visible ? versionPill.implicitWidth + parent.spacing : 0)))
                  text: "Immich background"
                  textFormat: Text.PlainText
                  elide: Text.ElideRight
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.title
                  font.bold: true
                }
                Item { width: Math.max(0, parent.width - heroTitle.width - (versionPill.visible ? versionPill.implicitWidth : 0) - parent.spacing * 2); height: 1 }
                BorderSurface {
                  id: versionPill
                  visible: root.service && root.link.phase === "online"
                  anchors.verticalCenter: parent.verticalCenter
                  implicitWidth: versionText.implicitWidth + Style.space(10)
                  implicitHeight: versionText.implicitHeight + Style.space(4)
                  color: "transparent"
                  borderSpec: Border.controlSpec("normal", root.foreground, Color.accent)
                  radius: Style.cornerRadius
                  Text {
                    id: versionText
                    anchors.centerIn: parent
                    text: root.service ? "Immich " + root.service.serverVersion + (root.service.accountName ? " · " + root.service.accountName : "") : ""
                    textFormat: Text.PlainText
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: true
                  }
                }
              }

              Text {
                width: parent.width
                text: (root.serviceMissing ? "Service not loaded — enable the plugin" : root.service.statusText).toUpperCase()
                textFormat: Text.PlainText
                elide: Text.ElideRight
                color: hero.alarm ? root.urgent : root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                font.letterSpacing: 1.2
              }
            }

            Row {
              id: transport
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)
              IconAction {
                bordered: true
                enabled: root.ready
                iconText: root.service && root.service.paused ? "\u{f040a}" : "\u{f03e4}"
                tooltipText: root.service && root.service.paused ? "Resume rotation (p)" : "Pause rotation (p)"
                onClicked: root.service.setPaused(!root.service.paused)
              }
              IconAction {
                bordered: true
                enabled: root.ready
                iconText: "\u{f04ad}"
                tooltipText: "Next photo (n)"
                onClicked: root.service.showNext()
              }
            }
          }

          // ---- attention: one slot for whatever needs the user, above the fold
          Notice {
            visible: root.service && root.service.stockBackgroundEnabled
            urgentTone: false
            glyph: "\uf03e"
            text: "Omarchy's own background renderer is still enabled, so two things are drawing the desktop."
            Action { text: "Let Immich draw the background"; onClicked: root.service.takeOver() }
          }

          Notice {
            visible: root.service && root.link.detail !== "" && !root.editingConnection
            glyph: "\u{f0026}"
            text: root.link.detail
            Action { text: "Edit server or API key"; onClicked: root.editConnection() }
            Quiet {
              visible: root.service && root.service.hasApiKey && root.cfg.serverUrl !== ""
              text: "Check again"
              fontSize: Style.font.body
              onClicked: root.service.checkConnection()
            }
          }

          // A server outage sets both the link detail and lastError to the
          // same message; only say it once.
          Notice {
            visible: root.service && root.service.lastError !== "" && root.service.lastError !== root.link.detail
            glyph: "\u{f0026}"
            text: root.service ? root.service.lastError : ""
          }

          // ---- stage: what is on screen, one card per photo
          Flow {
            id: stage
            visible: list.length > 0
            width: parent.width
            spacing: Style.space(8)
            readonly property var list: root.service ? root.service.showing : []
            readonly property real cardWidth: list.length > 1 ? Math.floor((width - spacing) / 2) : width

            Repeater {
              model: stage.list
              ShowingCard { required property var modelData; entry: modelData; width: stage.cardWidth }
            }
          }

          PanelSeparator { foreground: root.foreground }

          // ---- shelf: the six groups, their values at a glance
          Column {
            visible: root.openGroup === ""
            width: parent.width
            spacing: Style.space(8)

            Pair {
              Tile {
                width: parent.tileWidth; height: parent.tileHeight
                title: root.groupTitles.server
                attention: root.service ? Link.serverAttention(root.link, root.cfg) : false
                chips: root.service ? Link.serverSummaryParts(root.link, root.cfg, root.service.permissions) : ["not configured"]
                onClicked: root.showGroup("server")
              }
              Tile {
                width: parent.tileWidth; height: parent.tileHeight
                title: root.groupTitles.sources
                attention: !Model.hasSource(root.cfg)
                chips: Model.sourceSummaryParts(root.cfg, root.service ? root.service.albums : [])
                onClicked: root.showGroup("sources")
              }
            }
            Pair {
              Tile {
                width: parent.tileWidth; height: parent.tileHeight
                title: root.groupTitles.filters
                chips: Model.filterSummaryParts(root.cfg)
                onClicked: root.showGroup("filters")
              }
              Tile {
                width: parent.tileWidth; height: parent.tileHeight
                title: root.groupTitles.rotation
                chips: Model.rotationSummaryParts(root.cfg)
                onClicked: root.showGroup("rotation")
              }
            }
            Pair {
              Tile {
                width: parent.tileWidth; height: parent.tileHeight
                title: root.groupTitles.display
                chips: Model.displaySummaryParts(root.cfg)
                onClicked: root.showGroup("display")
              }
              Tile {
                width: parent.tileWidth; height: parent.tileHeight
                title: root.groupTitles.downloads
                chips: Model.downloadSummaryParts(root.cfg)
                onClicked: root.showGroup("downloads")
              }
            }
          }

          // ---- one open group takes the shelf's place
          Crumb {
            visible: root.openGroup !== ""
            title: root.groupTitles[root.openGroup] || ""
          }

          Group {
            key: "server"

            InfoRow {
              visible: !root.editingConnection
              glyph: "\u{f048b}"
              title: root.cfg.serverUrl !== "" ? root.host(root.cfg.serverUrl) : "No server configured"
              detail: !root.service ? ""
                : root.link.detail !== "" ? root.link.detail
                : root.cfg.serverUrl === "" ? "Add your Immich server and an API key"
                : root.service.hasApiKey ? (root.link.phase === "online" ? "connected · API key in the keyring" : "API key in the keyring")
                : "No API key stored"
              danger: root.link.detail !== ""
              interactive: true
              onClicked: root.editConnection()
              IconAction {
                iconText: "\u{f03eb}"
                tooltipText: "Edit server or API key"
                onClicked: root.editConnection()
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

              Caption { text: "Create the key in Immich under Account settings → API keys and tick:" }

              // The permissions as a checklist to tick off in Immich's key
              // dialog, required first.
              Column {
                width: parent.width
                spacing: Style.space(4)
                SectionTitle { text: "REQUIRED"; leftPadding: Style.space(8) }
                Repeater {
                  model: Model.PERMISSIONS.filter(function(p) { return p.required })
                  KeyRow { required property var modelData; perm: modelData }
                }
                Item { width: 1; height: Style.space(4) }
                SectionTitle { text: "OPTIONAL"; leftPadding: Style.space(8) }
                Repeater {
                  model: Model.PERMISSIONS.filter(function(p) { return !p.required })
                  KeyRow { required property var modelData; perm: modelData }
                }
              }

              Row {
                spacing: Style.space(8)
                Action { text: "Connect"; enabled: urlField.text.trim() !== ""; onClicked: root.connectNow() }
                Quiet { text: "Cancel"; fontSize: Style.font.body; onClicked: root.editingConnection = false }
                Quiet {
                  visible: root.service && root.service.hasApiKey
                  text: "Forget key"
                  fontSize: Style.font.body
                  foreground: root.urgent
                  onClicked: { root.service.forgetKey(); root.editingConnection = false }
                }
              }
            }

            Caption {
              visible: !root.editingConnection && root.plainHttp
              text: "Plain http: the API key and your photos travel unencrypted to this server. Use https unless it is on your own machine."
              color: root.urgent
            }

            // ---- what the stored key can do
            Column {
              visible: !root.editingConnection && root.service && root.service.permissions !== null
              width: parent.width
              spacing: Style.space(4)
              Repeater {
                model: Model.permissionRows(root.service ? root.service.permissions : null)
                PermissionRow { required property var modelData; row: modelData }
              }
            }

            Footer {
              visible: !root.editingConnection
              Quiet {
                text: root.service && root.service.permissionsChecking ? "Checking…"
                  : root.service && root.service.permissions ? "Re-check permissions" : "Check permissions"
                tooltipText: "Shows which features this API key can use"
                enabled: root.hasServer && root.service && !root.service.permissionsChecking
                onClicked: root.service.checkPermissions()
              }
              Text {
                visible: root.service && root.service.permissions !== null
                anchors.verticalCenter: parent.verticalCenter
                text: root.service && root.service.permissions ? Model.permissionSummary(root.service.permissions) : ""
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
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

          Group {
            key: "sources"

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

            Footer {
              Quiet {
                text: root.service && root.service.albumsLoaded ? "Reload albums" : "Load albums"
                enabled: root.hasServer
                onClicked: root.service.loadAlbums()
              }
              Text {
                visible: root.cfg.albumIds.length > 0
                anchors.verticalCenter: parent.verticalCenter
                text: root.cfg.albumIds.length + (root.cfg.albumIds.length === 1 ? " album" : " albums") + " selected"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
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
              InfoRow {
                required property string modelData
                readonly property var parsed: Model.parseSharedLink(modelData)
                glyph: "\u{f0337}"
                title: parsed ? root.host(parsed.url) : modelData
                detail: parsed ? "share/" + Model.maskKey(parsed.key) + " · no key needed" : ""
                IconAction {
                  iconText: "\u{f0156}"
                  tooltipText: "Remove this shared link"
                  hoverColor: root.urgent
                  onClicked: root.removeSharedLink(modelData)
                }
              }
            }
          }

          Group {
            key: "filters"

            Caption { text: "Filters narrow every source. With no source ticked they apply to your whole library." }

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

            Footer {
              visible: root.service && root.service.excludedCount > 0
              Text {
                anchors.verticalCenter: parent.verticalCenter
                text: root.service ? root.service.excludedCount + " photo" + (root.service.excludedCount === 1 ? "" : "s") + " marked never show again" : ""
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
              Quiet { text: "Clear"; onClicked: root.service.clearExcluded() }
            }
          }

          Group {
            key: "rotation"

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

          Group {
            key: "display"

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
            Choice {
              id: captionDropdown
              label: "Photo details on the background"
              value: root.cfg.captionOverlay
              options: Model.CAPTION_POSITIONS
              onChanged: function(v) { root.save({ captionOverlay: v }) }
            }
            Caption {
              visible: root.cfg.captionOverlay !== "off"
              text: "Where and when it was taken, the file name and the album, in a corner of the desktop."
            }
            Setting {
              label: "Notify on change"
              description: "A short notification with where and when the photo was taken"
              checked: root.cfg.notifyOnChange
              onClicked: root.save({ notifyOnChange: !root.cfg.notifyOnChange })
            }
          }

          Group {
            key: "downloads"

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

          // ---- footer
          PanelSeparator { foreground: root.foreground }

          Footer {
            Quiet {
              text: "Re-index"
              enabled: root.ready && !root.service.busy
              tooltipText: "Rebuild the list of photos from the sources and filters"
              onClicked: root.service.refreshPool(true)
            }
            Quiet {
              text: "Hand the background back to Omarchy…"
              foreground: root.dim
              tooltipText: "Re-enables Omarchy's renderer and disables this plugin. Settings are kept."
              onClicked: { root.close(); root.service.handBack() }
            }
          }

          Caption {
            horizontalAlignment: Text.AlignHCenter
            text: "Double-click the desktop for the next photo · right double-click for the theme switcher\nn next · p pause · o open in Immich"
          }
        }
      }
    }
  }
}
