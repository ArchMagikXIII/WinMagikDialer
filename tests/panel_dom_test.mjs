// Drives gui/panel.html's own script against a stub DOM, so the messages tab's
// layout logic is checked without a browser: the conversation list stays beside
// the open thread, the open row is marked, every row names the contact with the
// number under it, a thread opened by name settles on the number, and a thread
// holds every message stored for it, oldest first.
//
//   node tests/panel_dom_test.mjs [path/to/panel.html]
//
// The page is the only part of the messages tab written in JavaScript; the
// dialer side is covered by the Zig tests, so this needs no server and no SIP.
// It runs on any machine with node, which is what the Windows suite asks for.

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
  return {
    selector,
    innerHTML: "",
    textContent: "",
    value: "",
    disabled: false,
    placeholder: "",
    scrollTop: 0,
    scrollHeight: 100,
    dataset: {},
    style: {},
    classList: {
      toggle(name, on) {
        (on === undefined ? !classes.has(name) : on) ? classes.add(name) : classes.delete(name);
      },
      add(name) { classes.add(name); },
      remove(name) { classes.delete(name); },
      contains(name) { return classes.has(name); },
    },
    addEventListener() {},
    appendChild() {},
    closest() { return null; },
    querySelectorAll() { return []; },
  };
}

const elements = new Map();
const document = {
  querySelector(selector) {
    if (!elements.has(selector)) elements.set(selector, element(selector));
    return elements.get(selector);
  },
  querySelectorAll() { return []; },
  addEventListener() {},
  documentElement: element("html"),
};

// The last three statements of the page start the panel (wire, render, poll);
// this drives render() and the thread functions directly instead.
const body = script
  .replace("setInterval(renderDial, 500);", "")
  .replace(/\nwire\(\);\nrender\(\);\npoll\(\);/g, "");

const probe = `
const failures = [];
let checks = 0;
function check(ok, what) { checks += 1; if (!ok) failures.push(what); }

check(MISSING.length === 0, "every selector in the page has its element: " + MISSING.join(", "));

S.tab = "msgs";
S.contacts = [{ name: "Ada Lovelace", number: "3522052062" }];
handleLine({ type: "threads", items: [
  { peer: "3522052062", last: "the first thing", at: 1797269093837, unread: 0, count: 2 },
  { peer: "3525028194", last: "a long one", at: 1797022096253, unread: 3, count: 1 },
]});
render();

const list = $("#threadlist").innerHTML;
check(list.includes("Ada Lovelace"), "a row names the contact it was sent to");
check(list.includes('<span class="num">3522052062</span>'), "the number sits under the name");
check(list.includes('data-peer="3525028194"'), "a number nobody saved is a row too");
check(list.includes('title="Ada Lovelace \u00b7 3522052062"'), "a row keeps the whole name for its tooltip");
check(!$("#msgs-index").classList.contains("hidden"), "the conversation list is never hidden");
check(!$("#msgs-thread").classList.contains("hidden"), "the thread pane is always there");
check($("#threadpeer").textContent === "no conversation open", "an empty pane says so");
check($("#draft").disabled === true, "the composer is off with nothing open");
check($("#send").disabled === true, "so is send, with nothing open");
check($("#threadcall").disabled === true, "call is off with nothing open");
check($("#threadai").disabled === true, "ai is off with nothing open");
check($("#bubbles").innerHTML.includes("pick a conversation"), "the empty pane says what to do");

openThread("Ada Lovelace");
check(S.openPeer === "3522052062", "a contact name opens the number, got " + S.openPeer);
check($("#threadpeer").textContent === "Ada Lovelace · 3522052062", "the header carries name and number");
check($("#threadlist").innerHTML.includes('class="wrap open"'), "the open row is marked");
check($("#draft").disabled === false, "the composer is live in a thread");
check($("#send").disabled === false && $("#threadcall").disabled === false, "send and call come back with the thread");
check(!$("#msgs-index").classList.contains("hidden"), "the list stays visible beside the open thread");
check(!$("#msgs-thread").classList.contains("hidden"), "and so does the thread");

handleLine({ type: "thread", peer: "3522052062", asked: "Ada Lovelace", items: [
  { dir: "out", text: "hello there", at: 1797269093837 },
  { dir: "in", text: "hi back", at: 1797269100000 },
]});
render();
const bubbles = $("#bubbles").innerHTML;
check(S.openPeer === "3522052062", "the reply settles the thread on the number");
check(bubbles.includes("hello there") && bubbles.includes("hi back"), "both messages are in the thread");
check(bubbles.indexOf("hello there") < bubbles.indexOf("hi back"), "oldest message first");

openThread("3525028194");
check(S.openPeer === "3525028194", "the next conversation opens from the list");
check($("#threadlist").innerHTML.split('class="wrap open"').length === 2, "exactly one row is marked");
check($("#bubbles").innerHTML.includes("no messages yet"), "the previous bubbles are gone");

// A number nobody saved can be saved from the open thread; one that is already
// in the book has nothing to add, so the button says so and stays off.
check($("#threadsave").disabled === false, "an unsaved number can be added from its thread");
openThread("Ada Lovelace");
check($("#threadsave").disabled === true, "a saved contact has nothing to add");

// The index column is narrow, so its controls have to be laid out for it: the
// find box asks for less, and the new-conversation field and button each take a
// full line instead of shrinking beside each other.
check(PAGE_HTML.includes('placeholder="find messages"'), "the find box asks for messages, not a sentence");
check(/id="newpeer"[^>]*placeholder="new message to"/.test(PAGE_HTML), "the new-conversation field says what it is for");
check(/#msgs-index \.row \{ flex-wrap: wrap; \}/.test(PAGE_HTML), "the index column wraps its controls");
check(/#newpeer, #newopen \{ flex: 1 0 100%; \}/.test(PAGE_HTML), "the field and its button take a full line each");
check(PAGE_HTML.indexOf('id="newpeer"') < PAGE_HTML.indexOf('id="newopen"'), "the field comes before the button");

const before = $("#threadlist").innerHTML;
render();
check($("#threadlist").innerHTML === before, "a poll with the same data does not repaint the list");

// A 40,000-entry book arrives whole (the dialer's cap is 40,000) and the tab
// paints only the first 200 matches, so the page stays responsive.
S.tab = "contacts";
S.search = "";
S.contacts = Array.from({ length: 4500 }, (_, i) => ({
  name: "Person " + i,
  number: "10" + String(10000 + i),
}));
render();
const painted = $("#contactlist").innerHTML.split("<li").length - 1;
check(painted === 200, "the contacts tab paints 200 rows at most, got " + painted);
check($("#contactmeta").textContent.indexOf("4500 of 4500") === 0,
  "the contacts tab still counts every entry, got " + $("#contactmeta").textContent);

if (failures.length > 0) {
  console.error("FAIL " + failures.join("\\nFAIL "));
  process.exitCode = 1;
} else {
  console.log("panel page: " + checks + " checks passed (" + PAGE_PATH + ")");
}
`;

const sandbox = {
  document,
  location: { search: "" },
  fetch: () => new Promise(() => {}),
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
};

new Function(...Object.keys(sandbox), body + probe)(...Object.values(sandbox));
