#!/usr/bin/env node
// Checks the browser panel's JavaScript without a browser.
//
//   node tests/panel_js_test.js
//
// The page carries one inline script and no test framework, so this reads
// `gui/panel.html`, parses the script, checks that every element id it reaches
// for exists in the markup, and runs the rendering functions against a stub DOM:
// the contacts list the dialer filters itself, the AAWS Messages board frame
// and its text buttons, the calls list and the words a search marked, the
// themes and panel version badge, the dial hold and notice timers, the settings
// form's rebuild guard, the lines the dialer sends and what the page does with
// them, which tab shows which section, the buttons `wire()` attaches, and what
// `poll()` asks for, applies and retries.
// `tests/panel_test.sh` covers the HTTP API and `tests/gui_smoke.sh` the QML
// panel; neither loads this file, which is why it is checked here.
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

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

const htmlPath = path.join(__dirname, "..", "gui", "panel.html");
const html = fs.readFileSync(htmlPath, "utf8");

const blocks = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
check("the page carries only its own inline scripts", blocks.length === 2 && !/<script[^>]+src=/.test(html), `${blocks.length} found`);
const script = blocks.join("\n");

console.log("== the script parses ==");
try {
  new vm.Script(script, { filename: "panel.html" });
  check("it parses as JavaScript", true);
} catch (e) {
  check("it parses as JavaScript", false, e.message);
}

console.log("== every element the script reaches for exists ==");
const ids = new Set([...html.matchAll(/\bid="([^"]+)"/g)].map((m) => m[1]));
const wanted = [...new Set([...script.matchAll(/\$\("#([^"]+)"\)/g)].map((m) => m[1]))];
const missing = wanted.filter((id) => !ids.has(id));
check(
  `${wanted.length} referenced ids all exist in the markup`,
  wanted.length > 0 && missing.length === 0,
  missing.length ? `missing ${missing.join(", ")}` : "no ids referenced",
);

// The page is one script with no modules, so the pieces under test are lifted
// out by their surrounding text. A moved marker fails loudly instead of
// checking nothing.
function slice(startMarker, endMarker) {
  const a = script.indexOf(startMarker);
  const b = script.indexOf(endMarker, a + 1);
  if (a < 0 || b < 0 || b <= a) throw new Error(`markers moved: ${startMarker} .. ${endMarker}`);
  return script.slice(a, b).trim().replace(/;+$/, "");
}

function lift(startMarker, endMarker) {
  return new Function(`return (${slice(startMarker, endMarker)});`)();
}

console.log("== escaping ==");
const esc = lift("function esc(", "// The line a call matched");
check("markup characters are escaped", esc('<b>&"') === "&lt;b&gt;&amp;&quot;", esc('<b>&"'));
check("a single quote is escaped", esc("it's") === "it&#39;s", esc("it's"));

console.log("== colors, panel version and board address ==");
const documentElement = {
  attrs: {},
  setAttribute(name, value) { this.attrs[name] = String(value); },
  getAttribute(name) { return this.attrs[name] || ""; },
};
const themeBox = { value: "" };
const themeStub = {
  querySelector(sel) { return sel === "#theme" ? themeBox : null; },
};
const theme = new Function(
  "document",
  `${slice("const DEFAULT_THEME", "const ROWS")}\n` +
    "return { DEFAULT_THEME, PANEL_VERSION, BOARD_URL, NOTICE_WARN_SECS, DIAL_HOLD_SECS, KEY_TONE_SECS, KEY_TONE_GAIN, applyTheme };",
)({ documentElement, querySelector: themeStub.querySelector,
  getElementById: (id) => (id === "theme" ? themeBox : null) });
check("the default theme is warm", theme.DEFAULT_THEME === "warm", theme.DEFAULT_THEME);
check("the panel carries a version", /^\d+\.\d+$/.test(theme.PANEL_VERSION), theme.PANEL_VERSION);
check("the board points at the AAWS Messages service", theme.BOARD_URL === "http://10.0.0.150:8089/m", theme.BOARD_URL);
check("warnings clear themselves", theme.NOTICE_WARN_SECS > 0, String(theme.NOTICE_WARN_SECS));
check("Dialing... has a backstop", theme.DIAL_HOLD_SECS > 0, String(theme.DIAL_HOLD_SECS));
check("applyTheme sets the document and the picker", theme.applyTheme("light") === "light" &&
  documentElement.attrs["data-theme"] === "light" && themeBox.value === "light",
  `${documentElement.attrs["data-theme"]} / ${themeBox.value}`);
check("an unknown theme falls back to the default", theme.applyTheme("purple") === "warm" &&
  documentElement.attrs["data-theme"] === "warm", documentElement.attrs["data-theme"]);

const nodes = {};
const nodeEvents = {};
function node(id) {
  if (!nodes[id]) {
    const classes = {};
    const n = {
      id,
      textContent: "",
      innerHTML: "",
      value: "",
      checked: false,
      hidden: false,
      disabled: false,
      dataset: {},
      attrs: {},
      tagName: "BUTTON",
      scrollTop: 0,
      scrollHeight: 0,
      focused: false,
      classList: {
        toggle(name, on) {
          const value = on === undefined ? !classes[name] : !!on;
          classes[name] = value;
          if (name === "hidden") n.hidden = value;
        },
        add(name) { classes[name] = true; if (name === "hidden") n.hidden = true; },
        remove(name) { classes[name] = false; if (name === "hidden") n.hidden = false; },
        contains(name) { return !!classes[name]; },
      },
      addEventListener(event, fn) {
        (nodeEvents[id] = nodeEvents[id] || {})[event] = fn;
      },
      getAttribute(name) { return Object.prototype.hasOwnProperty.call(n.attrs, name) ? n.attrs[name] : ""; },
      setAttribute(name, value) { n.attrs[name] = String(value); },
      focus() { n.focused = true; },
      closest() { return null; },
    };
    nodes[id] = n;
  }
  return nodes[id];
}

console.log("== the contacts list ==");
let listHTML = "";
const S = {
  search: "", contacts: [], syncing: false, history: [], historyQuery: "",
  callState: "idle", peer: "", duration: 0, stateAt: Date.now(), muted: false,
  held: false, recording: false, parked: "", callId: "", callText: "",
  dialing: false, incoming: false, caller: "", registered: false,
  account: "", domain: "", tab: "dial", unread: 0, waiting: false,
  settingsValues: {}, settingsLoaded: false, configPath: "", captureDevices: [],
  playbackDevices: [], settingsGeneration: -1, summarising: false,
  summaryText: "", syncing: false, probeText: "", seq: 0, failures: 0,
  started: false, pending: [], threadQuery: "", openPeer: "", threadItems: [],
  composing: false, notice: "",
};
const renderSource = slice("function renderContacts(", "function renderCalls(");
const { renderContacts: render } = new Function(
  "S",
  "$",
  "setHTML",
  "esc",
  `${renderSource}\nreturn { renderContacts };`,
)(S, (sel) => node(sel.replace(/^#/, "")), (_sel, markup) => {
  listHTML = markup;
}, esc);

const rows = () => (listHTML.match(/<li /g) || []).length;
const caption = () => node("contactmeta").textContent;
const textButtons = () => (listHTML.match(/data-text="/g) || []).length;

S.contacts = [
  { name: "Alice Smith", number: "201" },
  { name: "Bob", number: "202" },
  { name: "Carol", number: "3527821543" },
];
S.search = "";
render();
check("every contact the dialer sent draws a row", rows() === 3, `${rows()} rows`);
check("each row carries a text button with its number", textButtons() === 3 &&
  listHTML.includes('data-text="201"') && listHTML.includes('data-text="3527821543"'), listHTML);
check("the caption counts them", caption() === "3 contacts", caption());
check("the sync button is armed", node("sync").disabled === false, String(node("sync").disabled));

S.search = "bob";
S.contacts = [{ name: "Bob", number: "202" }];
render();
check("a filtered result is called a match", caption() === "1 match", caption());
S.search = "nobody";
S.contacts = [];
render();
check("no match is said plainly", caption() === "no matches", caption());
check("and draws no rows", rows() === 0, `${rows()} rows`);
S.search = "x";
S.contacts = { length: 100000, map: () => ["<li>x</li>"] };
render();
check("a full snapshot is not called capped", caption().includes("narrow it further"), caption());
S.search = "";
S.contacts = { length: 100000, map: () => ["<li>x</li>"] };
render();
check("a hundred thousand rows says more than the dialer sends at once",
  caption().includes("more than the dialer sends at once"), caption());
S.contacts = [{ name: "A & B <script>", number: '12"3' }];
S.search = "";
S.syncing = true;
render();
check("a contact is escaped into its row", !listHTML.includes("<script>") && listHTML.includes("&amp;"), listHTML);
check("a number's quote is escaped", listHTML.includes("&quot;"), listHTML);
check("syncing is noted beside the count and disables the button",
  caption() === '1 contacts · syncing…' && node("sync").disabled === true, caption());
S.syncing = false;

console.log("== the version badge in the header ==");
const fmtTime = lift("function fmtTime(", "function fmtDuration(");
const headerSource = slice("function renderHeader(", "function renderDial(");
const { renderHeader } = new Function("S", "$", "PANEL_VERSION", `${headerSource}\nreturn { renderHeader };`)(
  S,
  (sel) => node(sel.replace(/^#/, "")),
  theme.PANEL_VERSION,
);
S.account = "101";
S.domain = "10.0.0.145";
S.registered = true;
S.unread = 2;
renderHeader();
check("the header shows the panel version under the account",
  node("domain").textContent === "SIP · 10.0.0.145 · panel v" + theme.PANEL_VERSION,
  node("domain").textContent);
check("the registration tag and unread badge update",
  node("reg").textContent === "registered" && node("reg").className === "tag ok" &&
    node("unread").textContent === "2" && node("unread").classList.contains("hidden") === false,
  `${node("reg").textContent} / ${node("unread").textContent}`);

console.log("== the calls list ==");
S.history = [];
S.historyQuery = "";
const { markWords, historyCommand, contactsCommand } = new Function(
  "esc",
  "S",
  `${slice("function markWords(", "function setHTML(")}\n` +
    `${slice("function historyCommand(", "function contactsCommand(")}\n` +
    `${slice("function contactsCommand(", "function refresh(")}\n` +
    "return { markWords, historyCommand, contactsCommand };",
)(esc, S);

check("a call search with no words asks for the plain history", historyCommand() === "history", historyCommand());
S.historyQuery = "  invoice  ";
check("a call search sends the words to the dialer", historyCommand() === "history 20 invoice", historyCommand());
S.historyQuery = "";
check("a phone book search with no words asks for the plain contacts", contactsCommand() === "contacts", contactsCommand());
S.search = "  bob  ";
check("a phone book search sends the words to the dialer", contactsCommand() === "contacts bob", contactsCommand());
S.search = "";

check("an unsearched line is only escaped", markWords('a<b"c', "") === "a&lt;b&quot;c", markWords('a<b"c', ""));
check("a matched word is marked", markWords("the invoice is paid", "INVOICE") === "the <mark>invoice</mark> is paid",
  markWords("the invoice is paid", "INVOICE"));
check("every word of the search is marked",
  markWords("invoice paid today", "invoice today") === "<mark>invoice</mark> paid <mark>today</mark>",
  markWords("invoice paid today", "invoice today"));
check("a marked line still escapes markup",
  markWords("<b>invoice</b>", "invoice") === "&lt;b&gt;<mark>invoice</mark>&lt;/b&gt;",
  markWords("<b>invoice</b>", "invoice"));
check("overlapping matches are not marked twice", markWords("abc", "ab bc") === "<mark>ab</mark>c", markWords("abc", "ab bc"));

const fmtDuration = lift("function fmtDuration(", "// --- rendering");
const callsSource = slice("function renderCalls(", "function settingValue(");
const callHTML = {};
const { renderCalls } = new Function(
  "S",
  "$",
  "setHTML",
  "esc",
  "markWords",
  "fmtTime",
  "fmtDuration",
  `${callsSource}\nreturn { renderCalls };`,
)(S, (sel) => node(sel.replace(/^#/, "")), (sel, markup) => {
  callHTML[sel] = markup;
}, esc, markWords, fmtTime, fmtDuration);

S.history = [
  { id: "c1", peer: "alice", dir: "in", status: "answered", duration: 95, at: Date.now(), talk: "08s / 1m 27s", turns: 3, summary: "a delivery timeslot" },
  { id: "c2", peer: "bob", dir: "out", status: "missed", duration: 0, at: Date.now() },
];
S.historyQuery = "";
renderCalls();
check("each call is one row", (callHTML["#calllist"].match(/<li data-peer=/g) || []).length === 2, callHTML["#calllist"]);
check("the direction of the call is on the row",
  callHTML["#calllist"].includes("← alice") && callHTML["#calllist"].includes("→ bob"), callHTML["#calllist"]);
check("the call's status and length are shown",
  callHTML["#calllist"].includes("answered · 1m 35s") && callHTML["#calllist"].includes("missed"), callHTML["#calllist"]);
check("the talk split and summary are shown",
  callHTML["#calllist"].includes("08s / 1m 27s") && callHTML["#calllist"].includes("a delivery timeslot"),
  callHTML["#calllist"]);
check("each call row has a text button with its peer",
  callHTML["#calllist"].includes('data-text="alice"') && callHTML["#calllist"].includes('data-text="bob"'),
  callHTML["#calllist"]);

S.history = [{ id: 'a"b', peer: 'x<y', dir: "in", status: "answered", at: Date.now() }];
renderCalls();
check("a peer is escaped into the row and the text button",
  callHTML["#calllist"].includes("x&lt;y") && callHTML["#calllist"].includes('data-text="x&lt;y"'),
  callHTML["#calllist"]);

S.historyQuery = "invoice";
S.history = [
  { id: "c3", peer: "carol", dir: "in", status: "answered", at: Date.now(), match: "the invoice is paid" },
  { id: "c4", peer: "dave", dir: "out", status: "answered", at: Date.now() },
];
renderCalls();
check("a matched call carries the line it was found on",
  callHTML["#calllist"].includes('<li data-peer="carol" class="wrap">') &&
    callHTML["#calllist"].includes("match: the <mark>invoice</mark> is paid"), callHTML["#calllist"]);
check("a call with no match is not wrapped",
  callHTML["#calllist"].includes('<li data-peer="dave">'), callHTML["#calllist"]);
S.history = [];
renderCalls();
check("a search with no call says so", callHTML["#calllist"] === '<li class="muted">no calls match</li>',
  callHTML["#calllist"]);
S.historyQuery = "";

console.log("== the settings form ==");
const rowsSource = slice("const ROWS", "const S = {");
const settingsSource = slice("function settingValue(", "function render()");
const settings = new Function(
  "S",
  "$",
  "esc",
  `${rowsSource}\nlet builtSettings = -1;\n${settingsSource}\nreturn { renderSettings, ROWS, built: () => builtSettings };`,
)(S, (sel) => node(sel.replace(/^#/, "")), esc);
const { ROWS, renderSettings } = settings;

const fieldCount = ROWS.filter((row) => !row.section).length;
const sectionCount = ROWS.filter((row) => row.section).length;
S.settingsValues = {
  "server.register": "false",
  "audio.codec": "opus",
  "account.password": "s3cret",
  "account.display_name": 'a"b<c',
};
S.settingsGeneration = 1;
S.configPath = "/tmp/dialer.toml";
S.captureDevices = [{ name: "hw:1", description: "USB mic" }];
S.playbackDevices = [];
renderSettings();
const formHTML = () => node("form").innerHTML;
check(`the ${fieldCount} fields and ${sectionCount} sections become one row each`,
  (formHTML().match(/class="fieldrow"/g) || []).length === fieldCount &&
    (formHTML().match(/<h3>/g) || []).length === sectionCount,
  `${(formHTML().match(/class="fieldrow"/g) || []).length} rows, ` +
    `${(formHTML().match(/<h3>/g) || []).length} headings`);
check("a secret field is a password input",
  formHTML().includes('type="password" data-kind="text" data-key="account.password"'), "account.password control");
check("a false checkbox is unchecked",
  /data-key="server\.register"(?! checked)/.test(formHTML()) &&
    !/data-key="server\.register" checked/.test(formHTML()), "server.register control");
check("a choice selects the stored value",
  formHTML().includes('<option value="opus" selected>opus</option>'), "audio.codec control");
check("a device field offers the default and the dialer's devices",
  formHTML().includes('list="devices-capture"') &&
    formHTML().includes('<datalist id="devices-capture">') &&
    formHTML().includes('<option value="">system default</option>') &&
    formHTML().includes('<option value="hw:1">USB mic</option>'), "audio.capture_device control");
check("a value is escaped into its input",
  formHTML().includes('value="a&quot;b&lt;c"') && !formHTML().includes('value="a"b'), "account.display_name control");
check("the form says where the config is read from",
  node("configpath").textContent === "config: /tmp/dialer.toml", node("configpath").textContent);

S.settingsValues["server.local_ip"] = "10.0.0.9";
renderSettings();
check("the same generation is not rebuilt, so half-typed values survive",
  !formHTML().includes("10.0.0.9"), "rebuilt on an unchanged generation");
S.settingsGeneration += 1;
renderSettings();
check("a new generation rebuilds it", formHTML().includes('value="10.0.0.9"'), "stale form after a new generation");
check("only a new generation reaches the page", settings.built() === S.settingsGeneration, String(settings.built()));

console.log("== state, dialling and notices ==");
const applied = [];
const notices = [];
const dialingCalls = [];
const noticeTimers = [];
let refreshes = 0;
let showsIncoming = 0;
const realNotice = new Function(
  "S",
  "$",
  "NOTICE_WARN_SECS",
  "setTimeout",
  "clearTimeout",
  `${slice("let noticeTimer = null;", "function historyCommand(")}\nreturn notice;`,
)(
  S,
  (sel) => node(sel.replace(/^#/, "")),
  theme.NOTICE_WARN_SECS,
  (fn, ms) => { noticeTimers.push({ fn, ms }); return noticeTimers.length; },
  () => {},
);
realNotice("an amber warning", true);
check("a warning is marked amber", node("notice").classList.contains("warn") === true,
  String(node("notice").classList.contains("warn")));
check("and clears itself after NOTICE_WARN_SECS", noticeTimers.length === 1 &&
  noticeTimers[0].ms === theme.NOTICE_WARN_SECS * 1000, JSON.stringify(noticeTimers));
realNotice("");
check("a later notice replaces it", node("notice").textContent === "" &&
  node("notice").classList.contains("warn") === false, node("notice").textContent);
const protocol = new Function(
  "S",
  "$",
  "esc",
  "applyState",
  "notice",
  "send",
  "refresh",
  "clearDialing",
  "showIncoming",
  "dropRendered",
  "contactsCommand",
  `${slice("function applyState(", "function handleLine(")}\n` +
    `${slice("function handleLine(", "async function poll()")}\n` +
    "return { applyState, handleLine };",
)(
  S,
  (sel) => node(sel.replace(/^#/, "")),
  esc,
  (msg) => applied.push(msg),
  (text, warn) => {
    const shown = String(text || "");
    notices.push({ text: shown, warn: !!warn });
    node("notice").textContent = shown;
    node("notice").classList.toggle("warn", !!warn);
  },
  (cmd) => { dialingCalls.push(cmd); },
  () => { refreshes += 1; },
  () => { applied.push({ clearedDialing: true }); },
  () => { showsIncoming += 1; },
  () => {},
  () => (S.search.trim() ? "contacts " + S.search.trim() : "contacts"),
);
const { applyState, handleLine } = protocol;

S.callState = "idle";
S.incoming = false;
S.waiting = false;
node("number").value = "105";

S.callState = "active";
node("number").value = "105";
applyState({ state: "active", peer: "201", registered: true });
check("a state line is applied", S.callState === "active" && S.peer === "201" && S.registered === true,
  `${S.callState} / ${S.peer}`);
check("a dialing button is re-armed when the call state changes",
  applied.some((entry) => entry.clearedDialing), JSON.stringify(applied.slice(-2)));

S.callState = "active";
node("number").value = "105";
applyState({ state: "idle" });
check("a finished call clears the number box", node("number").value === "", JSON.stringify(node("number").value));
check("and clears the notice", node("notice").textContent === "", JSON.stringify(node("notice").textContent));
check("and refreshes the lists", refreshes > 0, String(refreshes));

showsIncoming = 0;
S.incoming = false;
S.waiting = false;
applyState({ state: "ringing_in", caller: "5551234" });
check("a first ring shows the incoming banner once", showsIncoming === 1 && S.incoming === true,
  `shows=${showsIncoming} incoming=${S.incoming}`);
applyState({ state: "ringing_in" });
check("a poll of the same ring does not repeat it", showsIncoming === 1, String(showsIncoming));

const generationBefore = S.settingsGeneration;
handleLine({ type: "settings", settings: { "account.user": "102" }, path: "/tmp/x.toml",
  capture_devices: [{ name: "hw:1", description: "mic" }] });
check("a settings line fills the form and bumps its generation",
  S.settingsValues["account.user"] === "102" && S.configPath === "/tmp/x.toml" &&
    S.captureDevices.length === 1 && S.settingsGeneration === generationBefore + 1 && S.settingsLoaded === true,
  `user=${S.settingsValues["account.user"]} gen=${S.settingsGeneration}`);
handleLine({ type: "contacts", items: [{ name: "a", number: "1" }] });
check("a fresh phone book replaces the list", S.contacts.length === 1 && S.contacts[0].number === "1",
  JSON.stringify(S.contacts));
const smsLine = { type: "sms" };
check("an sms line is left for the board", handleLine(smsLine) === undefined, "threw");

const beforeNotice = notices.length;
handleLine({ type: "sync", state: "started" });
handleLine({ type: "sync", state: "done", count: 41010 });
handleLine({ type: "sync", state: "failed", message: "HTTP 404" });
check("sync lines report start, done and failure",
  notices[beforeNotice].text === "syncing contacts…" &&
    notices[beforeNotice + 1].text === "contacts updated (41010)" &&
    notices[beforeNotice + 2].text === "sync failed: HTTP 404" && notices[beforeNotice + 2].warn === true,
  JSON.stringify(notices.slice(beforeNotice)));

const beforeReady = dialingCalls.length;
handleLine({ type: "event", event: "ready", account: "102", domain: "pbx" });
check("a ready dialer is asked for settings and the lists",
  S.account === "102" && dialingCalls.includes("settings") && dialingCalls.length > beforeReady,
  JSON.stringify(dialingCalls.slice(beforeReady)));

handleLine({ type: "event", event: "incoming_call", from: "5551234" });
check("an incoming call is shown with its caller", S.incoming === true && S.caller === "5551234",
  `incoming=${S.incoming} caller=${S.caller}`);

handleLine({ type: "event", event: "message", from: "alice", text: "are you there" });
check("a message is shown in the footer", notices[notices.length - 1].text === "alice: are you there",
  JSON.stringify(notices[notices.length - 1]));
handleLine({ type: "event", event: "message_sent", peer: "alice" });
check("a sent message is confirmed", notices[notices.length - 1].text === "sent to alice",
  JSON.stringify(notices[notices.length - 1]));
handleLine({ type: "event", event: "message_failed", message: "no route" });
check("a failed message warns", notices[notices.length - 1].text === "not sent: no route" &&
  notices[notices.length - 1].warn === true, JSON.stringify(notices[notices.length - 1]));
const ignored = notices.length;
handleLine({ type: "nonsense" });
check("an unknown line is ignored quietly", notices.length === ignored, "wrote a notice");

console.log("== dial hold and keypad tones ==");
const dialTimers = [];
const dialSent = [];
const audioWindow = {};
const interaction = new Function(
  "S",
  "$",
  "send",
  "notice",
  "render",
  "renderContacts",
  "refresh",
  "contactsCommand",
  "historyCommand",
  "switchTab",
  "applyTheme",
  "document",
  "window",
  "setTimeout",
  "clearTimeout",
  "DIAL_HOLD_SECS",
  "SWITCH_TO_DIAL_ON_RING",
  "BOARD_URL",
  "KEY_TONE_GAIN",
  "KEY_TONE_SECS",
  "DEFAULT_THEME",
  `${slice("const DTMF = {", "// The state line carries")}\n` +
    "return { typeKey, dial, clearDialing, tenDigits, openBoardNumber, openBoardNew, openBoardList, textDialled, showIncoming, switchTab, wire };",
)(
  S,
  (sel) => node(sel.replace(/^#/, "")),
  (cmd) => dialSent.push(cmd),
  (text, warn) => notices.push({ text: String(text || ""), warn: !!warn }),
  () => {},
  () => {},
  () => {},
  () => (S.search.trim() ? "contacts " + S.search.trim() : "contacts"),
  () => (S.historyQuery.trim() ? "history 20 " + S.historyQuery.trim() : "history"),
  (...args) => interaction.switchTab(...args),
  theme.applyTheme,
  { querySelectorAll: () => [] },
  audioWindow,
  (fn, ms) => { dialTimers.push({ fn, ms, cleared: false }); return dialTimers.length; },
  (id) => { if (dialTimers[id - 1]) dialTimers[id - 1].cleared = true; },
  theme.DIAL_HOLD_SECS,
  true,
  theme.BOARD_URL,
  theme.KEY_TONE_GAIN,
  theme.KEY_TONE_SECS,
  theme.DEFAULT_THEME,
);
const { typeKey, dial, clearDialing, tenDigits, openBoardNumber, openBoardNew, openBoardList, textDialled, showIncoming, switchTab } = interaction;

S.callState = "idle";
S.dialing = false;
node("number").value = "";
typeKey("7");
check("an idle key appends to the number", node("number").value === "7", node("number").value);
S.callState = "active";
typeKey("#");
check("a key during a call is sent as dtmf", dialSent[dialSent.length - 1] === "dtmf #" && node("number").value === "7",
  `sent=${dialSent[dialSent.length - 1]} number=${node("number").value}`);
check("keypad tones are safe without an audio context", true);

S.callState = "idle";
S.dialing = false;
node("number").value = "";
const emptyBefore = dialSent.length;
dial();
check("dialling an empty number sends nothing", dialSent.length === emptyBefore, JSON.stringify(dialSent.slice(-1)));
node("number").value = " 201 ";
dial();
check("a dial disables Call and sends the number",
  S.dialing === true && node("call").disabled === true &&
    dialSent[dialSent.length - 1] === "call 201", `sent=${dialSent[dialSent.length - 1]} disabled=${node("call").disabled}`);
const afterFirst = dialSent.length;
dial();
check("a second press while dialing sends nothing", dialSent.length === afterFirst, JSON.stringify(dialSent.slice(-1)));
check("the dial hold timer is set", dialTimers.length > 0 && dialTimers[dialTimers.length - 1].ms === theme.DIAL_HOLD_SECS * 1000,
  String(dialTimers[dialTimers.length - 1] && dialTimers[dialTimers.length - 1].ms));
dialTimers[dialTimers.length - 1].fn();
check("the hold timer re-arms Call", S.dialing === false && node("call").disabled === false,
  `dialing=${S.dialing} disabled=${node("call").disabled}`);
clearDialing();

console.log("== the AAWS Messages board and text buttons ==");
check("ten digits pass through", tenDigits("3527821543") === "3527821543", tenDigits("3527821543"));
check("a leading 1 and punctuation are trimmed", tenDigits("+1 (352) 782-1543") === "3527821543", tenDigits("+1 (352) 782-1543"));
check("a short number is refused", tenDigits("12345") === "", tenDigits("12345"));

node("boardframe").attrs = {};
S.tab = "calls";
openBoardNumber("+1-352-782-1543");
check("a text button opens the board at that number",
  node("boardframe").getAttribute("src") === theme.BOARD_URL + "?num=3527821543" && S.tab === "msgs",
  `${node("boardframe").getAttribute("src")} tab=${S.tab}`);
const warnBefore = notices.length;
openBoardNumber("12345");
check("a number that is not ten digits warns instead of opening the board",
  notices.length === warnBefore + 1 && notices[warnBefore].warn === true &&
    notices[warnBefore].text.includes("ten-digit"), JSON.stringify(notices[warnBefore]));

openBoardNew();
check("+ new opens the board's compose screen",
  node("boardframe").getAttribute("src") === theme.BOARD_URL + "?new=1", node("boardframe").getAttribute("src"));
openBoardList();
/^http:\/\/10\.0\.0\.150:8089\/m\?t=\d+$/.test(node("boardframe").getAttribute("src"))
  ? check("board reloads the list cache-busted", true)
  : check("board reloads the list cache-busted", false, node("boardframe").getAttribute("src"));

node("number").value = "3527821543";
textDialled();
check("the Dial tab's text button uses the typed number",
  node("boardframe").getAttribute("src") === theme.BOARD_URL + "?num=3527821543", node("boardframe").getAttribute("src"));
node("number").value = "";
S.peer = "3525550100";
textDialled();
check("or the peer of the call when the box is empty",
  node("boardframe").getAttribute("src") === theme.BOARD_URL + "?num=3525550100", node("boardframe").getAttribute("src"));

console.log("== switching tabs and the incoming call ==");
const tabCommands = [];
let tabRenders = 0;
let tabRefreshes = 0;
const tabs = ["dial", "contacts", "msgs", "calls", "setup"];
const navButtons = tabs.map((tab) => {
  const classes = {};
  return {
    dataset: { tab },
    onClick: null,
    classList: {
      toggle(name, on) { classes[name] = on === undefined ? !classes[name] : !!on; if (name === "on") {} },
      contains(name) { return !!classes[name]; },
    },
    addEventListener(event, fn) { if (event === "click") this.onClick = fn; },
  };
});
const tabSections = tabs.map((tab) => ({
  id: "tab-" + tab,
  classList: {
    hidden: tab !== "dial",
    toggle(name, on) { if (name === "hidden") this.hidden = !!on; },
    contains(name) { return name === "hidden" ? this.hidden : false; },
  },
}));
const docStub = {
  querySelectorAll(sel) {
    if (sel === "nav button") return navButtons;
    if (sel === "main section") return tabSections;
    return [];
  },
};
const switched = new Function(
  "S",
  "$",
  "document",
  "send",
  "refresh",
  "render",
  "showBoard",
  `${slice("function switchTab(", "function typeKey(")}\nreturn switchTab;`,
)(S, (sel) => node(sel.replace(/^#/, "")), docStub,
  (cmd) => tabCommands.push(cmd),
  () => { tabRefreshes += 1; },
  () => { tabRenders += 1; },
  () => { const frame = node("boardframe"); if (!frame.getAttribute("src")) frame.setAttribute("src", theme.BOARD_URL); });
switched("calls");
const lit = navButtons.filter((b) => b.classList.contains("on")).map((b) => b.dataset.tab).join(",");
const shown = tabSections.filter((s) => !s.classList.contains("hidden")).map((s) => s.id).join(",");
check("a tab lights its own button", lit === "calls", lit);
check("and hides the other sections", shown === "tab-calls", shown);
check("a tab that shows lists redraws them", tabRefreshes === 1 && tabRenders === 1,
  `refreshes=${tabRefreshes} renders=${tabRenders}`);
tabCommands.length = 0;
switched("setup");
check("the setup tab asks for settings", tabCommands.length === 1 && tabCommands[0] === "settings",
  JSON.stringify(tabCommands));
node("boardframe").attrs = {};
tabCommands.length = 0;
switched("msgs");
check("the messages tab loads the board frame only when opened",
  node("boardframe").getAttribute("src") === theme.BOARD_URL, node("boardframe").getAttribute("src"));
tabCommands.length = 0;
switched("dial");
check("the dial tab asks for nothing new", tabCommands.length === 0, JSON.stringify(tabCommands));

let posted = [];
audioWindow.chrome = { webview: { postMessage: (...args) => posted.push(args) } };
S.tab = "contacts";
showIncoming();
check("a ringing call switches to the Dial tab", S.tab === "dial", S.tab);
check("and asks the Windows host to raise its window", posted.length === 1 && posted[0][0] === "ring", JSON.stringify(posted));
posted = [];
delete audioWindow.chrome;
showIncoming();
check("without the host the ring is harmless", posted.length === 0, JSON.stringify(posted));

console.log("== the buttons are wired to the dialer ==");
const wireSent = [];
const padButtons = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"].map((key) => ({
  dataset: { key },
  onClick: null,
  addEventListener(event, fn) { if (event === "click") this.onClick = fn; },
}));
const formFields = [
  { dataset: { key: "server.host", kind: "text" }, value: "10.0.0.145", checked: false },
  { dataset: { key: "server.register", kind: "bool" }, value: "false", checked: true },
  { dataset: { key: "account.password", kind: "text" }, value: "s3cret", checked: false },
];
const docEvents = {};
const wireInteractions = new Function(
  "S",
  "$",
  "send",
  "notice",
  "render",
  "renderContacts",
  "refresh",
  "contactsCommand",
  "historyCommand",
  "switchTab",
  "applyTheme",
  "document",
  "window",
  "setTimeout",
  "clearTimeout",
  "DIAL_HOLD_SECS",
  "SWITCH_TO_DIAL_ON_RING",
  "BOARD_URL",
  "KEY_TONE_GAIN",
  "KEY_TONE_SECS",
  "DEFAULT_THEME",
  `${slice("const DTMF = {", "// The state line carries")}\n` +
    "return { wire, switchTab };",
)(
  S,
  (sel) => node(sel.replace(/^#/, "")),
  (cmd) => wireSent.push(cmd),
  (text, warn) => notices.push({ text: String(text || ""), warn: !!warn }),
  () => {},
  () => {},
  () => {},
  () => (S.search.trim() ? "contacts " + S.search.trim() : "contacts"),
  () => (S.historyQuery.trim() ? "history 20 " + S.historyQuery.trim() : "history"),
  (...args) => wireInteractions.switchTab(...args),
  theme.applyTheme,
  {
    querySelectorAll(sel) {
      if (sel === "nav button") return navButtons;
      if (sel === "main section") return tabSections;
      if (sel === "#pad button") return padButtons;
      if (sel === "#form [data-key]") return formFields;
      return [];
    },
    addEventListener(event, fn) { docEvents[event] = fn; },
    documentElement: { getAttribute: () => "light" },
  },
  audioWindow,
  (fn, ms) => { dialTimers.push({ fn, ms, cleared: false }); return dialTimers.length; },
  (id) => { if (dialTimers[id - 1]) dialTimers[id - 1].cleared = true; },
  theme.DIAL_HOLD_SECS,
  true,
  theme.BOARD_URL,
  theme.KEY_TONE_GAIN,
  theme.KEY_TONE_SECS,
  theme.DEFAULT_THEME,
);
const { wire } = wireInteractions;
const lastWireNotice = () => notices[notices.length - 1] || { text: "", warn: false };
const fired = (fn) => {
  const before = wireSent.length;
  fn();
  return wireSent.slice(before);
};

S.tab = "dial";
S.search = "";
S.historyQuery = "";
S.syncing = false;
S.dialing = false;
S.callState = "idle";
node("searchclear").hidden = true;
for (const key of Object.keys(nodeEvents)) delete nodeEvents[key];
wire();
const wired = Object.keys(nodeEvents).sort();
const expectedIds = [
  "answer", "back", "boardlist", "boardnew", "call", "callfind", "calllist", "contactlist",
  "decline", "getvideo", "hangup", "hold", "mute", "number", "probe", "record",
  "refreshcalls", "rescan", "save", "search", "searchclear", "swap", "sync", "textnum", "theme",
  "transfer", "transferto",
];
check("every control the page offers gets its handler",
  expectedIds.every((id) => nodeEvents[id]) && wired.every((id) => expectedIds.includes(id)),
  `wired ${wired.length}: missing=${expectedIds.filter((id) => !nodeEvents[id]).join(",")} extra=${wired.filter((id) => !expectedIds.includes(id)).join(",")}`);
check("the keyboard is wired once", typeof docEvents.keydown === "function", typeof docEvents.keydown);

node("boardframe").attrs = {};
navButtons[2].onClick();
check("a nav button switches the tab and loads the board",
  S.tab === "msgs" && node("boardframe").getAttribute("src") === theme.BOARD_URL, S.tab);

S.tab = "dial";
node("number").value = "";
fired(() => padButtons[10].onClick());
check("a pad key types into the number", node("number").value === "0", node("number").value);
node("number").value = "105";
S.dialing = false;
S.callState = "idle";
fired(() => nodeEvents.number.keydown({ key: "Enter" }));
check("enter in the number field dials it", wireSent[wireSent.length - 1] === "call 105",
  JSON.stringify(wireSent.slice(-1)));
fired(() => nodeEvents.back.click());
check("backspace removes one digit", node("number").value === "10", node("number").value);

node("transferto").value = "   ";
check("an empty transfer sends nothing", fired(() => nodeEvents.transfer.click()).length === 0,
  JSON.stringify(wireSent.slice(-1)));
node("transferto").value = " 200 ";
check("a transfer target is sent and the field cleared",
  fired(() => nodeEvents.transfer.click())[0] === "transfer 200" && node("transferto").value === "",
  `sent=${JSON.stringify(wireSent.slice(-1))} field=${JSON.stringify(node("transferto").value)}`);

S.syncing = false;
const syncSent = fired(() => nodeEvents.sync.click());
check("syncing disables the button and asks the dialer", S.syncing === true && syncSent[0] === "sync",
  `syncing=${S.syncing} sent=${JSON.stringify(syncSent)}`);
S.syncing = false;

S.search = "";
nodeEvents.search.input({ target: { value: "bob" } });
check("typing in the phone book waits for a pause", S.search === "bob" && node("searchclear").hidden === false &&
  dialTimers[dialTimers.length - 1].ms === 120, `search=${S.search} hidden=${node("searchclear").hidden}`);
dialTimers[dialTimers.length - 1].fn();
check("then sends the words to the dialer", wireSent[wireSent.length - 1] === "contacts bob",
  wireSent[wireSent.length - 1]);
nodeEvents.search.keydown({ key: "Escape", preventDefault() {} });
check("escape clears the search box", S.search === "" && node("search").value === "" && node("searchclear").hidden === true,
  `search=${JSON.stringify(S.search)} hidden=${node("searchclear").hidden}`);
fired(() => nodeEvents.searchclear.click());
dialTimers[dialTimers.length - 1].fn();
check("the clear button sends the plain contacts again", wireSent[wireSent.length - 1] === "contacts",
  wireSent[wireSent.length - 1]);

S.tab = "dial";
node("number").value = "";
nodeEvents.contactlist.click({ target: { closest: (sel) => (sel === "li[data-number]" ? { dataset: { number: "202" } } : null) } });
check("a phone book row fills the dialler and shows it", node("number").value === "202" && S.tab === "dial",
  `number=${node("number").value} tab=${S.tab}`);
nodeEvents.contactlist.click({ target: { closest: () => null } });
check("a click that misses a row changes nothing", node("number").value === "202", node("number").value);

node("boardframe").attrs = {};
S.tab = "dial";
nodeEvents.contactlist.click({ target: { closest: (sel) => (sel === "button[data-text]" ? { dataset: { text: "3527821543" } } : null) } });
check("a contact's text button opens the board at that number",
  S.tab === "msgs" && node("boardframe").getAttribute("src") === theme.BOARD_URL + "?num=3527821543",
  `${S.tab} / ${node("boardframe").getAttribute("src")}`);
node("boardframe").attrs = {};
nodeEvents.calllist.click({ target: { closest: (sel) => (sel === "button[data-text]" ? { dataset: { text: "3525550100" } } : null) } });
check("a call's text button opens the board at that number",
  S.tab === "msgs" && node("boardframe").getAttribute("src") === theme.BOARD_URL + "?num=3525550100",
  `${S.tab} / ${node("boardframe").getAttribute("src")}`);
nodeEvents.calllist.click({ target: { closest: (sel) => (sel === "li[data-peer]" ? { dataset: { peer: "201" } } : null) } });
check("a call row puts its peer in the dialler", node("number").value === "201" && S.tab === "dial",
  `${node("number").value} / ${S.tab}`);

node("boardframe").attrs = {};
nodeEvents.boardnew.click();
check("+ new opens the board compose screen",
  node("boardframe").getAttribute("src") === theme.BOARD_URL + "?new=1", node("boardframe").getAttribute("src"));
node("number").value = "3527821543";
nodeEvents.textnum.click();
check("the Dial tab text button opens the board at the typed number",
  node("boardframe").getAttribute("src") === theme.BOARD_URL + "?num=3527821543", node("boardframe").getAttribute("src"));

S.historyQuery = "";
S.callId = "c7";
const findBefore = wireSent.length;
nodeEvents.callfind.input({ target: { value: "  invoice " } });
check("typing in the calls search waits for a pause",
  wireSent.length === findBefore && S.historyQuery === "  invoice " && dialTimers[dialTimers.length - 1].ms === 180,
  `sent=${wireSent.length - findBefore} query=${S.historyQuery}`);
dialTimers[dialTimers.length - 1].fn();
check("then searches the history for those words", wireSent[wireSent.length - 1] === "history 20 invoice",
  wireSent[wireSent.length - 1]);
nodeEvents.callfind.keydown({ key: "Enter" });
check("enter searches at once", wireSent.length - findBefore === 2, String(wireSent.length - findBefore));
nodeEvents.callfind.keydown({ key: "a" });
check("another key in the search field sends nothing", wireSent.length - findBefore === 2,
  String(wireSent.length - findBefore));
S.historyQuery = "";

node("number").value = "";
S.tab = "dial";
S.dialing = false;
S.callState = "idle";
fired(() => docEvents.keydown({ key: "7", target: { tagName: "BODY" }, preventDefault() {} }));
check("a digit with nothing focused types", node("number").value === "7", node("number").value);
docEvents.keydown({ key: "7", target: { tagName: "INPUT" }, preventDefault() {} });
check("a digit inside a field does not", node("number").value === "7", node("number").value);
S.tab = "calls";
docEvents.keydown({ key: "7", target: { tagName: "BODY" }, preventDefault() {} });
check("and neither does one off the dial tab", node("number").value === "7", node("number").value);
S.tab = "dial";
S.dialing = false;
fired(() => docEvents.keydown({ key: "Enter", target: { tagName: "BODY" }, preventDefault() {} }));
check("enter dials from the keyboard", wireSent[wireSent.length - 1] === "call 7", wireSent[wireSent.length - 1]);

const beforeSave = wireSent.length;
nodeEvents.save.click();
const savedCommand = wireSent[beforeSave];
let savedValues = {};
try {
  savedValues = JSON.parse(String(savedCommand).replace(/^save-settings /, ""));
} catch (e) {
  savedValues = {};
}
check("saving sends every field, a checkbox as its state",
  savedCommand && savedCommand.startsWith("save-settings ") &&
    savedValues["server.host"] === "10.0.0.145" &&
    savedValues["server.register"] === true &&
    savedValues["account.password"] === "s3cret", savedCommand);
check("and says it is saving", lastWireNotice().text === "saving settings…", lastWireNotice().text);

fired(() => nodeEvents.rescan.click());
check("rescan asks for the settings again",
  wireSent[wireSent.length - 1] === "settings" && lastWireNotice().text.includes("devices again"),
  `${wireSent[wireSent.length - 1]} / ${lastWireNotice().text}`);
node("probe").textContent = "test mic";
fired(() => nodeEvents.probe.click());
check("the mic test shows it is recording and sends the probe",
  node("probe").textContent === "recording…" && wireSent[wireSent.length - 1] === "probe",
  `text=${node("probe").textContent} sent=${wireSent[wireSent.length - 1]}`);

documentElement.attrs = {};
themeBox.value = "";
fired(() => nodeEvents.theme.change({ target: { value: "light" } }));
check("the colours picker applies a theme at once",
  documentElement.attrs["data-theme"] === "light" && lastWireNotice().text.includes("DEFAULT_THEME"),
  `${documentElement.attrs["data-theme"]} / ${lastWireNotice().text}`);

console.log("== polling the dialer ==");
const pollSent = [];
const pollNotices = [];
let pollRenders = 0;
let pollApplies = 0;
let pollLines = [];
const pollTimers = [];
const pollUrls = [];
let answer = { body: { seq: 0, lines: [] } };
async function fakeFetch(url, opts) {
  pollUrls.push({ url, cache: opts && opts.cache });
  if (answer.throws) throw new Error(answer.throws);
  if (answer.status) return { ok: false, status: answer.status, json: async () => ({}) };
  return { ok: true, status: 200, json: async () => answer.body };
}
const poll = new Function(
  "S",
  "send",
  "refresh",
  "applyState",
  "handleLine",
  "render",
  "notice",
  "fetch",
  "setTimeout",
  `${slice("async function poll(", "// --- interaction")}\nreturn poll;`,
)(
  S,
  (cmd) => pollSent.push(cmd),
  () => { pollSent.push("<refresh>"); },
  (msg) => { pollApplies += 1; S.applied = msg; },
  (line) => pollLines.push(line),
  () => { pollRenders += 1; },
  (text, warn) => pollNotices.push({ text: String(text), warn: !!warn }),
  fakeFetch,
  (fn, ms) => { pollTimers.push({ fn, ms }); return pollTimers.length; },
);

async function checkPolling() {
  S.seq = 0;
  S.failures = 0;
  S.started = false;
  answer = { body: { seq: 7, state: { state: "active", peer: "201" }, lines: [{ type: "contacts", items: [] }, { type: "history", items: [] }] } };
  await poll();
  check("the first poll asks for the settings and the lists",
    pollSent.includes("settings") && pollSent.includes("<refresh>") && S.started === true, JSON.stringify(pollSent));
  check("the poll carries the last sequence number and skips the cache",
    pollUrls[0].url === "api/poll?since=0" && pollUrls[0].cache === "no-store",
    `${pollUrls[0].url} cache=${pollUrls[0].cache}`);
  check("and remembers the new one", S.seq === 7, String(S.seq));
  check("a state line in the body is applied", pollApplies === 1 && S.applied.peer === "201", String(pollApplies));
  check("the lines in the body are handled in order",
    pollLines.length === 2 && pollLines[0].type === "contacts", JSON.stringify(pollLines));
  check("and the page is drawn once afterwards", pollRenders === 1, String(pollRenders));
  check("the next poll is set for the live delay", pollTimers.length === 1 && pollTimers[0].ms === 350,
    String(pollTimers[0] && pollTimers[0].ms));

  pollSent.length = 0;
  answer = { body: { seq: 9, reset: true, lines: [] } };
  await poll();
  check("a reset asks for the snapshots again instead of trusting the lists",
    pollSent.includes("<refresh>") && pollSent.includes("settings"), JSON.stringify(pollSent));

  const urlsBefore = pollUrls.length;
  answer = { status: 503 };
  await poll();
  check("a failed poll counts and retries, with the url carrying the last sequence",
    S.failures === 1 && pollUrls.length === urlsBefore + 1 && pollUrls[urlsBefore].url === "api/poll?since=9",
    `failures=${S.failures} url=${pollUrls[urlsBefore] && pollUrls[urlsBefore].url}`);
  await poll();
  check("after two failures it waits longer before trying again",
    pollTimers[pollTimers.length - 1].ms === 1500, String(pollTimers[pollTimers.length - 1].ms));
  check("and says nothing yet", pollNotices.length === 0, JSON.stringify(pollNotices));

  answer = { status: 500 };
  await poll();
  check("a third failure still says nothing", S.failures === 3 && pollNotices.length === 0,
    `failures=${S.failures} notices=${JSON.stringify(pollNotices)}`);
  answer = { throws: "connection refused" };
  await poll();
  check("the fourth failure tells the user how to start it again",
    S.failures === 4 && pollNotices.length === 1 && pollNotices[0].warn === true &&
      pollNotices[0].text.includes("voipdialer panel"), JSON.stringify(pollNotices));
  check("a failure does not draw a stale page", pollRenders === 2, String(pollRenders));

  const timersBefore = pollTimers.length;
  S.failures = 40;
  await poll();
  check("after forty failures it gives up polling", S.failures === 41 && pollTimers.length === timersBefore,
    `failures=${S.failures} timers=${pollTimers.length - timersBefore}`);

  S.failures = 1;
  answer = { body: { seq: 10, lines: [] } };
  await poll();
  check("a poll that works again clears the failure count",
    S.failures === 0 && pollTimers[pollTimers.length - 1].ms === 350,
    `failures=${S.failures} ms=${pollTimers[pollTimers.length - 1].ms}`);
}

function report() {
  console.log("");
  console.log(`passed: ${pass} failed: ${fail}`);
  process.exit(fail === 0 ? 0 : 1);
}

checkPolling().then(report, (e) => {
  console.error(e);
  process.exit(1);
});
