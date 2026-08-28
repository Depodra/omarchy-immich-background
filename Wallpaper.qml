import QtQuick
import Quickshell
import Quickshell.Wayland
import qs.Commons

// One background surface per screen. The service tells it what to show and
// how; the surface owns the two-image crossover so a change on a slow
// screen never blocks a fast one.
//
// Power notes: every transition is a plain property animation on opacity,
// position, scale, or a clip width — no shader effects, no offscreen layers.
// Decoding is capped at the screen's pixel size via sourceSize so a 24 MP
// original never becomes a 24 MP texture, and the outgoing image is released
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

  property string shown: ""
  property string pending: ""
  property string kind: "fade"
  property int durationMs: 800
  property real progress: 1
  property bool settling: false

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

  Image {
    id: base
    anchors.fill: parent
    source: win.shown !== "" ? Util.fileUrl(win.shown) : ""
    sourceSize: win.decodeSize
    fillMode: Image.PreserveAspectCrop
    asynchronous: true
    cache: false
    smooth: true
    onStatusChanged: {
      if (status === Image.Ready && win.settling) {
        win.settling = false
        win.pending = ""
      } else if (status === Image.Error) {
        win.settling = false
        win.pending = ""
        if (win.service && typeof win.service.reportImageError === "function")
          win.service.reportImageError(win.shown)
      }
    }
  }

  // The incoming image lives in a clipper so the wipe is a width animation
  // rather than a mask shader.
  Item {
    id: clipper
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    clip: win.kind === "wipe" && win.progress < 1
    width: win.kind === "wipe" ? parent.width * win.progress : parent.width
    visible: win.pending !== "" && incoming.status === Image.Ready

    Image {
      id: incoming
      width: win.width
      height: win.height
      source: win.pending !== "" ? Util.fileUrl(win.pending) : ""
      sourceSize: win.decodeSize
      fillMode: Image.PreserveAspectCrop
      asynchronous: true
      cache: false
      smooth: true
      opacity: (win.kind === "fade" || win.kind === "zoom") ? win.progress : 1
      x: win.kind === "slide" ? (1 - win.progress) * win.width : 0
      scale: win.kind === "zoom" ? 1.12 - 0.12 * win.progress : 1
      transformOrigin: Item.Center
      onStatusChanged: {
        if (win.pending === "") return
        if (status === Image.Ready && !win.settling && !anim.running && win.progress < 1) anim.restart()
        else if (status === Image.Error) {
          var failed = win.pending
          win.pending = ""
          win.progress = 1
          if (win.service && typeof win.service.reportImageError === "function")
            win.service.reportImageError(failed)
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
