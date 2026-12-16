// Drives gui/panel.html's own script against a stub DOM: the panel version on
// screen, the contacts and calls rows with their text buttons opening the AAWS
// Messages board at the right number, the board frame loading only when the
// Msgs tab is opened, the theme in the markup, and an incoming call switching
// to the Dial tab and posting "ring" to the Windows host.
//
//   node tests/panel_dom_test.mjs [path/to/panel.html]
//
// It needs no dialer and no PBX, only node, which every Windows runner has.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const page = process.argv[2] || path.join(here, "..", "gui", "panel.html");
const html = fs.readFileSync(page, "utf8");

// The page's script is the largest inline one; the small block before it only
// adds the `standalone` class when the host launches it with ?app=1.
const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
const script = scripts.sort((a, b) => b.length - a.length)[0];
if (!script) {
  console.error("no inline script in " + page);
  process.exit(1);
}

// Every `#id` the script reaches for has to exist in the markup: a selector
// that lost its element is a null at start-up, not a test failure, in a browser.
const ids = new Set();
for (const match of script.matchAll(/\$\(\s*"#([A-Za-z0-9_-]+)"\)/g)) ids.add(match[1]);
const missing = [...ids].filter((id) => !html.includes('id="' + id + '"'));

function element(selector) {
  const classes = new Set();
  const el = {
    selector,
    innerHTML: "",
    textContent: "",
    value: "",
    disabled: false,
    hidden: false,
    placeholder: "",
    scrollTop: 0,
    scrollHeight: 100,
    dataset: {},
    attrs: {},
    style: {},
    tagName: "DIV",
    classList: {
      toggle(name, on) {
        (on === undefined ? !classes.has(name) : on) ? classes.add(name) : classes.delete(name);
      },
      add(name) { classes.add(name); },
      remove(name) { classes.delete(name); },
      contains(name) { return classes.has(name); },
    },
    setAttribute(name, value) { el.attrs[name] = String(value); },
    getAttribute(name) { return el.attrs[name] || ""; },
    addEventListener() {},
    appendChild() {},
    focus() {},
    closest() { return null; },
    querySelectorAll() { return []; },
  };
  return el;
}

const elements = new Map();
const document = {
  querySelector(selector) {
    if (!elements.has(selector)) elements.set(selector, element(selector));
    return elements.get(selector);
  },
  getElementById(id) { return document.querySelector("#" + id); },
  querySelectorAll() { return []; },
  addEventListener() {},
  documentElement: element("html"),
};

const posted = [];
const sent = [];
const window = { chrome: { webview: { postMessage: (msg) => posted.push(msg) } } };

// The last three statements of the page start the panel (wire, render, poll);
// this drives render() and the interaction functions directly instead.
const body = script
  .replace("setInterval(renderDial, 500);", "")
  .replace(/\nwire\(\);\nrender\(\);\npoll\(\);/g, "");

const probe = `
const failures = [];
let checks = 0;
function check(ok, what) { checks += 1; if (!ok) failures.push(what); }

check(MISSING.length === 0, "every selector in the page has its element: " + MISSING.join(", "));
check(PAGE_HTML.includes('id="boardframe"'), "the Msgs tab carries the board frame");
check(PAGE_HTML.includes('const BOARD_URL = "http://10.0.0.150:8089/m"'), "the board address is the AAWS Messages page");
check(PAGE_HTML.includes('const DEFAULT_THEME = "warm"'), "the default theme is warm");
check(document.documentElement.getAttribute("data-theme") === "warm", "the theme is set before anything renders");

S.account = "101";
S.domain = "10.0.0.145";
S.registered = true;
S.contacts = [{ name: "Ada Lovelace", number: "3522052062" }];
S.history = [{ id: "c1", peer: "3522052062", dir: "in", status: "answered", at: 1797269093837 }];
render();
check($("#domain").textContent.includes("panel v" + PANEL_VERSION), "the header shows the panel version: " + $("#domain").textContent);
check($("#contactlist").innerHTML.includes("Ada Lovelace"), "a contact row is drawn");
check($("#contactlist").innerHTML.includes('data-text="3522052062"'), "the contact row carries a text button");
check($("#calllist").innerHTML.includes('data-text="3522052062"'), "the call row carries a text button");
check($("#contactmeta").textContent === "1 contacts", "the footer counts the contacts, got " + $("#contactmeta").textContent);

S.tab = "contacts";
openBoardNumber("+1 (352) 205-2062");
check(S.tab === "msgs", "a text button switches to the Msgs tab, got " + S.tab);
check($("#boardframe").getAttribute("src") === BOARD_URL + "?num=3522052062",
  "the board opens that number's thread, got " + $("#boardframe").getAttribute("src"));
openBoardNew();
check($("#boardframe").getAttribute("src") === BOARD_URL + "?new=1", "+ new opens the compose screen");
openBoardList();
check(/^http:\\/\\/10\\.0\\.0\\.150:8089\\/m\\?t=\\d+$/.test($("#boardframe").getAttribute("src")),
  "board reloads the list cache-busted, got " + $("#boardframe").getAttribute("src"));

$("#number").value = "";
S.peer = "3525550100";
textDialled();
check($("#boardframe").getAttribute("src") === BOARD_URL + "?num=3525550100",
  "Dial's text button uses the call's peer when the box is empty");

switchTab("dial");
$("#number").value = "";
typeKey("1");
check($("#number").value === "1", "the keypad types into the number");
dial();
render();
check(SENT[SENT.length - 1] === "call 1", "dial sends the call command, got " + SENT[SENT.length - 1]);
check(S.dialing === true && $("#call").disabled === true && $("#call").textContent === "Dialing...",
  "Call is held disabled and says Dialing..., got " + $("#call").textContent);
check($("#number").value === "1", "the number stays while dialing");
clearDialing();

S.tab = "calls";
S.incoming = false;
S.waiting = false;
applyState({ state: "idle" });
applyState({ state: "ringing_in" });
check(S.tab === "dial", "an incoming call switches to the Dial tab, got " + S.tab);
check(POSTED.includes("ring"), "an incoming call posts ring to the Windows host");

applyState({ state: "active", peer: "201" });
$("#number").value = "201";
applyState({ state: "idle" });
check($("#number").value === "", "a finished call clears the number box");

if (failures.length > 0) {
  console.error("FAIL " + failures.join("\\nFAIL "));
  process.exitCode = 1;
} else {
  console.log("panel page: " + checks + " checks passed (" + PAGE_PATH + ")");
}
`;

const sandbox = {
  document,
  window,
  location: { search: "" },
  fetch: (_url, opts) => {
    if (opts && typeof opts.body === "string") sent.push(opts.body);
    return new Promise(() => {});
  },
  setInterval: () => 0,
  setTimeout: () => 0,
  clearTimeout() {},
  clearInterval() {},
  localStorage: { getItem: () => null, setItem() {} },
  URLSearchParams,
  console,
  // Read by the probe: the selectors with no element, the page under test, and
  // its markup for the layout the stub DOM cannot measure.
  MISSING: missing,
  PAGE_PATH: page,
  PAGE_HTML: html,
  POSTED: posted,
  SENT: sent,
};

new Function(...Object.keys(sandbox), body + probe)(...Object.values(sandbox));
