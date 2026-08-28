import QtQuick
import "Model.js" as Model

// Panel layout state: which collapsible sections the user left open. It
// lives in ui.json, apart from settings.json, so a click on a section
// header never rewrites settings or re-runs the service's applySettings.
// The file goes through the service's checked reader and writer like every
// other state file; without the service nothing is persisted.
Item {
  id: root

  property var service: null
  property var openSections: []

  onServiceChanged: load()

  function load() {
    if (!service) return
    service.readStateFile(service.uiPath, Model.LIMITS.uiBytes, "ui.json", function(parsed) {
      root.openSections = Model.stringList(parsed ? parsed.openSections : [], 64, 64)
    })
  }

  function isOpen(key) { return openSections.indexOf(key) !== -1 }

  function setOpen(key, open) {
    var next = openSections.filter(function(k) { return k !== key })
    if (open) next.push(key)
    openSections = next
    if (service) service.writeStateFile(service.uiPath, Model.LIMITS.uiBytes, "ui.json", { openSections: next })
  }
}
