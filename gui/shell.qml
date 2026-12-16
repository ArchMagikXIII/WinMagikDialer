// Quickshell frontend for voipdialer.
//
//   voipdialer gui                 # normal way in (after ./install.sh)
//   qs -p gui                      # from the repository
//   qs -c voipdialer               # installed quickshell config
//
// The panel is a thin client: it runs `voipdialer ipc` and exchanges one JSON
// object per line over stdin/stdout, so all SIP, audio and recording work stays
// in the Zig binary. Set VOIPDIALER_BIN to point at a different build.
import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Wayland

ShellRoot {
  id: root

  readonly property color bg: "#ee1e1e2e"
  readonly property color surface: "#313244"
  readonly property color surfaceHover: "#45475a"
  readonly property color inset: "#1a1a2e"
  readonly property color text: "#cdd6f4"
  readonly property color subtext: "#a6adc8"
  readonly property color accent: "#89b4fa"
  readonly property color green: "#a6e3a1"
  readonly property color red: "#f38ba8"

  // Replaced with the install prefix by install.sh; until then, and for
  // `qs -p gui`, fall back to the usual location or $VOIPDIALER_BIN. The
  // placeholder is detected by its leading '@' so sed can rewrite every
  // occurrence without breaking this check.
  readonly property string packagedBin: "@BIN@"
  readonly property string binPath: {
    var override = Quickshell.env("VOIPDIALER_BIN")
    if (override && override.length > 0) return override
    if (packagedBin.charAt(0) === "@")
      return (Quickshell.env("HOME") || "") + "/.local/bin/voipdialer"
    return packagedBin
  }

  // The keypad, shared by the Grid's Repeater and the layout report.
  readonly property var padKeys: ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]

  // Dialer state, mirrored from `state` lines.
  property bool registered: false
  property string callState: "idle"
  property string peer: ""
  property int duration: 0
  property bool muted: false
  property bool held: false
  property bool recording: false
  property int unread: 0
  property bool incoming: false
  property bool waiting: false
  property string caller: ""
  // Peer of the call on hold behind the active one (call waiting), and the
  // number typed into the transfer field.
  property string parked: ""
  property string transferTo: ""
  property string number: ""
  property string notice: ""
  property string account: ""
  property string domain: ""

  // Panel placement, in screen pixels. Saved to the state file when a drag
  // ends, loaded back on start so the panel reappears where it was left.
  property int panelX: 24
  property int panelY: 24
  property bool panelPositionLoaded: false
  readonly property string stateHome: (Quickshell.env("XDG_STATE_HOME") || "")
    || ((Quickshell.env("HOME") || "") + "/.local/state")

  // Panel state.
  property string tab: "dial"
  property string search: ""
  property var contactsList: []
  property var threads: []
  property var history: []
  // What the Calls tab is looking for. The dialer filters the list, because
  // only it holds the stored transcripts: a word that was said can be found,
  // not just a number or a summary.
  property string callFind: ""
  // Same for the inbox: the messages live in the store, not in the panel, so
  // the words go to the dialer with the `threads` command.
  property string threadFind: ""
  property string openPeer: ""
  property var threadItems: []
  property string draft: ""
  // Half-written messages kept per peer, so switching conversations neither
  // loses a draft nor carries it into the wrong chat.
  property var drafts: ({})
  // New-conversation composer: the thread list only shows peers that already
  // have messages, so this is how a number with none gets its first one.
  property bool composing: false
  property string composePeer: ""
  property var composeSuggestions: []
  property int restarts: 0
  // Set once the user closed the panel, so the dialer exiting is not treated
  // as a crash to recover from.
  property bool quitting: false
  // Messages handed to the dialer but not yet answered by the server.
  property var pendingSms: []
  property bool syncing: false
  property bool summarising: false
  property string summaryText: ""
  // Setup tab: the one-second microphone probe `doctor --capture` also runs.
  property bool probing: false
  property string probeText: ""
  // Calls tab: the row whose stored transcript is open under it. The dialer
  // reads the text back out of calls.jsonl, so opening one runs no model.
  property string openCall: ""
  property string callText: ""

  readonly property bool inCall: callState === "active"
  readonly property bool dialing: callState === "dialing" || callState === "ringing_out"
  readonly property bool busy: callState !== "idle"

  // Setup tab. The dialer owns the config file, so the panel asks it for the
  // settings as one object of dotted keys and sends the edited object back;
  // nothing here parses or writes TOML.
  property var settingsValues: ({})
  property int settingsGeneration: 0
  property bool settingsLoaded: false
  property string configPath: ""
  // Audio nodes `pactl` knows about, sent with the settings object. Empty when
  // there is no sound server, in which case the device fields stay typable.
  property var captureDevices: []
  property var playbackDevices: []
  // Set while a save restarts the dialer on purpose, so that restart is not
  // reported as a crash.
  property bool reloading: false

  // The Setup tab's rows, in order. `section` starts a group; every other row
  // is one setting with a `kind`: text, number, bool or choice. A `devices`
  // field (capture/playback) adds the detected-device picker under the field.
  readonly property var settingRows: [
    { section: "Server" },
    { key: "server.host", label: "Host", kind: "text" },
    { key: "server.port", label: "Port", kind: "number" },
    { key: "server.transport", label: "Transport", kind: "choice", choices: ["udp", "tcp", "tls"] },
    { key: "server.register", label: "Register", kind: "bool" },
    { key: "server.tls_verify", label: "Verify TLS", kind: "bool" },
    { key: "server.outbound_proxy", label: "Outbound proxy", kind: "text" },
    { key: "server.local_ip", label: "Local IP", kind: "text" },
    { key: "server.local_port", label: "Local port", kind: "number" },
    { key: "server.expiry", label: "Expiry (s)", kind: "number" },
    { key: "server.keepalive_secs", label: "Keepalive (s)", kind: "number" },
    { section: "Account" },
    { key: "account.username", label: "Username", kind: "text" },
    { key: "account.auth_id", label: "Auth ID", kind: "text" },
    { key: "account.password", label: "Password", kind: "text", secret: true },
    { key: "account.display_name", label: "Display name", kind: "text" },
    { key: "account.number", label: "Number", kind: "text" },
    { key: "account.caller_id", label: "Caller ID", kind: "text" },
    { section: "Audio" },
    { key: "audio.enabled", label: "Audio", kind: "bool" },
    { key: "audio.capture", label: "Microphone", kind: "bool" },
    { key: "audio.playback", label: "Speaker", kind: "bool" },
    { key: "audio.codec", label: "Codec", kind: "choice", choices: ["ulaw", "alaw", "g722", "opus"] },
    { key: "audio.capture_device", label: "Input device", kind: "text", devices: "capture" },
    { key: "audio.playback_device", label: "Output device", kind: "text", devices: "playback" },
    { key: "audio.record", label: "Record calls", kind: "bool" },
    { key: "audio.srtp", label: "SRTP", kind: "bool" },
    { section: "Video" },
    { key: "video.enabled", label: "Video calls", kind: "bool" },
    { key: "video.source", label: "Source", kind: "choice", choices: ["testsrc", "v4l2", "x11grab", "pipewire"] },
    { key: "video.device", label: "Camera", kind: "text" },
    { key: "video.width", label: "Width", kind: "number" },
    { key: "video.height", label: "Height", kind: "number" },
    { key: "video.fps", label: "FPS", kind: "number" },
    { key: "video.display", label: "Show remote video", kind: "bool" },
    { section: "AI" },
    { key: "ai.enabled", label: "AI", kind: "bool" },
    { key: "ai.base_url", label: "API base URL", kind: "text" },
    { key: "ai.api_key", label: "API key", kind: "text", secret: true },
    { key: "ai.model", label: "Model", kind: "text" },
    { key: "ai.transcribe_model", label: "Transcribe model", kind: "text" },
    { key: "ai.transcribe_cmd", label: "Local transcribe command", kind: "text" },
    { key: "ai.transcribe_timeout_secs", label: "Transcribe timeout (s)", kind: "number" },
    { key: "ai.split_turns", label: "Split turns at silences (slow)", kind: "bool" },
    { key: "ai.language", label: "Language", kind: "text" },
    { key: "ai.max_tokens", label: "Max tokens", kind: "number" },
    { key: "ai.auto_summarize", label: "Summarise calls", kind: "bool" },
    { section: "Dialling" },
    { key: "dial.auto_answer", label: "Auto answer", kind: "bool" },
    { key: "dial.ring_timeout_secs", label: "Ring timeout (s)", kind: "number" },
    { key: "dial.strip_prefix", label: "Strip prefix", kind: "text" },
    { key: "dial.dial_prefix", label: "Dial prefix", kind: "text" },
    { key: "dial.ringback", label: "Ringback tone", kind: "bool" },
    { key: "dial.ringback_on_secs", label: "Ringback on (s)", kind: "number" },
    { key: "dial.ringback_off_secs", label: "Ringback off (s)", kind: "number" },
    { key: "dial.ringtone", label: "Incoming ring tone", kind: "bool" },
    { section: "Contacts" },
    { key: "contacts.url", label: "Phone book URL", kind: "text" },
    { key: "contacts.tls_verify", label: "Verify TLS", kind: "bool" },
    { section: "Storage" },
    { key: "storage.dir", label: "Data directory", kind: "text" }
  ]

  readonly property var shownContacts: {
    var q = search.toLowerCase()
    if (q.length === 0) return contactsList
    return contactsList.filter(function (c) {
      return c.name.toLowerCase().indexOf(q) >= 0 || c.number.toLowerCase().indexOf(q) >= 0
    })
  }

  function send(cmd) {
    if (proc.running) proc.write(cmd + "\n")
  }

  // Rich text for the match line, so the words that were searched for stand
  // out. The line comes from a stored transcript, so everything is escaped.
  function escapeHtml(value) {
    return String(value).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
  }

  function markWords(text, query) {
    var raw = String(text)
    var lower = raw.toLowerCase()
    var words = String(query || "").toLowerCase().split(/\s+/)
    var spans = []
    for (var w = 0; w < words.length; w++) {
      if (words[w].length === 0) continue
      var at = lower.indexOf(words[w])
      while (at >= 0) {
        spans.push([at, at + words[w].length])
        at = lower.indexOf(words[w], at + words[w].length)
      }
    }
    if (spans.length === 0) return escapeHtml(raw)
    spans.sort(function (a, b) { return a[0] - b[0] })
    var out = ""
    var pos = 0
    for (var i = 0; i < spans.length; i++) {
      if (spans[i][0] < pos) continue // already inside a marked word
      out += escapeHtml(raw.substring(pos, spans[i][0]))
        + "<font color=\"" + root.accent + "\"><b>"
        + escapeHtml(raw.substring(spans[i][0], spans[i][1])) + "</b></font>"
      pos = spans[i][1]
    }
    return out + escapeHtml(raw.substring(pos))
  }

  function settingValue(key) {
    var value = settingsValues[key]
    return value === undefined || value === null ? "" : String(value)
  }

  // "system default" first, then whatever the sound server reported.
  function deviceChoices(kind) {
    return [{ name: "", description: "system default" }].concat(
      kind === "playback" ? playbackDevices : captureDevices)
  }

  // The map is replaced rather than mutated so a row's bindings notice.
  function setSetting(key, value) {
    var next = {}
    for (var k in settingsValues) next[k] = settingsValues[k]
    next[key] = value
    settingsValues = next
  }

  function toggleSetting(key) {
    setSetting(key, settingValue(key) === "true" ? "false" : "true")
  }

  function cycleSetting(key, choices) {
    var index = choices.indexOf(settingValue(key))
    setSetting(key, choices[(index + 1) % choices.length])
  }

  function saveSettings() {
    if (!settingsLoaded) return
    send("save-settings " + JSON.stringify(settingsValues))
    notice = "saving settings..."
  }

  function probeMicrophone() {
    if (probing) return
    probing = true
    probeText = ""
    notice = "recording one second from the microphone..."
    send("probe")
  }

  function quitPanel() {
    if (quitting) return
    quitting = true
    // Ask the dialer to hang up and unregister before the shell goes away.
    send("quit")
    quitTimer.restart()
  }

  function historyCommand() {
    const words = callFind.trim()
    return words.length > 0 ? "history 20 " + words : "history"
  }

  function refreshCalls() {
    send(historyCommand())
  }

  function threadsCommand() {
    const words = threadFind.trim()
    return words.length > 0 ? "threads " + words : "threads"
  }

  function refreshThreads() {
    send(threadsCommand())
  }

  function refresh() {
    send("contacts")
    send(threadsCommand())
    send(historyCommand())
  }

  function switchTab(next) {
    tab = next
    if (next === "setup") send("settings")
    else if (next !== "dial") refresh()
  }

  function press(key) {
    if (inCall) send("dtmf " + key)
    else number += key
  }

  function backspace() {
    if (number.length > 0) number = number.slice(0, -1)
  }

  function dial() {
    if (number.length === 0) return
    notice = ""
    send("call " + number)
  }

  function hangup() {
    send("hangup")
  }

  function swapCalls() {
    send("swap")
  }

  function transferCall() {
    var target = transferTo.trim()
    if (target.length === 0) return
    send("transfer " + target)
    transferTo = ""
  }

  // A calls row toggles the transcript stored for that call.
  function toggleCall(id) {
    var callId = String(id || "")
    if (openCall === callId) {
      openCall = ""
      callText = ""
      return
    }
    openCall = callId
    callText = "loading..."
    send("transcript " + callId)
  }

  function saveDraft(peer, text) {
    var copy = {}
    for (var key in drafts) copy[key] = drafts[key]
    if (String(peer).length > 0) {
      if (String(text || "").length > 0) copy[peer] = String(text)
      else delete copy[peer]
    }
    drafts = copy
  }

  function closeThread() {
    if (openPeer.length > 0) saveDraft(openPeer, draft)
    openPeer = ""
    draft = ""
    threadItems = []
    summaryText = ""
    summarising = false
    pendingSms = []
  }

  function openThread(p) {
    if (openPeer.length > 0 && openPeer !== p) saveDraft(openPeer, draft)
    openPeer = p
    draft = drafts[p] || ""
    composing = false
    composePeer = ""
    composeSuggestions = []
    threadItems = []
    summaryText = ""
    summarising = false
    pendingSms = []
    send("thread " + p)
  }

  function startCompose() {
    composePeer = ""
    composeSuggestions = []
    composing = true
  }

  // Phone-book entries matching what is typed in the new-message field; six
  // is enough because the cached book can hold 40000 entries.
  function composeMatches(query) {
    var q = String(query || "").trim().toLowerCase()
    if (q.length === 0) return []
    var out = []
    for (var i = 0; i < contactsList.length && out.length < 6; i++) {
      var c = contactsList[i]
      var name = String(c.name || "")
      var number = String(c.number || "")
      if (name.toLowerCase().indexOf(q) >= 0 || number.toLowerCase().indexOf(q) >= 0)
        out.push({ name: name || number, number: number })
    }
    return out
  }

  // What was typed becomes a peer. An exact contact name (or number) resolves
  // to the number messages are stored under, so a thread started by name does
  // not end up under a different key than the reply does.
  function resolveComposed(p) {
    var q = p.trim().toLowerCase()
    for (var i = 0; i < contactsList.length; i++) {
      var c = contactsList[i]
      if (String(c.name).toLowerCase() === q || String(c.number) === p.trim())
        return String(c.number)
    }
    return p.trim()
  }

  function openComposed() {
    if (composePeer.trim().length === 0) return
    openThread(resolveComposed(composePeer))
  }

  function sendSms() {
    if (openPeer.length === 0 || draft.length === 0) return
    pendingSms = pendingSms.concat([{ text: draft }])
    send("sms " + openPeer + " " + draft)
    draft = ""
    saveDraft(openPeer, "")
    bubbleList.positionViewAtEnd()
  }

  function dropPending(text) {
    pendingSms = pendingSms.filter(function (p) { return p.text !== text })
  }

  function requestSummary() {
    if (openPeer.length === 0 || summarising) return
    summarising = true
    notice = "summarising " + openPeer + "..."
    send("summary " + openPeer)
  }

  function clock(seconds) {
    var m = Math.floor(seconds / 60)
    var s = seconds % 60
    return (m < 10 ? "0" : "") + m + ":" + (s < 10 ? "0" : "") + s
  }

  function fmtTime(ms) {
    if (!ms) return ""
    return Qt.formatTime(new Date(ms), "hh:mm")
  }

  function fmtDay(ms) {
    if (!ms) return ""
    var d = new Date(ms)
    var today = new Date()
    if (d.toDateString() === today.toDateString()) return Qt.formatTime(d, "hh:mm")
    return Qt.formatDate(d, "MMM d") + " " + Qt.formatTime(d, "hh:mm")
  }

  // The conversation list shows a short clock for today and a date before it.
  function fmtListTime(ms) {
    if (!ms) return ""
    var d = new Date(ms)
    var now = new Date()
    if (d.toDateString() === now.toDateString()) return Qt.formatTime(d, "hh:mm")
    var yesterday = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1)
    if (d.toDateString() === yesterday.toDateString()) return "Yesterday"
    return Qt.formatDate(d, "MMM d")
  }

  function dayKey(ms) {
    if (!ms) return ""
    var d = new Date(ms)
    return d.getFullYear() + "-" + d.getMonth() + "-" + d.getDate()
  }

  function dayLabel(ms) {
    if (!ms) return ""
    var d = new Date(ms)
    var now = new Date()
    if (d.toDateString() === now.toDateString()) return "Today"
    var yesterday = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1)
    if (d.toDateString() === yesterday.toDateString()) return "Yesterday"
    return Qt.formatDate(d, "MMM d")
  }

  // A contact name when the phone book has one, the peer otherwise.
  function peerName(p) {
    for (var i = 0; i < contactsList.length; i++) {
      if (String(contactsList[i].number) === String(p))
        return String(contactsList[i].name || p)
    }
    return String(p)
  }

  function peerInitial(p) {
    var name = peerName(p).trim()
    return name.length > 0 ? name.charAt(0).toUpperCase() : "#"
  }

  // The thread header shows the number under a known contact's name.
  function peerDetail(p) {
    var peer = String(p || "")
    return peerName(peer) !== peer && peer.length > 0 ? peer : "text message"
  }

  function draftPreview(p, last) {
    var text = String((drafts || {})[p] || "")
    return text.length > 0 ? "Draft: " + text : String(last || "")
  }

  function avatarColor(p) {
    var palette = ["#89b4fa", "#a6e3a1", "#f9e2af", "#f38ba8", "#cba6f7", "#94e2d5"]
    var hash = 0
    var s = String(p)
    for (var i = 0; i < s.length; i++) hash = (hash * 31 + s.charCodeAt(i)) >>> 0
    return palette[hash % palette.length]
  }

  function fmtDuration(seconds) {
    if (!seconds) return ""
    return Math.floor(seconds / 60) + "m " + (seconds % 60) + "s"
  }

  // The card never leaves the screen, whichever monitor it was last left on.
  function clampPanelX(value) {
    return Math.max(0, Math.min(Math.max(0, window.width - card.width),
      Math.round(Number(value) || 0)))
  }

  function clampPanelY(value) {
    return Math.max(0, Math.min(Math.max(0, window.height - card.height),
      Math.round(Number(value) || 0)))
  }

  function loadPanelPosition(raw) {
    if (panelPositionLoaded) return
    panelPositionLoaded = true
    var saved
    try {
      saved = JSON.parse(raw)
    } catch (e) {
      return // first run, or a file someone else mangled: stay in the corner
    }
    // Not clamped here: the saved spot may come from a larger monitor, and
    // the window has no size yet for the clamp to work with. The card clamps
    // itself when it lays out.
    if (typeof saved.x === "number") panelX = Math.round(saved.x)
    if (typeof saved.y === "number") panelY = Math.round(saved.y)
  }

  function savePanelPosition() {
    if (!panelPositionLoaded) return
    panelPositionFile.setText(JSON.stringify({ x: panelX, y: panelY }) + "\n")
  }

  // panelX/panelY are the truth for where the card sits; a drag writes them
  // and the card follows through its binding.
  function commitPanelPosition() {
    savePanelPosition()
  }

  function handleLine(line) {
    var raw = String(line).trim()
    if (raw.length === 0) return

    var msg
    try {
      msg = JSON.parse(raw)
    } catch (e) {
      console.log("voipdialer: unparsed line:", raw)
      return
    }

    if (msg.type === "state") {
      var previous = callState
      registered = !!msg.registered
      callState = String(msg.state || "idle")
      peer = String(msg.peer || "")
      duration = Number(msg.duration || 0)
      muted = !!msg.muted
      held = !!msg.held
      recording = !!msg.recording
      unread = Number(msg.unread || 0)
      waiting = !!msg.waiting
      parked = String(msg.parked || "")
      // A waiting call keeps the banner up just like a first ring does.
      incoming = callState === "ringing_in" || waiting
      // A finished call changes the history and the recordings list.
      if (previous !== "idle" && callState === "idle") refresh()
      return
    }
    if (msg.type === "settings") {
      settingsValues = msg.settings || {}
      configPath = String(msg.path || "")
      captureDevices = msg.capture_devices || []
      playbackDevices = msg.playback_devices || []
      settingsLoaded = true
      settingsGeneration += 1
      return
    }
    if (msg.type === "contacts") {
      contactsList = msg.items || []
      return
    }
    if (msg.type === "threads") {
      threads = msg.items || []
      return
    }
    if (msg.type === "history") {
      history = msg.items || []
      return
    }
    if (msg.type === "transcript") {
      // Only the row that asked; a reply for a call opened earlier is dropped.
      if (String(msg.id || "") !== openCall) return
      var text = msg.text === null || msg.text === undefined ? "" : String(msg.text)
      callText = text.length > 0 ? text
        : "no transcript stored for this call - a recording is transcribed at " +
          "hangup when ai.transcribe_cmd (or a key) is configured"
      return
    }
    if (msg.type === "probe") {
      probing = false
      probeText = String(msg.message || "")
      notice = probeText
      return
    }
    if (msg.type === "thread") {
      threadItems = msg.items || []
      if (openPeer.length === 0) openPeer = String(msg.peer || "")
      // Anything the dialer already stored is no longer pending.
      if (String(msg.peer) === openPeer) {
        var stored = {}
        for (var i = 0; i < threadItems.length; i++)
          if (threadItems[i].dir === "out") stored[threadItems[i].text] = true
        pendingSms = pendingSms.filter(function (p) { return !stored[p.text] })
      }
      return
    }
    if (msg.type === "sms") return
    if (msg.type === "sync") {
      if (msg.state === "started") {
        syncing = true
        notice = "syncing contacts..."
      } else {
        syncing = false
        if (msg.state === "done") {
          notice = "contacts updated (" + Number(msg.count || 0) + ")"
          send("contacts")
        } else {
          notice = "sync failed: " + String(msg.message || "?")
        }
      }
      return
    }
    if (msg.type === "summary") {
      summarising = false
      if (msg.state === "done") {
        summaryText = String(msg.text || "")
        notice = ""
      } else if (msg.state === "started") {
        summarising = true
      } else {
        summaryText = ""
        notice = "summary failed: " + String(msg.message || "?")
      }
      return
    }
    if (msg.type !== "event") return

    switch (msg.event) {
    case "ready":
      account = String(msg.account || "")
      domain = String(msg.domain || "")
      notice = ""
      reloading = false
      send("settings")
      refresh()
      break
    case "settings_applied":
      // The dialer rebuilt its endpoint from the saved file and is still
      // running, so the panel only refreshes what it shows.
      reloading = false
      account = String(msg.account || "")
      domain = String(msg.domain || "")
      notice = "settings applied"
      send("settings")
      refresh()
      break
    case "settings_saved":
      // Only sent when the new values could not be opened in place: the
      // dialer exits and the panel starts it again with the saved file.
      reloading = true
      notice = "settings saved - restarting the dialer"
      break
    case "incoming_call":
      caller = String(msg.display || msg.from || "unknown")
      incoming = true
      notice = ""
      break
    case "message":
      notice = String(msg.from) + ": " + String(msg.text)
      refresh()
      if (openPeer === String(msg.from)) send("thread " + openPeer)
      break
    case "message_sent":
      dropPending(String(msg.text || ""))
      notice = msg.delivered === false
        ? "accepted for " + String(msg.peer) + " - the server did not confirm delivery"
        : "sent to " + String(msg.peer)
      refresh()
      if (openPeer === String(msg.peer)) send("thread " + openPeer)
      break
    case "message_failed":
      dropPending(String(msg.text || ""))
      notice = "not sent: " + String(msg.message || "?")
      break
    case "busy":
      notice = "line busy - " + String(msg.from) + " is calling"
      break
    case "remote_hangup":
      notice = "call ended by the other side"
      break
    case "waiting_ended":
      notice = "the waiting call ended"
      break
    case "transfer_ok":
      notice = "call transferred to " + String(msg.to || "")
      break
    case "registered":
      notice = ""
      break
    case "register_failed":
      notice = "registration failed" + (msg.message ? ": " + String(msg.message) : "")
      break
    case "error":
      notice = String(msg.message)
      break
    }
  }

  // The dialer came up: ask it for everything and start the clock that refills
  // the restart budget. Only a dialer that stays up long enough refills it, so
  // a crash loop still runs out of tries.
  function dialerStarted() {
    refresh()
    healthyTimer.restart()
  }

  // The dialer stopped, either on its own or because the panel asked it to.
  function dialerStopped() {
    healthyTimer.stop()
    registered = false
    callState = "idle"
    incoming = false
    if (quitting) return
    if (reloading) {
      // A save restarted the dialer on purpose: reboot it right away without
      // spending the crash budget or showing a warning. The flag is cleared
      // here, so a restart that fails afterwards is treated as a real crash.
      reloading = false
      restarts = 0
      restartTimer.restart()
      return
    }
    // Restart a dialer that died, but stop after five consecutive tries so a
    // crash loop, a missing binary or `kill` on the child cannot spin forever.
    restarts += 1
    if (restarts <= 5) {
      notice = "dialer stopped - restarting"
      restartTimer.restart()
    } else {
      notice = "dialer keeps exiting - gave up (" + binPath + ")"
    }
  }

  Process {
    id: proc
    command: [root.binPath, "ipc"]
    running: true
    stdinEnabled: true
    stdout: SplitParser {
      onRead: line => root.handleLine(line)
    }
    stderr: SplitParser {
      onRead: line => console.log("[voipdialer]", line)
    }
    onRunningChanged: running ? root.dialerStarted() : root.dialerStopped()
  }

  // The launcher exports its own pid; when it disappears the panel has no
  // parent left to close it (SIGKILL cannot be forwarded), so it exits itself.
  // A shell loop compares the launcher's executable every 5 s instead of a
  // QML timer, so nothing runs while it is alive; it only starts when the
  // panel was opened by `voipdialer gui`.
  Process {
    id: launcherWatch
    readonly property string launcher: Quickshell.env("VOIPDIALER_LAUNCHER_PID") || ""
    running: launcher.length > 0
    command: ["sh", "-c",
      "want=$(basename \"$VOIPDIALER_BIN\")\n" +
      "while [ \"$(basename \"$(readlink /proc/" + launcher + "/exe 2>/dev/null)\" 2>/dev/null)\" = \"$want\" ]; do sleep 5; done\n" +
      "echo gone"]
    stdout: SplitParser {
      onRead: line => {
        if (String(line).trim() === "gone" && !root.quitting) {
          root.notice = "launcher exited - closing the panel"
          root.quitPanel()
        }
      }
    }
  }

  Timer {
    id: restartTimer
    interval: 1500
    repeat: false
    onTriggered: {
      if (!proc.running) proc.running = true
    }
  }

  Timer {
    id: healthyTimer
    interval: 10000
    repeat: false
    onTriggered: root.restarts = 0
  }

  Timer {
    id: quitTimer
    interval: 200
    repeat: false
    onTriggered: Qt.quit()
  }

  // Where the panel was left last time. The directory is made first because
  // FileView only writes into one that already exists.
  FileView {
    id: panelPositionFile
    path: root.stateHome + "/voipdialer/panel.json"
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadPanelPosition(text())
    onLoadFailed: root.panelPositionLoaded = true
  }

  Process {
    id: stateDirProcess
    command: ["mkdir", "-p", root.stateHome + "/voipdialer"]
    onExited: panelPositionFile.reload()
  }

  Component.onCompleted: stateDirProcess.running = true

  // tests/gui_smoke.sh clicks blind, so it asks the panel where its targets
  // are instead of carrying a copy of the layout. Off unless the test sets
  // the variable; the line is reprinted whenever the layout can move.
  readonly property bool reportLayout: Quickshell.env("VOIPDIALER_PANEL_LAYOUT") === "1"

  function printLayout() {
    if (!reportLayout) return
    const tab = tabRow.mapToItem(null, 0, 0)
    const compose = composeRow.mapToItem(null, 0, 0)
    const call = callButton.mapToItem(null, callButton.width / 2, callButton.height / 2)
    const keys = []
    for (let i = 0; i < padGrid.children.length && i < root.padKeys.length; i++) {
      const child = padGrid.children[i]
      const pos = child.mapToItem(null, child.width / 2, child.height / 2)
      keys.push(root.padKeys[i] + ":" + Math.round(pos.x) + "," + Math.round(pos.y))
    }
    console.log("voipdialer-panel-layout",
      "tabname=" + root.tab,
      "callstate=" + root.callState,
      "card=" + Math.round(card.x) + "," + Math.round(card.y) + "," + card.width + "," + card.height,
      "tab=" + Math.round(tab.x + tabRow.width / 2) + "," + Math.round(tab.y + tabRow.height / 2),
      "compose=" + Math.round(compose.x + composeRow.width / 2) + "," + Math.round(compose.y + composeRow.height / 2),
      "probe=" + Math.round(compose.x + 40) + "," + Math.round(compose.y + 4),
      "call=" + Math.round(call.x) + "," + Math.round(call.y),
      "keys=" + keys.join(";"))
  }

  Timer {
    id: layoutTimer
    interval: 300
    running: root.reportLayout
    repeat: false
    onTriggered: root.printLayout()
  }

  onTabChanged: layoutTimer.restart()
  onCallStateChanged: layoutTimer.restart()

  // The panel is a layer-shell surface, and wlr-layer-shell has no move
  // request: a surface's place is its anchors plus margins, and margin writes
  // are double-buffered with no "applied" signal, so dragging one while
  // reading item-local pointer coordinates fights its own pending writes and
  // the panel orbits the cursor. This surface is therefore full-screen and
  // never moves; the card inside it is an ordinary Item, dragged in Qt's own
  // scene coordinates, and `mask` keeps everything but the card click-through.
  PanelWindow {
    id: window
    anchors {
      top: true
      left: true
      right: true
      bottom: true
    }
    color: "transparent"
    exclusionMode: ExclusionMode.Ignore
    focusable: true
    mask: Region {
      x: card.x
      y: card.y
      width: card.width
      height: card.height
    }

    Rectangle {
      id: card
      x: Math.max(0, Math.min(window.width - width, root.panelX))
      y: Math.max(0, Math.min(window.height - height, root.panelY))
      width: 380
      height: 600
      radius: 18
      color: root.bg
      border.width: 1
      border.color: "#22ffffff"

      // Drag the panel by any bare patch of the card: press, move, release.
      // Controls above it keep their own presses. The card moves inside a
      // surface that never moves, so the pointer offset taken at press time
      // stays true for the whole gesture: Wayland reports item-local
      // coordinates against the transform it had when the grab began, so the
      // frame origin is snapshotted on press and never re-read.
      MouseArea {
        id: cardDrag
        anchors.fill: parent
        cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor

        property real originX: 0
        property real originY: 0
        property real grabX: 0
        property real grabY: 0

        onPressed: mouse => {
          originX = card.x
          originY = card.y
          grabX = mouse.x
          grabY = mouse.y
        }

        onPositionChanged: mouse => {
          if (!pressed) return
          root.panelX = root.clampPanelX(originX + mouse.x - grabX)
          root.panelY = root.clampPanelY(originY + mouse.y - grabY)
        }

        onReleased: root.commitPanelPosition()
      }

      Item {
        id: panel
        anchors.fill: parent
        anchors.margins: 18
        focus: true

        // Keyboard: digits dial, Enter calls, Escape closes a thread, Ctrl+Q
        // closes the panel. Fields that have focus handle their own keys
        // first.
        Keys.onPressed: event => {
          if ((event.key === Qt.Key_Q || event.key === Qt.Key_W) &&
              (event.modifiers & Qt.ControlModifier)) {
            root.quitPanel()
            event.accepted = true
            return
          }
          if (event.key === Qt.Key_Escape) {
            if (root.tab === "messages" && root.openPeer.length > 0) {
              root.openPeer = ""
              event.accepted = true
            }
            return
          }
          if (root.tab !== "dial" || root.inCall) return
          if (event.key === Qt.Key_Backspace) {
            root.backspace()
            event.accepted = true
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            root.dial()
            event.accepted = true
          } else if (event.text.length === 1 && "0123456789*#".indexOf(event.text) >= 0) {
            root.press(event.text)
            event.accepted = true
          }
        }

        ColumnLayout {
          anchors.fill: parent
          spacing: 10

          // Header: connection dot, title, account.
          RowLayout {
            Layout.fillWidth: true
            spacing: 8

            Rectangle {
              width: 8
              height: 8
              radius: 4
              color: root.registered ? root.green : root.red
            }

            Text {
              text: "voipdialer"
              color: root.text
              font.pixelSize: 13
              font.weight: Font.DemiBold
            }

            Item {
              Layout.fillWidth: true
              Layout.preferredHeight: 1
            }

            Text {
              text: root.registered ? (root.account || "registered") : "offline"
              color: root.registered ? root.subtext : root.red
              font.pixelSize: 11
            }

            // Close: hands the dialer a `quit`, then exits this shell, which is
            // what makes the panel (and `voipdialer gui`) actually go away.
            Text {
              text: "×"
              color: root.subtext
              font.pixelSize: 15

              MouseArea {
                anchors.fill: parent
                anchors.margins: -6
                cursorShape: Qt.PointingHandCursor
                onClicked: root.quitPanel()
              }
            }
          }

          // Tabs.
          RowLayout {
            id: tabRow
            Layout.fillWidth: true
            spacing: 6

            Repeater {
              model: [
                { key: "dial", label: "Dial" },
                { key: "contacts", label: "Contacts" },
                { key: "messages", label: "Msgs" + (root.unread > 0 ? " " + root.unread : "") },
                { key: "calls", label: "Calls" },
                { key: "setup", label: "Setup" }
              ]

              Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 28
                radius: 9
                color: root.tab === modelData.key ? root.surface : "transparent"
                border.width: 1
                border.color: root.tab === modelData.key ? "#00000000" : "#2a2a3e"

                Text {
                  anchors.centerIn: parent
                  text: modelData.label
                  color: root.tab === modelData.key ? root.text : root.subtext
                  font.pixelSize: 11
                }

                MouseArea {
                  anchors.fill: parent
                  onClicked: root.switchTab(modelData.key)
                }
              }
            }
          }

          Text {
            Layout.fillWidth: true
            visible: root.notice.length > 0
            text: root.notice
            color: root.accent
            font.pixelSize: 11
            elide: Text.ElideRight
          }

          Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            // --- dial ------------------------------------------------------
            ColumnLayout {
              anchors.fill: parent
              spacing: 10
              visible: !root.incoming && root.tab === "dial"

              Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 46
                radius: 12
                color: root.inset
                border.width: 1
                border.color: "#2a2a3e"

                TextInput {
                  id: numberInput
                  anchors.fill: parent
                  anchors.leftMargin: 12
                  anchors.rightMargin: 12
                  verticalAlignment: TextInput.AlignVCenter
                  horizontalAlignment: TextInput.AlignHCenter
                  text: root.number
                  color: root.text
                  font.pixelSize: 24
                  font.family: "monospace"
                  font.letterSpacing: 1
                  selectByMouse: true
                  onTextChanged: if (root.number !== text) root.number = text
                  onAccepted: root.dial()
                  Keys.onEscapePressed: root.number = ""

                  Connections {
                    target: root
                    function onNumberChanged() {
                      if (numberInput.text !== root.number) numberInput.text = root.number
                    }
                  }
                }

                Text {
                  anchors.centerIn: parent
                  visible: root.number.length === 0
                  text: "enter a number"
                  color: root.subtext
                  font.pixelSize: 22
                  font.family: "monospace"
                }
              }

              Grid {
                id: padGrid
                Layout.alignment: Qt.AlignHCenter
                columns: 3
                rowSpacing: 8
                columnSpacing: 8

                Repeater {
                  model: root.padKeys

                  Rectangle {
                    width: 104
                    height: 46
                    radius: 12
                    color: mouse.pressed ? root.surfaceHover : root.surface

                    Text {
                      anchors.centerIn: parent
                      text: modelData
                      color: root.text
                      font.pixelSize: 19
                      font.family: "monospace"
                    }

                    MouseArea {
                      id: mouse
                      anchors.fill: parent
                      onClicked: root.press(modelData)
                    }
                  }
                }
              }

              // Hold and recording, only while a call is up.
              RowLayout {
                Layout.fillWidth: true
                spacing: 8
                visible: root.inCall

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 38
                  radius: 11
                  color: root.held ? root.accent : root.surface

                  Text {
                    anchors.centerIn: parent
                    text: root.held ? "resume" : "hold"
                    color: root.held ? "#1e1e2e" : root.text
                    font.pixelSize: 12
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: root.send("hold")
                  }
                }

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 38
                  radius: 11
                  color: root.recording ? root.red : root.surface

                  Text {
                    anchors.centerIn: parent
                    text: root.recording ? "stop rec" : "record"
                    color: root.recording ? "#1e1e2e" : root.text
                    font.pixelSize: 12
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: root.send("record")
                  }
                }

                // Only while a second call waits behind this one.
                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 38
                  radius: 11
                  visible: root.parked.length > 0
                  color: root.surface

                  Text {
                    anchors.centerIn: parent
                    text: "swap"
                    color: root.text
                    font.pixelSize: 12
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: root.swapCalls()
                  }
                }
              }

              // Blind transfer: the far end dials this number instead.
              RowLayout {
                Layout.fillWidth: true
                spacing: 8
                visible: root.inCall

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 38
                  radius: 11
                  color: root.inset
                  border.width: 1
                  border.color: transferInput.activeFocus ? root.accent : "#2a2a3e"

                  TextInput {
                    id: transferInput
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    verticalAlignment: TextInput.AlignVCenter
                    color: root.text
                    font.pixelSize: 12
                    font.family: "monospace"
                    onTextChanged: if (root.transferTo !== text) root.transferTo = text
                    onAccepted: root.transferCall()
                    Keys.onEscapePressed: root.transferTo = ""

                    Connections {
                      target: root
                      function onTransferToChanged() {
                        if (transferInput.text !== root.transferTo) transferInput.text = root.transferTo
                      }
                    }
                  }

                  Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 10
                    anchors.verticalCenter: parent.verticalCenter
                    visible: root.transferTo.length === 0
                    text: "transfer to..."
                    color: root.subtext
                    font.pixelSize: 12
                  }
                }

                Rectangle {
                  Layout.preferredWidth: 76
                  Layout.preferredHeight: 38
                  radius: 11
                  color: transferMouse.pressed ? root.surfaceHover : root.surface

                  Text {
                    anchors.centerIn: parent
                    text: "transfer"
                    color: root.text
                    font.pixelSize: 11
                  }

                  MouseArea {
                    id: transferMouse
                    anchors.fill: parent
                    onClicked: root.transferCall()
                  }
                }
              }

              RowLayout {
                Layout.fillWidth: true
                spacing: 8

                // Backspace (idle) or mute (in call).
                Rectangle {
                  Layout.preferredWidth: 62
                  Layout.preferredHeight: 44
                  radius: 12
                  color: root.muted && root.inCall ? root.accent : root.surface

                  Text {
                    anchors.centerIn: parent
                    text: root.inCall ? (root.muted ? "unmute" : "mute") : "del"
                    color: root.muted && root.inCall ? "#1e1e2e" : root.text
                    font.pixelSize: 12
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: {
                      if (root.inCall) root.send("mute")
                      else root.backspace()
                    }
                  }
                }

                Rectangle {
                  id: callButton
                  Layout.fillWidth: true
                  Layout.preferredHeight: 44
                  radius: 12
                  color: root.busy ? root.red : (root.number.length > 0 ? root.green : root.surface)

                  Text {
                    anchors.centerIn: parent
                    text: root.busy ? "end call" : "call"
                    color: "#1e1e2e"
                    font.pixelSize: 14
                    font.weight: Font.DemiBold
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: root.busy ? root.hangup() : root.dial()
                  }
                }
              }

              Item {
                Layout.fillHeight: true
              }
            }

            // --- contacts --------------------------------------------------
            ColumnLayout {
              anchors.fill: parent
              spacing: 8
              visible: !root.incoming && root.tab === "contacts"

              RowLayout {
                Layout.fillWidth: true
                spacing: 6

              Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 38
                radius: 11
                color: root.inset
                border.width: 1
                border.color: "#2a2a3e"

                TextInput {
                  id: searchInput
                  anchors.fill: parent
                  anchors.leftMargin: 10
                  anchors.rightMargin: 10
                  verticalAlignment: TextInput.AlignVCenter
                  color: root.text
                  font.pixelSize: 13
                  onTextChanged: root.search = text
                }

                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: 10
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.search.length === 0
                  text: "search contacts"
                  color: root.subtext
                  font.pixelSize: 13
                }
              }

                // Downloads contacts.url in the dialer, off the UI thread.
                Rectangle {
                  Layout.preferredWidth: 52
                  Layout.preferredHeight: 38
                  radius: 11
                  color: root.syncing ? root.accent : root.surface

                  Text {
                    anchors.centerIn: parent
                    text: root.syncing ? "..." : "sync"
                    color: root.syncing ? "#1e1e2e" : root.text
                    font.pixelSize: 12
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: if (!root.syncing) root.send("sync")
                  }
                }
              }

              ListView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                spacing: 4
                model: root.shownContacts

                delegate: Rectangle {
                  width: ListView.view.width
                  height: 46
                  radius: 10
                  color: contactMouse.pressed ? root.surfaceHover : "transparent"

                  RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 8
                    anchors.rightMargin: 8
                    spacing: 8

                    Text {
                      Layout.fillWidth: true
                      text: modelData.name
                      color: root.text
                      font.pixelSize: 13
                      elide: Text.ElideRight
                    }

                    Text {
                      text: modelData.number
                      color: root.subtext
                      font.pixelSize: 12
                      font.family: "monospace"
                    }
                  }

                  MouseArea {
                    id: contactMouse
                    anchors.fill: parent
                    onClicked: {
                      root.number = modelData.number
                      root.switchTab("dial")
                    }
                  }
                }
              }

              Text {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                visible: root.contactsList.length === 0
                text: "no contacts cached - run 'voipdialer contacts sync'"
                color: root.subtext
                font.pixelSize: 11
                wrapMode: Text.WordWrap
              }
            }

            // --- messages --------------------------------------------------
            Item {
              anchors.fill: parent
              visible: !root.incoming && root.tab === "messages"

              // Inbox search. Only the dialer has the messages, so the words
              // are sent with the `threads` command and only conversations
              // with a matching message come back, showing that message.
              Rectangle {
                id: threadFindBar
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.right: parent.right
                height: 34
                visible: root.openPeer.length === 0
                radius: 17
                color: root.surface
                border.width: 1
                border.color: threadFindInput.activeFocus ? root.accent : "#2a2a3e"

                TextInput {
                  id: threadFindInput
                  anchors.fill: parent
                  anchors.leftMargin: 10
                  anchors.rightMargin: 10
                  verticalAlignment: TextInput.AlignVCenter
                  color: root.text
                  font.pixelSize: 12
                  onTextChanged: {
                    root.threadFind = text
                    threadFindTimer.restart()
                  }
                  onAccepted: {
                    threadFindTimer.stop()
                    root.refreshThreads()
                  }
                }

                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: 10
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.threadFind.length === 0
                  text: "Search conversations"
                  color: root.subtext
                  font.pixelSize: 12
                }
              }

              // Typing asks the dialer once per pause, not once per key.
              Timer {
                id: threadFindTimer
                interval: 200
                repeat: false
                onTriggered: root.refreshThreads()
              }

              // New conversation. Collapsed it is one wide "+ new message"
              // button; open it asks for a number or contact name and opens
              // (or starts) that thread.
              RowLayout {
                id: composeRow
                anchors.top: threadFindBar.bottom
                anchors.topMargin: 6
                anchors.left: parent.left
                anchors.right: parent.right
                height: 34
                spacing: 6
                visible: root.openPeer.length === 0

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 34
                  visible: root.composing
                  radius: 10
                  color: root.inset
                  border.width: 1
                  border.color: composeInput.activeFocus ? root.accent : "#2a2a3e"

                  TextInput {
                    id: composeInput
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    verticalAlignment: TextInput.AlignVCenter
                    color: root.text
                    font.pixelSize: 12
                    font.family: "monospace"
                    onTextChanged: {
                      root.composePeer = text
                      root.composeSuggestions = root.composeMatches(text)
                    }
                    onAccepted: root.openComposed()
                    onVisibleChanged: if (visible) forceActiveFocus()
                    Keys.onEscapePressed: {
                      root.composing = false
                      root.composeSuggestions = []
                    }
                  }

                  Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 10
                    anchors.verticalCenter: parent.verticalCenter
                    visible: root.composePeer.length === 0
                    text: "number or contact"
                    color: root.subtext
                    font.pixelSize: 12
                  }
                }

                Rectangle {
                  Layout.fillWidth: !root.composing
                  Layout.preferredWidth: root.composing ? 50 : -1
                  Layout.preferredHeight: 34
                  radius: 10
                  color: newMouse.pressed ? root.surfaceHover : root.surface

                  Text {
                    anchors.centerIn: parent
                    text: root.composing ? "open" : "+ New message"
                    color: root.text
                    font.pixelSize: 11
                  }

                  MouseArea {
                    id: newMouse
                    anchors.fill: parent
                    onClicked: root.composing ? root.openComposed() : root.startCompose()
                  }
                }
              }

              // Conversation list: an avatar, the last line and its time.
              ListView {
                anchors.top: composeRow.bottom
                anchors.topMargin: 8
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                visible: root.openPeer.length === 0
                clip: true
                spacing: 2
                model: root.threads

                delegate: Rectangle {
                  width: ListView.view.width
                  height: 64
                  radius: 14
                  color: threadMouse.pressed ? root.surfaceHover
                    : (modelData.unread > 0 ? root.surface : "transparent")

                  RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 6
                    anchors.rightMargin: 10
                    spacing: 10

                    Rectangle {
                      Layout.preferredWidth: 42
                      Layout.preferredHeight: 42
                      radius: 21
                      color: root.avatarColor(modelData.peer)

                      Text {
                        anchors.centerIn: parent
                        text: root.peerInitial(modelData.peer)
                        color: "#11111b"
                        font.pixelSize: 16
                        font.weight: Font.DemiBold
                      }
                    }

                    ColumnLayout {
                      Layout.fillWidth: true
                      spacing: 2

                      RowLayout {
                        Layout.fillWidth: true
                        spacing: 6

                        Text {
                          Layout.fillWidth: true
                          text: root.peerName(modelData.peer)
                          color: root.text
                          font.pixelSize: 13
                          font.weight: modelData.unread > 0 ? Font.DemiBold : Font.Normal
                          elide: Text.ElideRight
                        }

                        Text {
                          text: root.fmtListTime(modelData.at)
                          color: modelData.unread > 0 ? root.accent : root.subtext
                          font.pixelSize: 10
                        }
                      }

                      RowLayout {
                        Layout.fillWidth: true
                        spacing: 6

                        Text {
                          Layout.fillWidth: true
                          text: root.draftPreview(modelData.peer, modelData.last)
                          color: modelData.unread > 0 || (root.drafts[modelData.peer] || "").length > 0
                            ? root.text : root.subtext
                          font.pixelSize: 11
                          font.weight: modelData.unread > 0 ? Font.DemiBold : Font.Normal
                          elide: Text.ElideRight
                        }

                        Rectangle {
                          visible: modelData.unread > 0
                          Layout.preferredWidth: Math.max(18, unreadLabel.implicitWidth + 8)
                          Layout.preferredHeight: 18
                          radius: 9
                          color: root.accent

                          Text {
                            id: unreadLabel
                            anchors.centerIn: parent
                            text: modelData.unread
                            color: "#11111e"
                            font.pixelSize: 10
                            font.weight: Font.Bold
                          }
                        }
                      }
                    }
                  }

                  MouseArea {
                    id: threadMouse
                    anchors.fill: parent
                    onClicked: root.openThread(modelData.peer)
                  }
                }
              }

              // Suggestions drop over the conversation list while a new peer
              // is being typed; picking one opens that number's thread.
              Rectangle {
                id: composeSuggestBox
                anchors.top: composeRow.bottom
                anchors.topMargin: 4
                anchors.left: parent.left
                anchors.right: parent.right
                height: Math.min(root.composeSuggestions.length, 5) * 36 + 8
                visible: root.composing && root.composeSuggestions.length > 0
                z: 20
                radius: 10
                color: root.surface
                border.width: 1
                border.color: "#2a2a3e"

                ListView {
                  anchors.fill: parent
                  anchors.margins: 4
                  clip: true
                  spacing: 2
                  model: root.composeSuggestions

                  delegate: Rectangle {
                    width: ListView.view.width
                    height: 34
                    radius: 8
                    color: suggestMouse.pressed ? root.surfaceHover : "transparent"

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: 8
                      anchors.rightMargin: 8
                      spacing: 8

                      Text {
                        Layout.fillWidth: true
                        text: modelData.name
                        color: root.text
                        font.pixelSize: 11
                        elide: Text.ElideRight
                      }

                      Text {
                        text: modelData.number
                        color: root.subtext
                        font.pixelSize: 10
                      }
                    }

                    MouseArea {
                      id: suggestMouse
                      anchors.fill: parent
                      onClicked: root.openThread(modelData.number)
                    }
                  }
                }
              }

              Text {
                anchors.centerIn: parent
                visible: root.openPeer.length === 0 && root.threads.length === 0
                text: root.threadFind.trim().length > 0 ? "no conversations match" : "no conversations yet"
                color: root.subtext
                font.pixelSize: 11
              }

              // One conversation.
              ColumnLayout {
                anchors.fill: parent
                spacing: 8
                visible: root.openPeer.length > 0

                RowLayout {
                  Layout.fillWidth: true
                  spacing: 8

                  Rectangle {
                    Layout.preferredWidth: 32
                    Layout.preferredHeight: 32
                    radius: 16
                    color: backMouse.pressed ? root.surfaceHover : root.surface

                    Text {
                      anchors.centerIn: parent
                      text: "‹"
                      color: root.text
                      font.pixelSize: 18
                    }

                    MouseArea {
                      id: backMouse
                      anchors.fill: parent
                      onClicked: root.closeThread()
                    }
                  }

                  Rectangle {
                    Layout.preferredWidth: 32
                    Layout.preferredHeight: 32
                    radius: 16
                    color: root.avatarColor(root.openPeer)

                    Text {
                      anchors.centerIn: parent
                      text: root.peerInitial(root.openPeer)
                      color: "#11111b"
                      font.pixelSize: 13
                      font.weight: Font.DemiBold
                    }
                  }

                  ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    Text {
                      Layout.fillWidth: true
                      text: root.peerName(root.openPeer)
                      color: root.text
                      font.pixelSize: 13
                      font.weight: Font.DemiBold
                      elide: Text.ElideRight
                    }

                    Text {
                      text: root.peerDetail(root.openPeer)
                      color: root.subtext
                      font.pixelSize: 10
                    }
                  }

                  // AI summary of this conversation, produced off the UI thread.
                  Rectangle {
                    Layout.preferredWidth: 30
                    Layout.preferredHeight: 30
                    radius: 15
                    color: root.summarising ? root.accent : root.surface

                    Text {
                      anchors.centerIn: parent
                      text: root.summarising ? "…" : "ai"
                      color: root.summarising ? "#1e1e2e" : root.text
                      font.pixelSize: 11
                    }

                    MouseArea {
                      anchors.fill: parent
                      onClicked: root.requestSummary()
                    }
                  }

                  Rectangle {
                    Layout.preferredWidth: 42
                    Layout.preferredHeight: 30
                    radius: 15
                    color: callMouse.pressed ? root.surfaceHover : root.surface

                    Text {
                      anchors.centerIn: parent
                      text: "call"
                      color: root.text
                      font.pixelSize: 11
                    }

                    MouseArea {
                      id: callMouse
                      anchors.fill: parent
                      onClicked: {
                        root.number = root.openPeer
                        root.switchTab("dial")
                        root.dial()
                      }
                    }
                  }
                }

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: Math.min(140, summaryBody.implicitHeight + 16)
                  visible: root.summaryText.length > 0
                  radius: 10
                  color: "#1fa6e3a1"
                  border.width: 1
                  border.color: "#44a6e3a1"

                  Text {
                    id: summaryBody
                    anchors.fill: parent
                    anchors.margins: 7
                    text: root.summaryText
                    color: root.text
                    font.pixelSize: 11
                    wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                    maximumLineCount: 6
                    elide: Text.ElideRight
                  }
                }

                ListView {
                  id: bubbleList
                  Layout.fillWidth: true
                  Layout.fillHeight: true
                  clip: true
                  spacing: 3
                  model: root.threadItems
                  onCountChanged: positionViewAtEnd()

                  // Queued messages, shown until the server answers.
                  footer: Column {
                    width: bubbleList.width
                    spacing: 4

                    Repeater {
                      model: root.pendingSms

                      Item {
                        width: parent.width
                        height: pendingBubble.height + 4

                        Rectangle {
                          id: pendingBubble
                          width: Math.max(pendingLabel.width, pendingTime.implicitWidth) + 20
                          height: pendingLabel.height + pendingTime.height + 18
                          x: parent.width - width
                          radius: 17
                          color: root.accent
                          opacity: 0.6

                          Text {
                            id: pendingLabel
                            x: 10
                            y: 7
                            width: Math.min(implicitWidth, Math.floor(parent.parent.width * 0.72))
                            text: modelData.text
                            color: "#1e1e2e"
                            font.pixelSize: 12
                            wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                          }

                          Text {
                            id: pendingTime
                            anchors.right: parent.right
                            anchors.rightMargin: 10
                            anchors.bottom: parent.bottom
                            anchors.bottomMargin: 4
                            text: "sending…"
                            color: "#35507a"
                            font.pixelSize: 9
                          }
                        }
                      }
                    }
                  }
                  onFooterChanged: positionViewAtEnd()

                  delegate: Item {
                    id: bubbleRow
                    width: ListView.view.width
                    height: (showDay ? 26 : 0) + bubble.height + (grouped ? 3 : 8)
                    readonly property bool showDay: index === 0 ||
                      root.dayKey(modelData.at) !== root.dayKey(root.threadItems[index - 1].at)
                    readonly property bool grouped: !showDay && index > 0 &&
                      root.threadItems[index - 1].dir === modelData.dir
                    readonly property bool out: modelData.dir === "out"

                    Rectangle {
                      id: dayChip
                      visible: bubbleRow.showDay
                      anchors.horizontalCenter: parent.horizontalCenter
                      y: 4
                      width: dayChipLabel.implicitWidth + 18
                      height: 20
                      radius: 10
                      color: root.surface

                      Text {
                        id: dayChipLabel
                        anchors.centerIn: parent
                        text: root.dayLabel(modelData.at)
                        color: root.subtext
                        font.pixelSize: 10
                      }
                    }

                    Rectangle {
                      id: bubble
                      y: bubbleRow.showDay ? 26 : 0
                      width: Math.max(bubbleText.width, bubbleTime.width) + 20
                      height: bubbleText.height + bubbleTime.height + 20
                      x: bubbleRow.out ? bubbleRow.width - width : 0
                      radius: 17
                      color: bubbleRow.out ? root.accent : root.surface

                      Text {
                        id: bubbleText
                        x: 10
                        y: 8
                        width: Math.min(implicitWidth, Math.floor(bubbleRow.width * 0.72))
                        text: modelData.text
                        color: bubbleRow.out ? "#1e1e2e" : root.text
                        font.pixelSize: 12
                        wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                      }

                      Text {
                        id: bubbleTime
                        anchors.right: parent.right
                        anchors.rightMargin: 10
                        anchors.bottom: parent.bottom
                        anchors.bottomMargin: 5
                        text: root.fmtTime(modelData.at) + (bubbleRow.out ? "  ✓" : "")
                        color: bubbleRow.out ? "#35507a" : root.subtext
                        font.pixelSize: 9
                      }
                    }
                  }
                }

                RowLayout {
                  Layout.fillWidth: true
                  spacing: 8

                  Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 40
                    radius: 20
                    color: root.surface
                    border.width: 1
                    border.color: draftInput.activeFocus ? root.accent : "#2a2a3e"

                    TextInput {
                      id: draftInput
                      anchors.fill: parent
                      anchors.leftMargin: 14
                      anchors.rightMargin: 14
                      verticalAlignment: TextInput.AlignVCenter
                      color: root.text
                      font.pixelSize: 13
                      onTextChanged: root.draft = text
                      onAccepted: root.sendSms()

                      Connections {
                        target: root
                        function onDraftChanged() {
                          if (draftInput.text !== root.draft) draftInput.text = root.draft
                        }
                      }
                    }

                    Text {
                      anchors.left: parent.left
                      anchors.leftMargin: 14
                      anchors.verticalCenter: parent.verticalCenter
                      visible: root.draft.length === 0
                      text: "Text message"
                      color: root.subtext
                      font.pixelSize: 13
                    }
                  }

                  Rectangle {
                    Layout.preferredWidth: 40
                    Layout.preferredHeight: 40
                    radius: 20
                    color: sendMouse.pressed ? root.surfaceHover : root.accent

                    Text {
                      anchors.centerIn: parent
                      text: "↑"
                      color: root.surface
                      font.pixelSize: 18
                      font.weight: Font.Bold
                    }

                    MouseArea {
                      id: sendMouse
                      anchors.fill: parent
                      onClicked: root.sendSms()
                    }
                  }
                }
              }
            }

            // --- call history ----------------------------------------------
            ColumnLayout {
              anchors.fill: parent
              spacing: 6
              visible: !root.incoming && root.tab === "calls"

              Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 38
                radius: 11
                color: root.inset
                border.width: 1
                border.color: callFindInput.activeFocus ? root.accent : "#2a2a3e"

                TextInput {
                  id: callFindInput
                  anchors.fill: parent
                  anchors.leftMargin: 10
                  anchors.rightMargin: 10
                  verticalAlignment: TextInput.AlignVCenter
                  color: root.text
                  font.pixelSize: 12
                  onTextChanged: {
                    root.callFind = text
                    findTimer.restart()
                  }
                  onAccepted: {
                    findTimer.stop()
                    root.refreshCalls()
                  }
                }

                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: 10
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.callFind.length === 0
                  text: "find in calls"
                  color: root.subtext
                  font.pixelSize: 12
                }
              }

              ListView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                spacing: 4
                model: root.history

                delegate: Rectangle {
                  width: ListView.view.width
                  // The transcript folds out under the row, so the row grows by
                  // however tall the wrapped text is.
                  height: 46 + (modelData.summary.length > 0 ? 16 : 0)
                    + ((modelData.talk || "").length > 0 ? 14 : 0)
                    + (modelData.turns !== null && modelData.turns !== undefined ? 14 : 0)
                    + (String(modelData.match || "").length > 0 ? 14 : 0)
                    + (callTranscript.visible ? callTranscript.implicitHeight + 6 : 0)
                  radius: 10
                  color: root.surface

                  ColumnLayout {
                    id: historyColumn
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    anchors.topMargin: 6
                    spacing: 2

                    RowLayout {
                      Layout.fillWidth: true
                      spacing: 6

                      Text {
                        text: modelData.dir === "in" ? "in " : "out"
                        color: modelData.dir === "in" ? root.green : root.subtext
                        font.pixelSize: 10
                        font.family: "monospace"
                      }

                      Text {
                        Layout.fillWidth: true
                        text: modelData.peer
                        color: root.text
                        font.pixelSize: 13
                        font.family: "monospace"
                        elide: Text.ElideRight
                      }

                      Text {
                        text: modelData.status
                        color: modelData.status === "answered" ? root.subtext : root.red
                        font.pixelSize: 10
                      }

                      Text {
                        text: root.fmtDay(modelData.at)
                        color: root.subtext
                        font.pixelSize: 10
                        font.family: "monospace"
                      }
                    }

                    Text {
                      Layout.fillWidth: true
                      visible: modelData.summary.length > 0
                      text: modelData.summary
                      color: root.subtext
                      font.pixelSize: 10
                      elide: Text.ElideRight
                    }

                    // Who spoke for how long, read from the stored transcript.
                    Text {
                      Layout.fillWidth: true
                      visible: (modelData.talk || "").length > 0
                      text: "talk " + (modelData.talk || "")
                      color: root.subtext
                      font.pixelSize: 10
                      font.family: "monospace"
                      elide: Text.ElideRight
                    }

                    // How many turns the transcript was cut into: the number
                    // of transcriber runs it cost.
                    Text {
                      Layout.fillWidth: true
                      visible: modelData.turns !== null && modelData.turns !== undefined
                      text: modelData.turns + " turns"
                      color: root.subtext
                      font.pixelSize: 10
                      font.family: "monospace"
                      elide: Text.ElideRight
                    }

                    // Why the row is in a filtered list: the line of the
                    // summary or the stored transcript that held the words,
                    // with those words marked. Rich text cannot elide, so a
                    // line too long for the row is clipped instead.
                    Text {
                      Layout.fillWidth: true
                      visible: String(modelData.match || "").length > 0
                      text: root.markWords("match: " + (modelData.match || ""), root.callFind)
                      textFormat: Text.RichText
                      color: root.subtext
                      font.pixelSize: 10
                      font.family: "monospace"
                      clip: true
                    }
                  }

                  // What was said, read back out of calls.jsonl by the dialer:
                  // opening a row never runs a model or asks for a key.
                  Text {
                    id: callTranscript
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: historyColumn.bottom
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    anchors.topMargin: 4
                    visible: root.openCall.length > 0
                      && String(modelData.id || "") === root.openCall
                    text: root.callText
                    color: root.subtext
                    font.pixelSize: 10
                    font.family: "monospace"
                    wrapMode: Text.Wrap
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.toggleCall(modelData.id)
                  }
                }
              }
            }

            Text {
              anchors.centerIn: parent
              visible: !root.incoming && root.tab === "calls" && root.history.length === 0
              text: root.callFind.trim().length > 0 ? "no calls match" : "no calls yet"
              color: root.subtext
              font.pixelSize: 11
            }

            // Typing asks the dialer once per pause, not once per key.
            Timer {
              id: findTimer
              interval: 200
              repeat: false
              onTriggered: root.refreshCalls()
            }

            // --- setup ------------------------------------------------------
            //
            // The whole working configuration. Saving rewrites the file and
            // restarts the dialer child, so server, account and audio changes
            // all take effect together.
            Flickable {
              id: setupView
              anchors.fill: parent
              visible: !root.incoming && root.tab === "setup"
              clip: true
              contentWidth: width
              contentHeight: setupColumn.implicitHeight
              boundsBehavior: Flickable.StopAtBounds

              ColumnLayout {
                id: setupColumn
                width: setupView.width
                spacing: 8

                Text {
                  Layout.fillWidth: true
                  text: root.settingsLoaded
                    ? "saved to " + root.configPath
                    : "reading configuration..."
                  color: root.subtext
                  font.pixelSize: 10
                  elide: Text.ElideMiddle
                }

                Text {
                  Layout.fillWidth: true
                  Layout.bottomMargin: 8
                  text: "Saving rewrites the config file and reconnects with the new settings, so it ends any call in progress."
                  color: root.subtext
                  font.pixelSize: 10
                  wrapMode: Text.WordWrap
                }

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 30
                  radius: 9
                  color: root.accent

                  Text {
                    anchors.centerIn: parent
                    text: "save and reconnect"
                    color: root.bg
                    font.pixelSize: 11
                    font.weight: Font.DemiBold
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.saveSettings()
                  }
                }

                // Records the configured microphone for a second and prints
                // what came back, so a silent or wrong device is found here
                // rather than in a transcript missing one side.
                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 26
                  radius: 8
                  color: root.inset

                  Text {
                    anchors.centerIn: parent
                    text: root.probing ? "recording..." : "test microphone"
                    color: root.text
                    font.pixelSize: 10
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.probeMicrophone()
                  }
                }

                Text {
                  Layout.fillWidth: true
                  visible: root.probeText.length > 0
                  text: root.probeText
                  color: root.subtext
                  font.pixelSize: 10
                  wrapMode: Text.WordWrap
                }


                Repeater {
                  model: root.settingRows

                  ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 4

                    Text {
                      Layout.fillWidth: true
                      visible: modelData.section !== undefined
                      text: modelData.section || ""
                      color: root.accent
                      font.pixelSize: 10
                      font.weight: Font.DemiBold
                    }

                    RowLayout {
                      Layout.fillWidth: true
                      visible: modelData.section === undefined
                      spacing: 8

                      Text {
                        Layout.preferredWidth: 112
                        text: modelData.label || ""
                        color: root.subtext
                        font.pixelSize: 11
                        elide: Text.ElideRight
                      }

                      // Free text and numbers.
                      Rectangle {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 24
                        visible: modelData.kind === "text" || modelData.kind === "number"
                        radius: 7
                        color: root.inset
                        border.width: 1
                        border.color: "#2a2a3e"

                        TextInput {
                          id: setupInput
                          anchors.fill: parent
                          anchors.leftMargin: 8
                          anchors.rightMargin: 8
                          verticalAlignment: TextInput.AlignVCenter
                          color: root.text
                          font.pixelSize: 11
                          selectByMouse: true
                          echoMode: modelData.secret ? TextInput.Password : TextInput.Normal
                          inputMethodHints: modelData.kind === "number"
                            ? Qt.ImhDigitsOnly : Qt.ImhNone

                          // Filled once from the dialer and then edited in
                          // place: no binding back to the map, so typing never
                          // fights a property update.
                          property string fieldKey: modelData.key || ""
                          Component.onCompleted: text = root.settingValue(fieldKey)
                          Connections {
                            target: root
                            function onSettingsGenerationChanged() {
                              setupInput.text = root.settingValue(setupInput.fieldKey)
                            }
                            // The device picker below writes the same setting;
                            // typing already matches, so this only fires then.
                            function onSettingsValuesChanged() {
                              if (setupInput.text !== root.settingValue(setupInput.fieldKey))
                                setupInput.text = root.settingValue(setupInput.fieldKey)
                            }
                          }
                          onTextChanged: {
                            if (root.settingValue(fieldKey) !== text)
                              root.setSetting(fieldKey, text)
                          }
                        }
                      }

                      // on / off.
                      Rectangle {
                        Layout.preferredWidth: 52
                        Layout.preferredHeight: 24
                        visible: modelData.kind === "bool"
                        radius: 7
                        color: root.settingValue(modelData.key) === "true"
                          ? root.accent : root.surface
                        border.width: 1
                        border.color: "#2a2a3e"

                        Text {
                          anchors.centerIn: parent
                          text: root.settingValue(modelData.key) === "true" ? "on" : "off"
                          color: root.settingValue(modelData.key) === "true"
                            ? root.bg : root.subtext
                          font.pixelSize: 10
                        }

                        MouseArea {
                          anchors.fill: parent
                          cursorShape: Qt.PointingHandCursor
                          onClicked: root.toggleSetting(modelData.key)
                        }
                      }

                      // Cycle through the allowed values.
                      Rectangle {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 24
                        visible: modelData.kind === "choice"
                        radius: 7
                        color: root.surface
                        border.width: 1
                        border.color: "#2a2a3e"

                        Text {
                          anchors.centerIn: parent
                          text: root.settingValue(modelData.key) || "?"
                          color: root.text
                          font.pixelSize: 10
                          font.family: "monospace"
                        }

                        MouseArea {
                          anchors.fill: parent
                          cursorShape: Qt.PointingHandCursor
                          onClicked: root.cycleSetting(modelData.key, modelData.choices)
                        }
                      }
                    }

                    // Detected audio nodes; clicking one fills the field.
                    ColumnLayout {
                      id: deviceList
                      Layout.fillWidth: true
                      Layout.leftMargin: 120
                      spacing: 2
                      visible: modelData.devices !== undefined

                      readonly property string fieldKey: modelData.key || ""
                      readonly property var options: root.deviceChoices(modelData.devices)

                      Repeater {
                        model: deviceList.options

                        Rectangle {
                          Layout.fillWidth: true
                          Layout.preferredHeight: 21
                          radius: 6
                          color: root.settingValue(deviceList.fieldKey) === modelData.name
                            ? root.accent : root.inset
                          border.width: 1
                          border.color: "#2a2a3e"

                          Text {
                            anchors.fill: parent
                            anchors.leftMargin: 7
                            anchors.rightMargin: 7
                            verticalAlignment: Text.AlignVCenter
                            elide: Text.ElideRight
                            text: modelData.description || modelData.name || "system default"
                            color: root.settingValue(deviceList.fieldKey) === modelData.name
                              ? root.bg : root.text
                            font.pixelSize: 10
                          }

                          MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.setSetting(deviceList.fieldKey, modelData.name)
                          }
                        }
                      }
                    }
                  }
                }

              }
            }

            // --- incoming call ---------------------------------------------
            ColumnLayout {
              anchors.fill: parent
              spacing: 14
              visible: root.incoming

              Item {
                Layout.fillHeight: true
              }

              Text {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                text: "incoming call"
                color: root.subtext
                font.pixelSize: 12
                font.letterSpacing: 1
              }

              Text {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                text: root.caller
                color: root.text
                font.pixelSize: 26
                font.family: "monospace"
                elide: Text.ElideRight
              }

              Item {
                Layout.fillHeight: true
              }

              RowLayout {
                Layout.fillWidth: true
                spacing: 10

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 46
                  radius: 12
                  color: root.red

                  Text {
                    anchors.centerIn: parent
                    text: "decline"
                    color: "#1e1e2e"
                    font.pixelSize: 13
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: {
                      root.send("decline")
                      root.incoming = false
                    }
                  }
                }

                Rectangle {
                  Layout.fillWidth: true
                  Layout.preferredHeight: 46
                  radius: 12
                  color: root.green

                  Text {
                    anchors.centerIn: parent
                    text: "answer"
                    color: "#1e1e2e"
                    font.pixelSize: 13
                    font.weight: Font.DemiBold
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: {
                      root.send("answer")
                      root.incoming = false
                    }
                  }
                }
              }
            }
          }

          // Footer: call detail, or plain account state.
          RowLayout {
            Layout.fillWidth: true
            spacing: 8

            Text {
              text: root.inCall
                ? (root.peer + "  " + root.clock(root.duration)
                   + (root.held ? "  held" : "")
                   + (root.muted ? "  muted" : "")
                   + (root.recording ? "  rec" : "")
                   + (root.parked.length > 0 ? "  waiting " + root.parked : ""))
                : (root.dialing ? "calling " + root.peer + "..." : (root.callState === "ringing_in" ? "ringing" : "ready"))
              color: root.subtext
              font.pixelSize: 11
              font.family: "monospace"
              elide: Text.ElideRight
              Layout.fillWidth: true
            }

            Text {
              visible: root.unread > 0
              text: root.unread + " unread"
              color: root.accent
              font.pixelSize: 11
            }
          }
        }
      }
    }
  }
}
