import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland

// The state the overview is in, and the two ways it gets there.
//
// `t` is the whole animation: 0 is the desktop as it is, 1 is the overview
// fully open, and every thumbnail's position, size and opacity is a blend of
// the two at `t`. A keypress animates it; a trackpad swipe *sets* it, frame by
// frame, which is why the gesture feels attached to your fingers rather than
// like a button that plays a video.
//
// Hyprland drives the gesture end: app/gesture.lua registers a three-finger
// gesture whose update callback emits a fraction on the event socket, which
// arrives here as a custom event. No compositor plugin, no daemon, nothing to
// rebuild when Hyprland updates.
Item {
  id: service

  property var shell: null
  property var manifest: null

  // 0 = closed, 1 = open. Anything between is a swipe in progress.
  property real t: 0
  // Not "visible": Item declares that FINAL, and shadowing it stops the whole
  // plugin loading with "Cannot override FINAL property".
  readonly property bool showing: t > 0.001
  // True once the user has committed: clicks land, keys are grabbed.
  readonly property bool open: t > 0.999

  // Which monitor the overview belongs to — the one the pointer was on.
  property string monitorName: ""

  // Which gesture currently owns `t`: "", "up", "down", "allup" or "alldown".
  property string scrub: ""
  // Three fingers shows this workspace; four shows every window there is.
  property bool everything: false
  // Where `t` was when the fingers landed, so a gesture continues from what is
  // on screen instead of snapping to an end first.
  property real scrubFrom: 0

  // True while the thumbnails are travelling, by hand or on their own. Anything
  // that can wait until they stop should: work done in between is a hitch.
  readonly property bool moving: opener.running || service.scrub !== ""
  // On the way out for good, as opposed to being dragged about by a swipe.
  property bool closing: false

  readonly property int fingers: 3

  // "Get ready" — raised before `t` leaves zero, so the overlay can take its
  // snapshot of the windows on a frame where nothing is moving yet.
  signal arming()

  // ---------------------------------------------------------------- opening

  function aim() {
    service.monitorName = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.name : ""
  }

  // Ask the compositor what is really there. Quickshell's model is filled from
  // events, and a window that opened while nothing was watching has no
  // geometry and the wrong workspace — which is an empty overview.
  function refreshModels() {
    Hyprland.refreshMonitors()
    Hyprland.refreshWorkspaces()
    Hyprland.refreshToplevels()
  }

  // Workspaces were given new numbers, so a snapshot of them is out of date.
  signal renumbered()

  // Close the gaps in the numbering, so the desktops always read 1, 2, 3.
  // Hyprland drops an empty workspace and leaves the rest as they were. These
  // are the real ids, so the bar and the number keys agree with the strip.
  //
  // One chunk of Lua, so nothing can change between looking and renumbering.
  // Omarchy gives each monitor a block of ten, and each block is closed up on
  // its own. While workspaces from an unplugged monitor are lodging here,
  // Omarchy remembers them by number, so nothing is touched.
  readonly property string tidyLua: `function()
    local state = os.getenv("XDG_STATE_HOME")
    if not state or state == "" then state = os.getenv("HOME") .. "/.local/state" end
    local lodgers = io.open(state .. "/omarchy/monitors/workspaces-merged", "r")
    if lodgers then
      local text = lodgers:read("a")
      lodgers:close()
      if text:match("%S") then return end
    end
    local ids = {}
    for _, w in ipairs(hl.get_workspaces()) do
      if not w.special and w.id and w.id > 0 then ids[#ids + 1] = w.id end
    end
    table.sort(ids)
    local used = {}
    for _, id in ipairs(ids) do
      local block = (id - 1) // 10
      used[block] = (used[block] or 0) + 1
      local want = block * 10 + used[block]
      if want ~= id then
        hl.dispatch(hl.dsp.workspace.change_id({ workspace = tostring(id), id = want }))
      end
    end
  end`

  function tidy() { Hyprland.dispatch(service.tidyLua) }

  // Put the overview on screen while it still looks exactly like the desktop.
  // Its first frame is the slow one, and taken mid-flight it is a visible jump.
  function warm() { if (service.t < 0.0011) service.t = 0.0011 }

  function show() {
    service.aim()
    service.tidy()
    service.arming()
    service.closing = false
    service.warm()
    service.refreshModels()
    // Let the answers arrive before the thumbnails start flying, or they fly
    // from nowhere, and let the surface draw its first frame. Short enough to
    // be invisible, long enough for both; the gesture skips it because at the start of a swipe the
    // thumbnails are still sitting exactly on top of their windows.
    settle.restart()
  }

  Timer {
    id: settle
    interval: 120
    onTriggered: service.glideTo(true, 0)
  }

  function hide() {
    settle.stop()
    service.scrub = ""
    service.glideTo(false, 0)
  }

  function toggle() { service.t > 0.5 ? service.hide() : service.show() }

  // Animate the rest of the way, carrying whatever speed the fingers had. A
  // swipe let go at the halfway mark takes its time; one thrown is already
  // moving, so finishing it slowly would feel like the desktop caught it.
  function glideTo(wantOpen, speed) {
    const target = wantOpen ? 1 : 0
    service.closing = !wantOpen
    const remaining = Math.abs(target - service.t)
    const haste = 1 + Math.min(3, Math.max(0, speed || 0))
    opener.to = target
    opener.duration = Math.max(90, Math.round(260 * remaining / haste))
    opener.restart()
  }

  NumberAnimation {
    id: opener
    target: service
    property: "t"
    duration: 240
    easing.type: Easing.OutCubic
  }

  // ---------------------------------------------------------------- the swipe

  readonly property string gestureFile: {
    const url = Qt.resolvedUrl("../app/gesture.lua").toString()
    return url.startsWith("file://") ? url.slice(7) : url
  }

  Process { id: lua }

  // The desktop's own wallpaper, which the overview sits on and every workspace
  // tile is a small picture of. Omarchy keeps it behind a symlink that moves
  // when the theme or the wallpaper changes, so resolve it rather than remember
  // it: at startup, and whenever the link moves, so the new picture is already
  // known by the time the overview opens.
  property string wallpaper: ""

  // Resolved in QML rather than by a shell, and `readlink` by absolute path:
  // a plugin runs unsandboxed, so it should not be spawning shells to expand a
  // variable it can read itself.
  readonly property string backgroundLink: {
    const state = String(Quickshell.env("XDG_STATE_HOME") || "")
    const home = String(Quickshell.env("HOME") || "")
    const base = state !== "" ? state : (home !== "" ? home + "/.local/state" : "")
    return base === "" ? "" : base + "/omarchy/current/background"
  }

  Process {
    id: findWallpaper
    command: ["/usr/bin/readlink", "-f", service.backgroundLink]
    stdout: StdioCollector {
      onStreamFinished: {
        const path = text.trim()
        // Only ever a path the compositor's own theme points at, and only used
        // as an image source.
        if (path.startsWith("/")) service.wallpaper = path
      }
    }
    onExited: {
      if (!service.wallpaperStale) return
      service.wallpaperStale = false
      Qt.callLater(service.findTheWallpaper)
    }
  }

  // The link moved while it was being read, so what came back may be the old
  // wallpaper: read it once more.
  property bool wallpaperStale: false

  function findTheWallpaper() {
    if (service.backgroundLink === "") return
    if (findWallpaper.running) {
      service.wallpaperStale = true
      return
    }
    findWallpaper.running = true
  }

  // The folder is watched rather than the link, because changing the wallpaper
  // replaces the link with a new one. Omarchy depends on inotifywait itself.
  Process {
    id: watchWallpaper
    running: service.backgroundLink !== ""
    command: ["/usr/bin/inotifywait", "-q", "-m", "-e", "create,moved_to", "--format", "%f",
              service.backgroundLink.slice(0, service.backgroundLink.lastIndexOf("/"))]
    stdout: SplitParser {
      onRead: function (name) { if (name === "background") service.findTheWallpaper() }
    }
    onExited: rewatch.restart()
  }

  Timer {
    id: rewatch
    interval: 5000
    onTriggered: {
      watchWallpaper.running = true
      service.findTheWallpaper()
    }
  }

  onShowingChanged: {
    if (service.showing) return
    service.closing = false
    service.findTheWallpaper()
    // Reset once it is fully away, not while it is still closing, or the
    // spread rearranges itself on the way out.
    service.everything = false
  }

  function registerGesture() {
    const path = service.gestureFile.replace(/\\/g, "\\\\").replace(/"/g, '\\"')
    lua.command = ["/usr/bin/hyprctl", "eval", 'dofile("' + path + '")']
    lua.running = true
  }

  // At login the registration can be lost: the compositor is still loading its
  // plugins and config while the shell starts, and a reload that lands before
  // we are listening takes the gestures with it unannounced. So look again a
  // few times, and register only if they are missing.
  function ensureGesture() {
    if (lua.running) return
    const path = service.gestureFile.replace(/\\/g, "\\\\").replace(/"/g, '\\"')
    lua.command = ["/usr/bin/hyprctl", "eval",
      'if not _G.__skydeck_registered then dofile("' + path + '") end']
    lua.running = true
  }

  Timer {
    id: recheck
    property int left: 10
    interval: 3000
    repeat: true
    running: left > 0
    onTriggered: {
      left--
      service.ensureGesture()
    }
  }

  // A swipe shorter than this cannot open the overview however fast it was:
  // a flick has to be deliberate, not a brush against the pad.
  readonly property real flickFloor: 0.08
  // Travel per millisecond, as the Lua half measures it.
  readonly property real flickSpeed: 2.0

  /** Was that swipe thrown rather than dragged? */
  function flicked(fraction, speed) {
    return speed >= service.flickSpeed && fraction >= service.flickFloor
  }

  // What the Lua half sends, one fraction at a time.
  function onGesture(data) {
    const cut = data.indexOf(":")
    const what = cut < 0 ? data : data.slice(0, cut)
    const rest = cut < 0 ? "" : data.slice(cut + 1)
    const parts = rest.split(":")
    const value = Math.max(0, Math.min(1, parseFloat(parts[0]) || 0))
    const speed = parseFloat(parts[1]) || 0
    const cancelled = parts[2] === "1"

    if (what === "shape") {
      // Only ever sent when the Lua half could not find the movement in what
      // Hyprland gave it, which means this plugin needs updating.
      console.warn("skydeck: cannot read the swipe — Hyprland's gesture payload is now " + rest)
      return
    }

    // "allup-move" is the four-finger version of "up-move", and so on.
    const dash = what.lastIndexOf("-")
    if (dash < 0) return
    const who = what.slice(0, dash)
    const phase = what.slice(dash + 1)
    const opening = who === "up" || who === "allup"
    const wantsEverything = who === "allup" || who === "alldown"

    switch (phase) {
    case "begin":
      if (opening) {
        if (service.t > 0.999) return
        service.everything = wantsEverything
        service.aim()
        service.tidy()
        service.arming()
        service.warm()
      } else {
        // Swiping down puts the overview away from anywhere it is visible,
        // including halfway through opening. On the bare desktop the gesture
        // belongs to whoever else wants it.
        if (service.t < 0.05) return
      }
      settle.stop()
      opener.stop()
      service.scrubFrom = service.t
      service.scrub = who
      service.closing = false
      break

    case "move":
      if (service.scrub !== who) return
      service.t = opening
        ? service.scrubFrom + (1 - service.scrubFrom) * value
        : service.scrubFrom * (1 - value)
      break

    case "end":
      if (service.scrub !== who) return
      service.scrub = ""
      // Judged on where it ended up, not on the swipe alone, so a gesture that
      // carried on from a half-open overview is measured from what you saw.
      if (cancelled) service.glideTo(service.t > 0.5, 0)
      else if (opening) service.glideTo(service.t > 0.5 || service.flicked(value, speed), speed)
      else service.glideTo(!(service.t < 0.5 || service.flicked(value, speed)), speed)
      break

    default:
      return
    }

    watchdog.restart()
  }

  // A gesture that stops sending without a lift — a reload mid-swipe, a
  // compositor restart — must not strand the overview at 40%. Hyprland does
  // report the lift, so this is a net and nothing more: at 450ms it was firing
  // during ordinary pauses and snapping the animation out from under the hand.
  Timer {
    id: watchdog
    interval: 1400
    onTriggered: {
      if (service.scrub === "") return
      const wasMostlyOpen = service.t > 0.5
      service.scrub = ""
      service.glideTo(wasMostlyOpen, 0)
    }
  }

  // ---------------------------------------------------------------- listening

  // Events that change what the overview would show. Refreshing on these keeps
  // the model warm, so opening never has to wait for the compositor to answer.
  readonly property var stirring: [
    "openwindow", "closewindow", "movewindow", "movewindowv2",
    "workspace", "workspacev2", "createworkspace", "createworkspacev2",
    "destroyworkspace", "destroyworkspacev2", "fullscreen",
    "changefloatingmode", "focusedmon", "monitoraddedv2", "monitorremoved",
  ]

  Connections {
    target: Hyprland

    function onRawEvent(event) {
      const name = event.name || ""

      if (name === "configreloaded") {
        // A reload drops runtime gestures the same way it drops runtime binds.
        rearm.restart()
        return
      }

      // hl.dsp.event("skydeck,…") arrives as custom>>skydeck,…
      const data = event.data || ""
      if (name === "skydeck") {
        service.onGesture(data)
        return
      }
      if (name === "custom" && data.startsWith("skydeck,")) {
        service.onGesture(data.slice("skydeck,".length))
        return
      }

      if (name === "changeworkspaceid") {
        service.refreshModels()
        service.renumbered()
        return
      }
      if (name === "destroyworkspacev2" && service.showing) service.tidy()

      if (service.stirring.indexOf(name) >= 0) freshen.restart()
    }
  }

  Timer {
    id: freshen
    interval: 180
    // Not while the thumbnails are moving; ask again once they have landed.
    onTriggered: service.moving ? freshen.restart() : service.refreshModels()
  }

  Timer {
    id: rearm
    interval: 600
    onTriggered: service.registerGesture()
  }

  Component.onCompleted: {
    service.registerGesture()
    service.findTheWallpaper()
  }
}
