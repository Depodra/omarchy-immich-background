import QtQuick
import Quickshell
import Quickshell.Wayland
import qs.Commons

// One background surface per screen. The service tells it what to show and
// how; the surface owns the two-photo crossover so a change on a slow
// screen never blocks a fast one.
//
// Power notes: every transition is a plain property animation on opacity,
// position, scale, or a clip width — no shader effects, no offscreen layers.
// Decoding is capped at the screen's pixel size via sourceSize so a 24 MP
// original never becomes a 24 MP texture, and the outgoing photo is released
// as soon as the incoming one is fully on screen.
PanelWindow {
  id: win

  required property var modelData
  property var service: null

  screen: modelData
  color: "black"
  anchors { top: true; bottom: true; left: true; right: true }
  exclusionMode: ExclusionMode.Ignore
  WlrLayershell.namespace: "omarchy-background"
  WlrLayershell.layer: WlrLayer.Background
  WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
  // Omarchy keeps render updates on for the background layer: parked
  // surfaces have been seen to drop their buffer and go black.
  updatesEnabled: true

  readonly property string screenName: screen ? String(screen.name) : ""
  property string shown: ""
  property string pending: ""
  property string kind: "fade"
  property int durationMs: 800
  property real progress: 1
  property bool settling: false

  readonly property string fillMode: service ? service.settings.fillMode : "crop"
  readonly property bool kenBurns: service ? service.kenBurnsActive : false
  readonly property real dpr: screen && screen.devicePixelRatio ? screen.devicePixelRatio : 1
  readonly property size decodeSize: Qt.size(Math.max(1, Math.ceil(width * dpr)), Math.max(1, Math.ceil(height * dpr)))

  function show(path, transitionKind, ms) {
    path = String(path || "")
    if (path === "") return
    if (pending !== "") {
      if (path === pending) return
      finishNow()
    }
    if (path === shown) return
    if (shown === "" || transitionKind === "none" || ms <= 0) {
      anim.stop()
      progress = 1
      shown = path
      return
    }
    kind = transitionKind
    durationMs = ms
    progress = 0
    pending = path
  }

  function finishNow() {
    anim.stop()
    progress = 1
    if (pending === "") return
    settling = true
    shown = pending
  }

  function failed(path) {
    if (service && typeof service.reportImageError === "function") service.reportImageError(path, screenName)
  }

  NumberAnimation {
    id: anim
    target: win
    property: "progress"
    from: 0
    to: 1
    duration: win.durationMs
    easing.type: Easing.InOutCubic
    onFinished: win.finishNow()
  }

  Photo {
    id: base
    anchors.fill: parent
    path: win.shown
    decodeSize: win.decodeSize
    fillMode: win.fillMode
    kenBurns: win.kenBurns && win.pending === ""
    onStatusChanged: {
      if (status === Image.Ready && win.settling) {
        win.settling = false
        win.pending = ""
      } else if (status === Image.Error) {
        win.settling = false
        win.pending = ""
        win.failed(win.shown)
      }
    }
  }

  // The incoming photo lives in a clipper so the wipe is a width animation
  // rather than a mask shader.
  Item {
    id: clipper
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    clip: win.kind === "wipe" && win.progress < 1
    width: win.kind === "wipe" ? parent.width * win.progress : parent.width
    visible: win.pending !== "" && incoming.ready

    Photo {
      id: incoming
      width: win.width
      height: win.height
      path: win.pending
      decodeSize: win.decodeSize
      fillMode: win.fillMode
      opacity: (win.kind === "fade" || win.kind === "zoom") ? win.progress : 1
      x: win.kind === "slide" ? (1 - win.progress) * win.width : 0
      scale: win.kind === "zoom" ? 1.12 - 0.12 * win.progress : 1
      transformOrigin: Item.Center
      onStatusChanged: {
        if (win.pending === "") return
        if (status === Image.Ready && !win.settling && !anim.running && win.progress < 1) anim.restart()
        else if (status === Image.Error) {
          var failedPath = win.pending
          win.pending = ""
          win.progress = 1
          win.failed(failedPath)
        }
      }
    }
  }

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
    onDoubleClicked: function(mouse) {
      if (!win.service) return
      if (mouse.button === Qt.RightButton) win.service.openThemeSwitcher()
      else if (mouse.button === Qt.MiddleButton) win.service.openOmarchySwitcher()
      else win.service.showNext()
      mouse.accepted = true
    }
  }
}
