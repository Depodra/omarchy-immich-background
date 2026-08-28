import QtQuick
import qs.Commons

// One photo filling a screen. In "crop" mode it is a single
// PreserveAspectCrop image. In "fit" mode the whole photo is shown and the
// letterbox is filled with a soft backdrop made from a tiny (32 px) decode
// of the same file scaled up — the cheap way to get a blur without a shader.
Item {
  id: root

  property string path: ""
  property size decodeSize: Qt.size(1, 1)
  property string fillMode: "crop"
  property bool kenBurns: false

  readonly property bool fit: fillMode === "fit"
  readonly property int status: main.status
  readonly property bool ready: path !== "" && main.status === Image.Ready

  Image {
    id: backdrop
    anchors.fill: parent
    visible: root.fit && root.path !== ""
    source: visible ? Util.fileUrl(root.path) : ""
    sourceSize: Qt.size(32, 18)
    fillMode: Image.PreserveAspectCrop
    asynchronous: true
    cache: false
    smooth: true
    opacity: 0.85
  }

  Image {
    id: main
    anchors.fill: parent
    source: root.path !== "" ? Util.fileUrl(root.path) : ""
    sourceSize: root.decodeSize
    fillMode: root.fit ? Image.PreserveAspectFit : Image.PreserveAspectCrop
    asynchronous: true
    cache: false
    smooth: true
    transformOrigin: Item.Center

    // Ken Burns: a slow breathe between 1.0 and 1.06, direction alternating.
    // Only ever runs while the service says the machine is on mains power.
    SequentialAnimation on scale {
      running: root.kenBurns && root.ready
      loops: Animation.Infinite
      NumberAnimation { from: 1.0; to: 1.06; duration: 45000; easing.type: Easing.InOutSine }
      NumberAnimation { from: 1.06; to: 1.0; duration: 45000; easing.type: Easing.InOutSine }
      onRunningChanged: if (!running) main.scale = 1.0
    }
  }
}
