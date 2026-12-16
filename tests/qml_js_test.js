#!/usr/bin/env node
// Checks the QML panel's JavaScript without a QML runtime.
//
//   node tests/qml_js_test.js
//
// `gui/shell.qml` keeps its logic in functions on the root item and hands them
// whatever the shell and the dialer provide. This lifts every one of those
// functions out of the file and runs it with a stub `proc`, `Qt` and the root
// properties, so what the panel sends, what it does with each line the dialer
// writes, and how it formats a call can be checked on a machine with no
// Quickshell. The property assignments work because the functions are evaluated
// inside `with (scope)`: an assignment to `notice` lands on the stub, and reads
// of `inCall` go through a getter that follows `callState` the way the binding
// does. `tests/gui_smoke.sh` drives the real panel over a display; it needs
// Quickshell and a session, which is why the logic is also checked here.
"use strict";

const fs = require("fs");
const path = require("path");

let pass = 0;
let fail = 0;

function check(label, ok, detail) {
  if (ok) {
    pass += 1;
    console.log("  PASS  " + label);
  } else {
    fail += 1;
    console.log("  FAIL  " + label + (detail ? " (" + detail + ")" : ""));
  }
}

const qmlPath = path.join(__dirname, "..", "gui", "shell.qml");
const qml = fs.readFileSync(qmlPath, "utf8");

// The root item's functions are the ones indented by exactly two spaces; the
// handlers inside the items below are indented further and stay out.
function matchBrace(text, open) {
  let depth = 0;
  for (let i = open; i < text.length; i += 1) {
    const c = text[i];
    if (c === "/" && text[i + 1] === "/") {
      const nl = text.indexOf("\n", i);
      if (nl < 0) break;
      i = nl;
      continue;
    }
    if (c === "/" && text[i + 1] === "*") {
      const end = text.indexOf("*/", i + 2);
      if (end < 0) throw new Error("unterminated comment");
      i = end + 1;
      continue;
    }
    // A slash after an operator or an opening bracket starts a regular
    // expression, not a division; skipping the literal keeps a quote inside it
    // (`replace(/"/g, ...)`) from looking like a string.
    if (c === "/" && text[i + 1] !== "/" && text[i + 1] !== "*") {
      let back = i - 1;
      while (back >= 0 && /\s/.test(text[back])) back -= 1;
      if (back < 0 || "(,=:[!&|?{};".includes(text[back])) {
        i += 1;
        let inClass = false;
        while (i < text.length) {
          const ch = text[i];
          if (ch === "\\") {
            i += 2;
            continue;
          }
          if (ch === "[") inClass = true;
          else if (ch === "]") inClass = false;
          else if (ch === "/" && !inClass) break;
          i += 1;
        }
        continue;
      }
    }
    if (c === '"' || c === "'" || c === "`") {
      i += 1;
      while (i < text.length && text[i] !== c) {
        if (text[i] === "\\") i += 1;
        i += 1;
      }
      continue;
    }
    if (c === "{") depth += 1;
    else if (c === "}") {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  throw new Error("unbalanced braces");
}

function extractFunctions(text) {
  const found = [];
  const re = /^ {2}function (\w+)\s*\(/gm;
  let m;
  while ((m = re.exec(text)) !== null) {
    const open = text.indexOf("{", m.index + m[0].length);
    if (open < 0) throw new Error("no body for " + m[1]);
    const close = matchBrace(text, open);
    found.push({ name: m[1], source: text.slice(m.index, close + 1), line: text.slice(0, m.index).split("\n").length });
  }
  return found;
}

const functions = extractFunctions(qml);

console.log("== the QML panel's script parses ==");
check("the root functions are found", functions.length >= 35, `${functions.length} found`);
check(
  "none of them is a nested item's handler",
  functions.every((f) => f.source.split("\n")[0].startsWith("  function ")),
  "an indented handler was lifted",
);

const expected = [
  "send", "escapeHtml", "markWords", "settingValue", "deviceChoices", "setSetting",
  "toggleSetting", "cycleSetting", "saveSettings", "probeMicrophone", "quitPanel",
  "historyCommand", "refreshCalls", "threadsCommand", "refreshThreads", "refresh",
  "switchTab", "press", "backspace", "dial", "hangup", "swapCalls", "transferCall",
  "toggleCall", "saveDraft", "closeThread", "openThread", "startCompose", "composeMatches",
  "resolveComposed", "openComposed", "sendSms", "dropPending", "requestSummary", "clock",
  "fmtTime", "fmtDay", "fmtListTime", "dayKey", "dayLabel", "peerName", "peerInitial",
  "peerDetail", "draftPreview", "avatarColor",
  "fmtDuration", "clampPanelX", "clampPanelY", "loadPanelPosition",
  "savePanelPosition", "commitPanelPosition", "handleLine", "dialerStarted",
  "dialerStopped",
];
const names = new Set(functions.map((f) => f.name));
const missing = expected.filter((n) => !names.has(n));
check(`${expected.length} known functions are all present`, missing.length === 0, "missing " + missing.join(", "));

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const pad = (n) => (n < 10 ? "0" : "") + n;
const Qt = {
  formatTime(date) {
    return pad(date.getHours()) + ":" + pad(date.getMinutes());
  },
  formatDate(date) {
    return MONTHS[date.getMonth()] + " " + date.getDate();
  },
};

function makeScope() {
  const logged = [];
  const proc = {
    running: true,
    written: [],
    write(text) {
      proc.written.push(text);
    },
  };
  const scope = {
    // Root properties, as the QML declares them.
    registered: false,
    callState: "idle",
    peer: "",
    duration: 0,
    muted: false,
    held: false,
    recording: false,
    unread: 0,
    incoming: false,
    waiting: false,
    caller: "",
    parked: "",
    transferTo: "",
    number: "",
    notice: "",
    account: "",
    domain: "",
    panelX: 24,
    panelY: 24,
    panelPositionLoaded: false,
    tab: "dial",
    search: "",
    contactsList: [],
    threads: [],
    history: [],
    callFind: "",
    threadFind: "",
    openPeer: "",
    threadItems: [],
    draft: "",
    drafts: {},
    composing: false,
    composePeer: "",
    composeSuggestions: [],
    restarts: 0,
    quitting: false,
    pendingSms: [],
    syncing: false,
    summarising: false,
    summaryText: "",
    probing: false,
    probeText: "",
    openCall: "",
    callText: "",
    settingsValues: {},
    settingsGeneration: 0,
    settingsLoaded: false,
    configPath: "",
    captureDevices: [],
    playbackDevices: [],
    reloading: false,
    // What the shell and the dialer hand the panel.
    proc,
    binPath: "/opt/voipdialer/bin/voipdialer",
    Qt,
    root: { accent: "#89b4fa" },
    window: { width: 1920, height: 1080 },
    card: { width: 360, height: 520 },
    panelPositionFile: {
      written: [],
      setText(text) {
        this.written.push(text);
      },
    },
    bubbleList: {
      ends: 0,
      positionViewAtEnd() {
        this.ends += 1;
      },
    },
    quitTimer: {
      restarts: 0,
      restart() {
        this.restarts += 1;
      },
    },
    restartTimer: {
      starts: 0,
      restart() {
        this.starts += 1;
      },
    },
    healthyTimer: {
      starts: 0,
      stops: 0,
      restart() {
        this.starts += 1;
      },
      stop() {
        this.stops += 1;
      },
    },
    console: {
      log(...args) {
        logged.push(args.join(" "));
      },
    },
    logged,
  };
  // The derived properties the QML declares `readonly property bool` from
  // callState, so that a function under test reads them the way a binding does.
  Object.defineProperty(scope, "inCall", {
    get() {
      return this.callState === "active";
    },
  });
  Object.defineProperty(scope, "dialing", {
    get() {
      return this.callState === "dialing" || this.callState === "ringing_out";
    },
  });
  Object.defineProperty(scope, "busy", {
    get() {
      return this.callState !== "idle";
    },
  });
  return scope;
}

function build(scope) {
  const body =
    "var __api = {};\nwith (__scope) {\n" +
    functions.map((f) => `__api.${f.name} = ${f.source};`).join("\n") +
    "\n}\nreturn __api;";
  const api = new Function("__scope", body)(scope);
  for (const name of Object.keys(api)) scope[name] = api[name];
  return api;
}

let scope;
let api;
function fresh() {
  scope = makeScope();
  api = build(scope);
  return { s: scope, api };
}

// Every command the panel has written since the last call, minus the newline.
function written() {
  const out = scope.proc.written.map((w) => w.replace(/\n$/, ""));
  scope.proc.written.length = 0;
  return out;
}

try {
  fresh();
  check("every root function evaluates", Object.keys(api).length === functions.length, `${Object.keys(api).length} of ${functions.length}`);
} catch (e) {
  check("every root function evaluates", false, e.message);
  fresh();
}

console.log("== escaping and marked words ==");
fresh();
check("markup is escaped", api.escapeHtml('<b>&"') === "&lt;b&gt;&amp;&quot;", api.escapeHtml('<b>&"'));
check("a quote in a transcript stays text", api.escapeHtml("it's") === "it's", api.escapeHtml("it's"));

const marked = api.markWords("the quick brown fox", "quick fox");
check("a matched word is wrapped", marked.includes("<b>quick</b>") && marked.includes("<b>fox</b>"), marked);
check("the accent colour is the panel's", marked.includes('color="#89b4fa"'), marked);
check("the rest of the line is untouched", marked.startsWith("the ") && marked.endsWith(" fox") === false, marked);
check("a missing word leaves the line plain", api.markWords("hello there", "nobody") === "hello there", api.markWords("hello there", "nobody"));
check("an empty query leaves the line plain", api.markWords("hello", "") === "hello", api.markWords("hello", ""));
check(
  "every occurrence is marked",
  (api.markWords("a a a", "a").match(/<b>a<\/b>/g) || []).length === 3,
  api.markWords("a a a", "a"),
);
check("a match is case-insensitive but keeps the text", api.markWords("CALL Bob", "call").includes("<b>CALL</b>"), api.markWords("CALL Bob", "call"));
check("a query with words either side of a space still marks both", (api.markWords("one two", " two ").match(/<b>/g) || []).length === 1, api.markWords("one two", " two "));
check(
  "escaped transcript text cannot break the markup",
  api.markWords("<script>x</script>", "x").includes("&lt;script&gt;") && api.markWords("<script>x</script>", "x").includes("<b>x</b>"),
  api.markWords("<script>x</script>", "x"),
);

console.log("== clocks and durations ==");
fresh();
check("a call under a minute is mm:ss", api.clock(5) === "00:05", api.clock(5));
check("a call over a minute is mm:ss", api.clock(90) === "01:30", api.clock(90));
check("an hour of talk keeps counting minutes", api.clock(3661) === "61:01", api.clock(3661));
check("a duration reads in words", api.fmtDuration(90) === "1m 30s", api.fmtDuration(90));
check("a zero duration is blank", api.fmtDuration(0) === "", api.fmtDuration(0));
check("an unknown time is blank", api.fmtTime(0) === "", api.fmtTime(0));
const at = new Date(2026, 11, 14, 9, 5, 0).getTime();
check("a time is hh:mm", api.fmtTime(at) === "09:05", api.fmtTime(at));
const now = new Date(2026, 11, 14, 9, 5, 0).getTime();
const realDate = global.Date;
global.Date = class extends realDate {
  constructor(...args) {
    if (args.length === 0) super(now);
    else super(...args);
  }
};
check("today shows only the time", api.fmtDay(now) === "09:05", api.fmtDay(now));
check("an older day shows the date too", api.fmtDay(at - 86400000 * 3) === "Dec 11 09:05", api.fmtDay(at - 86400000 * 3));
check("a conversation from today shows the time", api.fmtListTime(now) === "09:05", api.fmtListTime(now));
check("a conversation from yesterday says so", api.fmtListTime(now - 86400000) === "Yesterday", api.fmtListTime(now - 86400000));
check("an older conversation shows the date", api.fmtListTime(now - 86400000 * 3) === "Dec 11", api.fmtListTime(now - 86400000 * 3));
check("today's messages share a day separator label", api.dayLabel(now) === "Today", api.dayLabel(now));
check("yesterday's messages get their own label", api.dayLabel(now - 86400000) === "Yesterday", api.dayLabel(now - 86400000));
check("two messages on one day share a day key", api.dayKey(now) === api.dayKey(now + 3600000), api.dayKey(now));
global.Date = realDate;

console.log("== chat avatars and names ==");
fresh();
scope.contactsList = [{ name: "alice smith", number: "101" }];
check("a peer name comes from the phone book", api.peerName("101") === "alice smith", api.peerName("101"));
check("an unknown peer stays its number", api.peerName("202") === "202", api.peerName("202"));
check("the avatar initial is the first letter", api.peerInitial("101") === "A", api.peerInitial("101"));
check("an avatar color is stable for a peer", api.avatarColor("101") === api.avatarColor("101"), api.avatarColor("101"));
check("an empty peer still gets an avatar initial", api.peerInitial("") === "#", api.peerInitial(""));


console.log("== the settings form ==");
fresh();
scope.settingsValues = { "server.host": "10.0.0.1", "audio.enabled": "true", "server.port": 5060 };
check("a setting reads back as text", api.settingValue("server.host") === "10.0.0.1", api.settingValue("server.host"));
check("a numeric setting reads back as text", api.settingValue("server.port") === "5060", api.settingValue("server.port"));
check("an unset setting is empty", api.settingValue("ai.model") === "", api.settingValue("ai.model"));

scope.captureDevices = [{ name: "mic", description: "Built-in" }];
scope.playbackDevices = [{ name: "spk", description: "Speakers" }];
const caps = api.deviceChoices("capture");
check("the capture picker starts with the system default", caps[0].name === "" && caps[0].description === "system default", JSON.stringify(caps));
check("and then the detected microphones", caps.length === 2 && caps[1].name === "mic", JSON.stringify(caps));
check("the playback picker lists outputs", api.deviceChoices("playback")[1].name === "spk", JSON.stringify(api.deviceChoices("playback")));

const before = scope.settingsValues;
api.setSetting("ai.model", "small");
check("a setting is saved", scope.settingsValues["ai.model"] === "small", JSON.stringify(scope.settingsValues));
check("the old map is left alone", before["ai.model"] === undefined && before !== scope.settingsValues);
check("an untouched setting survives the edit", scope.settingsValues["server.host"] === "10.0.0.1");

api.toggleSetting("audio.enabled");
check("a true checkbox turns false", scope.settingsValues["audio.enabled"] === "false", scope.settingsValues["audio.enabled"]);
api.toggleSetting("audio.enabled");
check("and back again", scope.settingsValues["audio.enabled"] === "true", scope.settingsValues["audio.enabled"]);
api.toggleSetting("dial.ringback");
check("an unset checkbox turns true", scope.settingsValues["dial.ringback"] === "true", scope.settingsValues["dial.ringback"]);

const transports = ["udp", "tcp", "tls"];
scope.settingsValues["server.transport"] = "udp";
api.cycleSetting("server.transport", transports);
check("a choice moves to the next value", scope.settingsValues["server.transport"] === "tcp", scope.settingsValues["server.transport"]);
scope.settingsValues["server.transport"] = "tls";
api.cycleSetting("server.transport", transports);
check("and wraps at the end", scope.settingsValues["server.transport"] === "udp", scope.settingsValues["server.transport"]);
scope.settingsValues["server.transport"] = "";
api.cycleSetting("server.transport", transports);
check("an unknown value starts the list", scope.settingsValues["server.transport"] === "udp", scope.settingsValues["server.transport"]);

scope.settingsLoaded = false;
api.saveSettings();
check("nothing is saved before the settings arrive", written().length === 0);
scope.settingsLoaded = true;
api.saveSettings();
check("saving sends the whole map", written()[0] === "save-settings " + JSON.stringify(scope.settingsValues), written()[0]);
check("and says so", scope.notice === "saving settings...", scope.notice);

console.log("== the dial pad ==");
fresh();
api.press("1");
api.press("2");
api.press("#");
check("digits build the number", scope.number === "12#", scope.number);
api.backspace();
check("backspace drops the last one", scope.number === "12", scope.number);
check("nothing is sent while dialling", written().length === 0);
api.dial();
check("dial sends the number", written()[0] === "call 12", written()[0]);

scope.number = "";
api.dial();
check("an empty number is not called", written().length === 0);
api.backspace();
check("backspace on an empty number is harmless", scope.number === "", scope.number);

fresh();
scope.callState = "active";
api.press("5");
check("in a call a key is a tone, not a digit", written()[0] === "dtmf 5", written()[0]);
check("and the number field is untouched", scope.number === "", scope.number);

api.hangup();
api.swapCalls();
check("hangup and swap are commands", written().join(",") === "hangup,swap", written().join(","));

scope.transferTo = " 200 ";
api.transferCall();
check("a transfer is trimmed and sent", written()[0] === "transfer 200", written()[0]);
check("and the field is cleared", scope.transferTo === "", scope.transferTo);
api.transferCall();
check("an empty transfer is not sent", written().length === 0);

console.log("== tabs and refreshes ==");
fresh();
api.switchTab("dial");
check("the dial tab asks for nothing", scope.tab === "dial" && written().length === 0, scope.tab);
api.switchTab("setup");
check("the setup tab asks for the settings", written().join(",") === "settings", written().join(","));
api.switchTab("calls");
check("a data tab refreshes everything", written().join(",") === "contacts,threads,history", written().join(","));

api.refresh();
check("refresh asks for contacts, threads and history", written().join(",") === "contacts,threads,history", written().join(","));
scope.callFind = "  bob ";
api.refreshCalls();
check("a calls search goes with the history request", written()[0] === "history 20 bob", written()[0]);
scope.callFind = "";
api.refreshCalls();
check("a plain calls tab asks for the last calls", written()[0] === "history", written()[0]);
scope.threadFind = " alice ";
api.refreshThreads();
check("an inbox search goes with the threads request", written()[0] === "threads alice", written()[0]);

// `send` is the one place a command reaches the dialer, so a stopped dialer
// must swallow it rather than throw.
fresh();
scope.proc.running = false;
api.refresh();
check("a stopped dialer is not written to", written().length === 0);
scope.proc.running = true;
api.refresh();
check("a running dialer gets the commands", written().length === 3, String(written().length));

console.log("== threads, messages and summaries ==");
fresh();
scope.contactsList = [
  { name: "Alice Smith", number: "101" },
  { name: "Bob", number: "202" },
];
check("a contact name resolves to its number", api.resolveComposed("  alice smith ") === "101", api.resolveComposed("  alice smith "));
check("a typed number resolves to itself", api.resolveComposed(" 202 ") === "202", api.resolveComposed(" 202 "));
check("an unknown peer is used as typed", api.resolveComposed(" 5551234 ") === "5551234", api.resolveComposed(" 5551234 "));
check(
  "new-message suggestions match names and numbers",
  api.composeMatches("  ALI ").length === 1 && api.composeMatches("  ALI ")[0].number === "101" &&
    api.composeMatches("20")[0].number === "202" && api.composeMatches("").length === 0,
  JSON.stringify(api.composeMatches("  ALI ")),
);
scope.contactsList = Array.from({ length: 20 }, (_, i) => ({ name: "Test " + i, number: "70" + i }));
check("the suggestion list stops at six", api.composeMatches("test").length === 6, String(api.composeMatches("test").length));
scope.contactsList = [
  { name: "Alice Smith", number: "101" },
  { name: "Bob", number: "202" },
];
check("a known contact's thread header shows its number", api.peerDetail("101") === "101", api.peerDetail("101"));
check("an unknown peer keeps the text message subtitle", api.peerDetail("999") === "text message", api.peerDetail("999"));

// Drafts belong to one conversation, not to the composer as a whole.
scope.openPeer = "101";
scope.draft = "half written";
api.openThread("202");
check("leaving a conversation keeps its draft", scope.drafts["101"] === "half written" && scope.draft === "", `drafts=${JSON.stringify(scope.drafts)} draft=${scope.draft}`);
check("the conversation list previews that draft", api.draftPreview("202", "old") === "old" && api.draftPreview("101", "old") === "Draft: half written", api.draftPreview("101", "old"));
scope.draft = "to bob";
api.openThread("101");
check("returning brings the saved draft back", scope.drafts["202"] === "to bob" && scope.draft === "half written", `drafts=${JSON.stringify(scope.drafts)} draft=${scope.draft}`);
api.closeThread();
check("closing a thread stores its draft and clears the composer", scope.openPeer === "" && scope.draft === "" && scope.drafts["101"] === "half written", `open=${scope.openPeer} draft=${scope.draft}`);
check("opening and closing drafts asked for those threads", written().join(",") === "thread 202,thread 101", written().join(","));
scope.drafts = {};
api.startCompose();
check("starting a new message resets suggestions", scope.composing === true && scope.composeSuggestions.length === 0 && scope.composePeer === "", scope.composePeer);

scope.composing = true;
scope.composePeer = "";
api.openComposed();
check("an empty composer opens nothing", written().length === 0 && scope.openPeer === "", scope.openPeer);
scope.composePeer = "Alice Smith";
scope.composing = true;
api.openComposed();
check("a composed name opens the thread under its number", scope.openPeer === "101", scope.openPeer);
check("and is no longer composing", scope.composing === false);
check("opening a thread asks for it", written()[0] === "thread 101", written()[0]);

scope.draft = "on my way";
api.sendSms();
check("a message is sent", written()[0] === "sms 101 on my way", written()[0]);
check("it shows as pending until the dialer answers", scope.pendingSms.length === 1 && scope.pendingSms[0].text === "on my way", JSON.stringify(scope.pendingSms));
check("the draft is cleared", scope.draft === "" && !scope.drafts["101"], `${scope.draft} ${JSON.stringify(scope.drafts)}`);
check("the list scrolls to the new bubble", scope.bubbleList.ends === 1, String(scope.bubbleList.ends));

api.sendSms();
check("an empty draft sends nothing", written().length === 0);
api.dropPending("on my way");
check("an answered message stops being pending", scope.pendingSms.length === 0, JSON.stringify(scope.pendingSms));

api.openThread("202");
check("a new thread clears the old one", scope.threadItems.length === 0 && scope.summaryText === "" && scope.pendingSms.length === 0);
check("and its draft stays", scope.draft === "", scope.draft);
check("the new thread is asked for", written()[0] === "thread 202");

scope.summarising = false;
api.requestSummary();
check("a summary is requested", written()[0] === "summary 202", written()[0]);
check("and the panel says it is working", scope.notice === "summarising 202...", scope.notice);
api.requestSummary();
check("a second request is ignored while one runs", written().length === 0);

api.startCompose();
check("composing starts with an empty peer", scope.composing === true && scope.composePeer === "");

console.log("== the calls list ==");
fresh();
api.toggleCall("77");
check("opening a call asks for its transcript", written()[0] === "transcript 77", written()[0]);
check("and shows it is loading", scope.openCall === "77" && scope.callText === "loading...", scope.callText);
api.toggleCall("77");
check("clicking it again closes it", scope.openCall === "" && scope.callText === "", scope.openCall);
check("closing sends nothing", written().length === 0);
api.toggleCall();
check("an id-less row toggles nothing harmful", scope.openCall === "", scope.openCall);

console.log("== the dialer process coming and going ==");
fresh();
api.dialerStarted();
check("a dialer that comes up is asked for everything", written().join(",") === "contacts,threads,history", written().join(","));
check("and the restart budget starts refilling", scope.healthyTimer.starts === 1, String(scope.healthyTimer.starts));

fresh();
scope.registered = true;
scope.callState = "active";
scope.incoming = true;
api.dialerStopped();
check(
  "a stopped dialer is no longer shown as up",
  scope.registered === false && scope.callState === "idle" && scope.incoming === false,
  `${scope.registered}/${scope.callState}/${scope.incoming}`,
);
check("the health timer stops with it", scope.healthyTimer.stops === 1, String(scope.healthyTimer.stops));
check("the first stop is retried", scope.restarts === 1 && scope.restartTimer.starts === 1, String(scope.restarts));
check("and says so", scope.notice === "dialer stopped - restarting", scope.notice);

fresh();
scope.quitting = true;
scope.restarts = 2;
scope.notice = "sentinel";
api.dialerStopped();
check("a panel that is quitting does not restart the dialer", scope.restartTimer.starts === 0 && scope.restarts === 2, String(scope.restarts));
check("and leaves its notice alone", scope.notice === "sentinel", scope.notice);

fresh();
scope.reloading = true;
scope.restarts = 4;
scope.notice = "sentinel";
api.dialerStopped();
check("a restart after a save is not a crash", scope.restarts === 0 && scope.restartTimer.starts === 1, String(scope.restarts));
check("its flag is cleared", scope.reloading === false && scope.notice === "sentinel", scope.notice);

fresh();
for (let i = 0; i < 5; i += 1) api.dialerStopped();
check("five stops in a row are five retries", scope.restarts === 5 && scope.restartTimer.starts === 5, `${scope.restarts}/${scope.restartTimer.starts}`);
api.dialerStopped();
check("the sixth is what stops the loop", scope.restartTimer.starts === 5, String(scope.restartTimer.starts));
check(
  "and the panel names the binary it gave up on",
  scope.notice === "dialer keeps exiting - gave up (/opt/voipdialer/bin/voipdialer)",
  scope.notice,
);
check(
  "the process handler still calls both",
  qml.includes("onRunningChanged: running ? root.dialerStarted() : root.dialerStopped()"),
  "the handler no longer wires the two functions",
);

console.log("== the microphone probe and quitting ==");
fresh();
api.probeMicrophone();
check("the probe is a command", written()[0] === "probe", written()[0]);
check("and is marked as running", scope.probing === true);
check("it records nothing from the dialer itself", scope.probeText === "");
api.probeMicrophone();
check("a second probe waits for the first", written().length === 0);

api.quitPanel();
check("quitting asks the dialer to stop", written()[0] === "quit", written()[0]);
check("and starts the exit timer", scope.quitTimer.restarts === 1, String(scope.quitTimer.restarts));
api.quitPanel();
check("quitting twice is one quit", written().length === 0 && scope.quitTimer.restarts === 1);

console.log("== the panel position ==");
fresh();
check("a saved position is restored", api.clampPanelX(100) === 100, String(api.clampPanelX(100)));
check("the left edge is the limit", api.clampPanelX(-50) === 0, String(api.clampPanelX(-50)));
check("the right edge keeps the card on screen", api.clampPanelX(5000) === 1560, String(api.clampPanelX(5000)));
check("a position is rounded", api.clampPanelX(12.6) === 13, String(api.clampPanelX(12.6)));
check("a missing x is the left edge", api.clampPanelX("abc") === 0, String(api.clampPanelX("abc")));
check("the top edge is the limit", api.clampPanelY(-1) === 0, String(api.clampPanelY(-1)));
check("the bottom edge keeps the card on screen", api.clampPanelY(5000) === 560, String(api.clampPanelY(5000)));

api.savePanelPosition();
check("nothing is saved before the file is read", scope.panelPositionFile.written.length === 0);
api.loadPanelPosition('{"x":120,"y":80}\n');
check("a saved spot is taken", scope.panelX === 120 && scope.panelY === 80, `${scope.panelX},${scope.panelY}`);
check("and is only read once", scope.panelPositionLoaded === true);
api.loadPanelPosition('{"x":1,"y":1}');
check("a second load is ignored", scope.panelX === 120, String(scope.panelX));
api.savePanelPosition();
check("saving writes the spot back", scope.panelPositionFile.written[0] === '{"x":120,"y":80}\n', JSON.stringify(scope.panelPositionFile.written[0]));

fresh();
api.loadPanelPosition("not json");
check("a mangled file leaves the panel in the corner", scope.panelX === 24 && scope.panelY === 24, `${scope.panelX},${scope.panelY}`);
check("and does not read it again", scope.panelPositionLoaded === true);

fresh();
api.loadPanelPosition('{"x":"12","y":null}');
check("non-numeric coordinates are ignored", scope.panelX === 24 && scope.panelY === 24, `${scope.panelX},${scope.panelY}`);

console.log("== the state line ==");
fresh();
api.handleLine('{"type":"state","registered":true,"state":"active","peer":"101","duration":12,"muted":true,"unread":2}');
check("a state line fills the panel", scope.registered === true && scope.callState === "active", scope.callState);
check("the peer and duration come with it", scope.peer === "101" && scope.duration === 12, scope.peer + "/" + scope.duration);
check("muted and unread follow", scope.muted === true && scope.unread === 2, String(scope.unread));
check("an active call is not incoming", scope.incoming === false);

api.handleLine('{"type":"state","state":"ringing_in"}');
check("a ringing call raises the banner", scope.incoming === true);
api.handleLine('{"type":"state","state":"active","waiting":true,"parked":"202"}');
check("a waiting call keeps the banner up", scope.incoming === true && scope.waiting === true);
check("and the parked peer is kept", scope.parked === "202", scope.parked);

fresh();
api.handleLine('{"type":"state","state":"active"}');
check("a call in progress asks for nothing", written().length === 0);
api.handleLine('{"type":"state","state":"idle"}');
check("a finished call refreshes the lists", written().join(",") === "contacts,threads,history", written().join(","));

fresh();
api.handleLine("");
api.handleLine("   ");
check("a blank line is ignored", written().length === 0);
api.handleLine("this is not json");
check("an unparsed line is logged, not applied", scope.logged.some((l) => l.includes("unparsed line")), JSON.stringify(scope.logged));
check("and changes nothing", scope.callState === "idle" && written().length === 0);

console.log("== the other lines the dialer sends ==");
fresh();
api.handleLine('{"type":"settings","settings":{"server.host":"h"},"path":"/tmp/d.toml","capture_devices":[{"name":"m"}],"playback_devices":[]}');
check("settings fill the form", scope.settingsValues["server.host"] === "h" && scope.settingsLoaded === true, JSON.stringify(scope.settingsValues));
check("the config path is kept", scope.configPath === "/tmp/d.toml", scope.configPath);
check("the devices come with the settings", scope.captureDevices.length === 1, JSON.stringify(scope.captureDevices));

api.handleLine('{"type":"contacts","items":[{"name":"A","number":"1"}]}');
check("contacts replace the list", scope.contactsList.length === 1 && scope.contactsList[0].number === "1", JSON.stringify(scope.contactsList));
api.handleLine('{"type":"threads","items":[{"peer":"1"}]}');
check("threads replace the inbox", scope.threads.length === 1, JSON.stringify(scope.threads));
api.handleLine('{"type":"history","items":[]}');
check("history replaces the calls list", Array.isArray(scope.history) && scope.history.length === 0);

fresh();
scope.openCall = "77";
api.handleLine('{"type":"transcript","id":"99","text":"wrong call"}');
check("a transcript for another call is dropped", scope.callText === "", scope.callText);
api.handleLine('{"type":"transcript","id":"77","text":"hello there"}');
check("the opened call gets its transcript", scope.callText === "hello there", scope.callText);
api.handleLine('{"type":"transcript","id":"77","text":null}');
check("no transcript explains where one comes from", scope.callText.startsWith("no transcript stored"), scope.callText);

api.handleLine('{"type":"probe","message":"one second of silence"}');
check("the probe clears its spinner", scope.probing === false);
check("and reports what was heard", scope.probeText === "one second of silence" && scope.notice === scope.probeText, scope.probeText);

fresh();
scope.openPeer = "101";
scope.pendingSms = [{ text: "hi" }, { text: "still waiting" }];
api.handleLine('{"type":"thread","peer":"101","items":[{"dir":"out","text":"hi"}]}');
check("a stored message stops being pending", scope.pendingSms.length === 1 && scope.pendingSms[0].text === "still waiting", JSON.stringify(scope.pendingSms));
check("the open thread fills in", scope.threadItems.length === 1);
scope.pendingSms = [{ text: "x" }];
api.handleLine('{"type":"thread","peer":"202","items":[]}');
check("another peer's thread keeps the pending message", scope.pendingSms.length === 1);

fresh();
api.handleLine('{"type":"sync","state":"started"}');
check("a sync shows as running", scope.syncing === true && scope.notice === "syncing contacts...", scope.notice);
check("and asks for nothing yet", written().length === 0);
api.handleLine('{"type":"sync","state":"done","count":41010}');
check("a finished sync says how many", scope.syncing === false && scope.notice === "contacts updated (41010)", scope.notice);
check("and reloads the phone book", written()[0] === "contacts", written()[0]);
api.handleLine('{"type":"sync","state":"failed","message":"no route"}');
check("a failed sync says why", scope.notice === "sync failed: no route", scope.notice);

fresh();
api.handleLine('{"type":"summary","state":"started"}');
check("a summary shows as running", scope.summarising === true);
api.handleLine('{"type":"summary","state":"done","text":"they agreed"}');
check("a finished summary is shown", scope.summarising === false && scope.summaryText === "they agreed", scope.summaryText);
api.handleLine('{"type":"summary","state":"failed","message":"no key"}');
check("a failed summary is cleared and reported", scope.summaryText === "" && scope.notice === "summary failed: no key", scope.notice);

console.log("== the event lines ==");
fresh();
api.handleLine('{"type":"event","event":"ready","account":"102","domain":"pbx"}');
check("a ready dialer names the account", scope.account === "102" && scope.domain === "pbx", scope.account);
check("and the panel refills every list", written().join(",") === "settings,contacts,threads,history", written().join(","));
check("a clean start clears the reload flag", scope.reloading === false);

api.handleLine('{"type":"event","event":"incoming_call","from":"555"}');
check("an incoming call names the caller", scope.caller === "555" && scope.incoming === true, scope.caller);
api.handleLine('{"type":"event","event":"incoming_call","from":"555","display":"Bob"}');
check("a display name wins over the number", scope.caller === "Bob", scope.caller);

fresh();
scope.openPeer = "101";
api.handleLine('{"type":"event","event":"message","from":"101","text":"hello"}');
const messageCmds = written();
check("a message is announced", scope.notice === "101: hello", scope.notice);
check("the open thread reloads with it", messageCmds.includes("thread 101"), messageCmds.join(","));
check("and the lists refresh", messageCmds.slice(0, 3).join(",") === "contacts,threads,history", messageCmds.join(","));

fresh();
scope.openPeer = "101";
scope.pendingSms = [{ text: "hi" }];
api.handleLine('{"type":"event","event":"message_sent","peer":"101","text":"hi","delivered":true}');
check("a sent message stops being pending", scope.pendingSms.length === 0, JSON.stringify(scope.pendingSms));
check("and says where it went", scope.notice === "sent to 101", scope.notice);
check("the open thread reloads", written().includes("thread 101"));
api.handleLine('{"type":"event","event":"message_sent","peer":"101","text":"again","delivered":false}');
check("an unconfirmed send says so", scope.notice === "accepted for 101 - the server did not confirm delivery", scope.notice);

fresh();
scope.pendingSms = [{ text: "hi" }];
api.handleLine('{"type":"event","event":"message_failed","peer":"101","text":"hi","message":"no route"}');
check("a failed message is dropped from pending", scope.pendingSms.length === 0, JSON.stringify(scope.pendingSms));
check("and the reason is shown", scope.notice === "not sent: no route", scope.notice);

const simple = [
  ['{"type":"event","event":"busy","from":"555"}', "line busy - 555 is calling", "a busy line"],
  ['{"type":"event","event":"remote_hangup"}', "call ended by the other side", "a far-end hangup"],
  ['{"type":"event","event":"waiting_ended"}', "the waiting call ended", "a waiting call ending"],
  ['{"type":"event","event":"transfer_ok","to":"200"}', "call transferred to 200", "a transfer"],
  ['{"type":"event","event":"registered"}', "", "a registration"],
  ['{"type":"event","event":"register_failed"}', "registration failed", "a failed registration"],
  ['{"type":"event","event":"error","message":"boom"}', "boom", "an error"],
];
fresh();
for (const [line, notice, label] of simple) {
  scope.notice = "sentinel";
  api.handleLine(line);
  check(`${label} is reported`, scope.notice === notice, scope.notice);
}
check("none of those events refreshes the lists", written().length === 0);

fresh();
scope.reloading = true;
scope.restarts = 3;
api.handleLine('{"type":"event","event":"settings_applied"}');
check("applied settings stop the restart warning", scope.reloading === false && scope.notice === "settings applied", scope.notice);
check("and the panel rereads them", written().join(",") === "settings,contacts,threads,history", written().join(","));
api.handleLine('{"type":"event","event":"settings_saved"}');
check("a settings restart is announced", scope.reloading === true && scope.notice === "settings saved - restarting the dialer", scope.notice);

fresh();
api.handleLine('{"type":"sms"}');
api.handleLine('{"type":"something_else"}');
check("a line the panel does not know changes nothing", written().length === 0 && scope.notice === "", scope.notice);

console.log(`\npassed: ${pass} failed: ${fail}`);
process.exit(fail === 0 ? 0 : 1);
