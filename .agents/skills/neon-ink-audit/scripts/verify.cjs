#!/usr/bin/env node
// Optional behavioral checks for the reports just built by this skill.
// Only evaluate the local template. Never run an arbitrary report's script.
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { JSDOM, VirtualConsole } = require("jsdom");

const [root, out] = process.argv.slice(2);
if (!root || !out) throw Error("Usage: node scripts/verify.cjs WORKSPACE OUTPUT");
const template = fs.readFileSync(path.join(__dirname, "../assets/report.js"), "utf8");
const read = (base, file) => fs.readFileSync(path.join(base, file));
const source = JSON.parse(read(root, "audit.json"));
const captures = new Set(source.screens.flatMap(s => [s.shot, ...(s.more ?? []).map(item => item.shot)]));
const original = (folder, key) => {
  const file = fs.readdirSync(folder).find(n => path.parse(n).name === key && /\.(jpe?g|png)$/.test(n));
  assert(file, "Missing original " + key);
  return { file, bytes: read(folder, file) };
};

async function verify(name) {
  const filename = path.join(out, name);
  const html = fs.readFileSync(filename, "utf8");
  const web = name.startsWith("web/"), embedded = name === "inline.html";
  assert(html.includes("<script>" + template + "</script>"), "Rebuild after changing report.js");
  const pack = html.match(/<script id="payload" type="application\/json">(.+?)<\/script>/s)[1];
  const data = JSON.parse(pack);
  const { screens, plan, media, sizes } = data;
  if (!embedded) assert.deepEqual(screens.map(s => s.key), source.screens.map(s => s.key));
  for (const [key, url] of Object.entries(media)) {
    if (key === "logo") continue;
    const { file, bytes } = original(path.join(root, captures.has(key) ? "captures" : "art"), key);
    if (web) assert.equal(url, "./" + file);
    else assert.match(url, /^data:image\/(png|jpeg);base64,/);
    const actual = web ? read(path.dirname(filename), file) : Buffer.from(url.split(",")[1], "base64");
    assert(actual.equals(bytes), "Original image changed in " + name + " — " + file);
    // Avoid re-parsing megabytes of data URLs on every click. Verified above.
    media[key] = "./" + file;
  }
  const errors = [];
  const consoleLog = new VirtualConsole();
  consoleLog.on("jsdomError", error => errors.push(error.message));
  const dom = new JSDOM(html.replace(pack, () => JSON.stringify(data).replaceAll("<", "\\u003c")), {
    runScripts: "outside-only", url: "https://example.test/audit/", virtualConsole: consoleLog,
  });
  const w = dom.window, doc = w.document;
  const $ = selector => doc.querySelector(selector), $$ = selector => [...doc.querySelectorAll(selector)];
  const nav = hash => {
    w.history.replaceState({}, "", "#" + hash);
    w.dispatchEvent(new w.HashChangeEvent("hashchange"));
  };
  const keypress = key => doc.body.dispatchEvent(new w.KeyboardEvent("keydown", {key, bubbles: true}));
  const click = selector => {
    assert($(selector), name + " " + w.location.hash + " " + selector);
    $(selector).click();
  };
  const act = key => click('[data-act="' + key + '"]');
  const checkStudy = label => {
    assert.equal($($("#overlay").open ? "#overlay .study" : ".study").getAttribute("aria-label"), "Proposed design for " + label);
    for (const image of $$(".study image")) assert(Object.values(media).includes(image.getAttribute("href")));
  };
  const checkHeadings = s => {
    const heads = $$(".finding-head");
    assert.equal(heads.length, s.findings.length);
    s.findings.forEach((f, i) => {
      const priority = ["", "First", "Next", "Polish"][f.level];
      assert.equal(heads[i].getAttribute("aria-label"), `${f.index}. ${f.kind}, ${priority}. ${f.title}`);
    });
  };
  const change = (key, value) => {
    const el = $('[data-f="' + key + '"]');
    el.value = value;
    el.dispatchEvent(new w.Event("input", {bubbles: true}));
  };
  let printed = 0;
  w.scrollTo = () => {};
  w.HTMLElement.prototype.scrollIntoView = () => {};
  w.HTMLDialogElement.prototype.showModal = function () { this.open = true; };
  w.HTMLDialogElement.prototype.close = function () { this.open = false; this.dispatchEvent(new w.Event("close")); };
  w.Image = class {
    set src(value) {
      assert(Object.values(media).includes(value), "Unresolved print image");
      queueMicrotask(() => this.onload());
    }
  };
  w.print = () => {
    printed++;
    w.dispatchEvent(new w.Event("beforeprint"));
    assert.match($(".print-intro p").textContent, /^Audit summary · /);
    assert.equal($$(".print-plate").length, screens.length + (plan ? 1 : 0));
    w.dispatchEvent(new w.Event("afterprint"));
  };
  try {
    w.eval(template);
    assert.equal($('meta[name="robots"]').content, "noindex");
    assert.equal(Boolean($('link[rel="canonical"]')), web);
    assert(!$("script[src],iframe,link[rel=stylesheet]"));
    assert.equal($("#main h1").textContent, screens[0].title);
    if (embedded) {
      const style = w.getComputedStyle($(".page"));
      assert.equal(style.paddingTop, "15px");
      assert.equal(style.paddingBottom, "4px");
    }
    let count = 0;
    for (const [i, s] of screens.entries()) {
      act("index");
      click('.pick-row[href="#s/' + s.key + '/1/0/0"]');
      assert.equal($("#main h1").textContent, s.title);
      assert.equal($(".original").getAttribute("src"), media[s.shot]);
      assert.equal($$(".pin").length, s.findings.length);
      checkHeadings(s);
      for (const f of s.findings) {
        act("pin-" + f.index);
        if (!embedded) assert.equal(w.location.hash, "#s/" + s.key + "/" + f.index + "/0/0");
        assert.equal($(".chosen .hn strong").textContent, f.title);
        assert.equal($(".chosen .advice p").textContent, f.change);
        assert.equal($(".chosen .check p").textContent, f.check);
        const head = $(".chosen .finding-head");
        for (const folded of [true, false]) {
          head.click();
          assert.equal(head.nextElementSibling.hidden, folded);
          assert.equal(head.getAttribute("aria-expanded"), String(!folded));
          const expected = doc.createElementNS("http://www.w3.org/2000/svg", "svg");
          expected.innerHTML = data.icons[folded ? "ChevronDown" : "ChevronUp"];
          assert.equal(head.querySelector("svg").innerHTML, expected.innerHTML);
        }
        act("detail");
        assert.equal($$(".detail-svg").length, f.witness ? 2 : 1);
        act("detail");
        count++;
      }
      for (const visible of [true, false]) {
        if (!visible) keypress("a");
        assert.equal(Boolean($(".marks")), visible);
        keypress("d");
        const marks = $('[data-act="pins"]');
        assert.equal(marks.title, "Show annotations");
        assert.equal(marks.getAttribute("aria-label"), marks.title);
        assert.equal(marks.getAttribute("aria-pressed"), "false");
        const eye = doc.createElementNS("http://www.w3.org/2000/svg", "svg");
        eye.innerHTML = data.icons.EyeOff;
        assert.equal(marks.querySelector("svg").innerHTML, eye.innerHTML);
        keypress("a");
        assert($(".marks") && !$(".detail-svg"));
      }
      act("zoom-original"); assert($("#overlay").open);
      assert.equal($(".big-original").getAttribute("src"), media[s.shot]);
      act("actual-size"); assert($(".pixels")); act("close");
      s.more.forEach((item, j) => {
        act("take-" + (j + 1));
        assert.equal($(".original").getAttribute("src"), media[item.shot]);
        assert(!$(".pin"));
      });
      if (s.more.length) act("take-0");
      if (s.idea) {
        act("view-1"); checkStudy(s.short); assert(!$(".original"));
        act("zoom-proposal"); assert($("#overlay").open); act("close");
        act("view-2"); checkStudy(s.short); checkHeadings(s); assert($(".original"));
        keypress("v"); assert(!$(".study"));
      } else {
        assert(!$(".seg")); keypress("v"); assert($(".original") && !$(".study"));
      }
      if (i + 1 < screens.length) {
        keypress("ArrowRight");
        assert.equal($("#main h1").textContent, screens[i + 1].title);
      }
    }
    click('nav a[href="#findings"]');
    assert.equal($$(".finding-row").length, count);
    change("kind", "UX");
    assert.equal($$(".finding-row").length, screens.flatMap(s => s.findings).filter(f => f.kind === "UX").length);
    change("q", "absent " + "q".repeat(70)); assert($(".nohits")); act("reset");
    assert.equal($$(".finding-row").length, count);
    click('nav a[href="#method"]');
    assert.equal($$(".contrast-row").length, data.swatches.length);
    if (!embedded) {
      nav("decisions"); assert($(".decision"));
      if (plan) {
        nav("plan");
        assert.equal($$(".step-list article").length, plan.steps.length);
        for (const c of plan.concepts) { act("large-" + c.key); checkStudy(c.title); act("close"); }
      }
      const target = screens.at(-1);
      nav("s/" + target.key + "/1/2/0");
      assert.equal($("#main h1").textContent, target.title);
      assert.equal(Boolean($(".study")), Boolean(target.idea));
      assert.equal($('[data-act="print"]').title, "Print audit summary");
      act("print");
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(printed, 1);
      assert(!$(".print-plate"));
    }
    assert.deepEqual(errors, []);
    const totals = [[screens.length, "screen"], [count, "finding"], [Object.keys(sizes).length, "original"]];
    console.log(name, totals.map(([n, what]) => n + " " + what + (n === 1 ? "" : "s")).join(", "), "verified");
  } finally {
    w.close();
  }
}

(async () => {
  await verify("report.html");
  for (const name of ["web/index.html", "inline.html"]) {
    if (fs.existsSync(path.join(out, name))) await verify(name);
  }
})().catch(error => { console.error(error.stack.slice(0, 900)); process.exitCode = 1; });
