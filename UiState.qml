import QtQuick
import Quickshell
import Quickshell.Io
import "Model.js" as Model

// Panel layout state: which collapsible sections the user left open. It
// lives in ui.json, apart from settings.json, so a click on a section
// header never rewrites settings or re-runs the service's applySettings.
Item {
  id: root

  readonly property string stateDir: Quickshell.env("HOME") + "/.local/state/immich-background"
  readonly property string path: stateDir + "/ui.json"
  property var openSections: []

  FileView {
    id: file
    path: root.path
    printErrors: false
    onLoaded: {
      var parsed = Model.parseJson(text()) || {}
      root.openSections = Model.stringList(parsed.openSections)
    }
    // No ui.json yet: carry over what an older version kept in settings.json.
    onLoadFailed: legacy.reload()
  }

  FileView {
    id: legacy
    path: root.stateDir + "/settings.json"
    printErrors: false
    onLoaded: {
      var parsed = Model.parseJson(text()) || {}
      root.openSections = Model.stringList(parsed.openSections)
    }
  }

  function isOpen(key) { return openSections.indexOf(key) !== -1 }

  function setOpen(key, open) {
    var next = openSections.filter(function(k) { return k !== key })
    if (open) next.push(key)
    openSections = next
    file.setText(JSON.stringify({ openSections: next }) + "\n")
  }
}
