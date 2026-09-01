import QtQuick
import "Model.js" as Model

// Panel layout state: which settings group the user left open, if any. It
// lives in ui.json, apart from settings.json, so opening a group never
// rewrites settings or re-runs the service's applySettings. The file goes
// through the service's checked reader and writer like every other state
// file; without the service nothing is persisted.
//
// One group at a time: on the shelf layout an open group replaces the
// tiles, so there is nothing to remember beyond its key. Older files carry
// an `openSections` list from the collapsible layout; its first entry is
// taken so an upgrade lands where the user was.
Item {
  id: root

  property var service: null
  property string openSection: ""

  onServiceChanged: load()

  function load() {
    if (!service) return
    service.readStateFile(service.uiPath, Model.LIMITS.uiBytes, "ui.json", function(parsed) {
      var one = parsed && typeof parsed.openSection === "string" ? [parsed.openSection]
        : parsed ? parsed.openSections : []
      root.openSection = Model.stringList(one, 1, 64)[0] || ""
    })
  }

  function isOpen(key) { return openSection === key }

  // key: the group to open, or "" for the shelf.
  function setOpen(key) {
    var next = Model.stringList([key], 1, 64)[0] || ""
    openSection = next
    if (service) service.writeStateFile(service.uiPath, Model.LIMITS.uiBytes, "ui.json", { openSection: next })
  }
}
