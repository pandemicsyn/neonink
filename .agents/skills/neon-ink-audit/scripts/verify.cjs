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
// The model trims text and fills in omitted fields with null or an empty list.
const written = value => {
  if (typeof value === "string") return value.trim();
  if (Array.isArray(value)) return value.map(written);
  if (!value || typeof value !== "object") return value;
  return Object.fromEntries(Object.entries(value)
    .filter(([, v]) => v !== null && !(Array.isArray(v) && !v.length)).map(([key, v]) => [key, written(v)]));
};
const selectionOmits = ["plan", "priorities", "keep", "tests", "principles"];

async function verify(name) {
  const filename = path.join(out, name);
  const html = fs.readFileSync(filename, "utf8");
  const web = name.startsWith("web/"), embedded = name === "inline.html";
  assert(html.includes("<script>" + template + "</script>"), "Rebuild after changing report.js");
  const pack = html.match(/<script id="payload" type="application\/json">(.+?)<\/script>/s)[1];
  const data = JSON.parse(pack);
  const { screens, plan, media, sizes } = data;
  if (!embedded) assert.deepEqual(screens.map(s => s.key), source.screens.map(s => s.key));
  let id = 0;
  const authored = new Map(source.screens.map(s => [s.key, {
    ...s, basis: s.basis ?? sizes[s.shot]?.[0],
    findings: s.findings.map((f, i) => ({...f, index: i + 1, id: ++id})),
  }]));
  for (const s of screens) assert.deepEqual(written(s), written(authored.get(s.key)), "Packaged screen changed: " + s.key);
  for (const [key, value] of Object.entries(source)) {
    if (key === "screens" || embedded && selectionOmits.includes(key)) continue;
    assert.deepEqual(written(data[key]), written(value), "Packaged " + key + " changed");
  }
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
  const checkLinks = (selector, items) => assert.deepEqual(
    $$(selector + " a.out").map(a => [a.getAttribute("href"), a.textContent.trim()]),
    items.map(item => [item.url, item.label]));
  const checkDrawing = key => {
    const expected = doc.createElement("div");
    expected.innerHTML = data.mock[key].replace(/ href="@@([a-z0-9-]+)@@"/g, (_, image) => ` href="${media[image]}"`);
    assert.equal($("#overlay .zpart").innerHTML, expected.innerHTML, "Viewer shows the wrong design: " + key);
  };
  let printed = 0, alerts = 0, held;
  w.alert = () => { alerts++; };
  w.scrollTo = () => {};
  w.HTMLElement.prototype.scrollIntoView = () => {};
  w.HTMLDialogElement.prototype.showModal = function () { this.open = true; };
  w.HTMLDialogElement.prototype.close = function () { this.open = false; this.dispatchEvent(new w.Event("close")); };
  w.Image = class {
    set src(value) {
      assert(Object.values(media).includes(value), "Unresolved print image");
      if (held) held.push({value, image: this});
      else queueMicrotask(() => this.onload());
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
        const areas = f.witness ? [f.box, f.witness] : [f.box], crops = $$(".detail-svg");
        assert.equal(crops.length, areas.length);
        areas.forEach(([left, top, width, height], j) => {
          const image = crops[j].querySelector("image");
          assert.equal(image.getAttribute("href"), media[s.shot]);
          assert.equal(Number(image.getAttribute("width")), s.basis);
          const [x, y, across, down] = crops[j].getAttribute("viewBox").split(" ").map(Number), slack = 1e-6;
          assert(x <= left + slack && y <= top + slack && x + across >= left + width - slack
            && y + down >= top + height - slack, "Detail misses its marked area: " + s.key + "#" + f.index);
          // A crop adds some context, so it may include a related area nearby but never one this far away.
          const other = areas[1 - j];
          if (!other) return;
          const gap = (a, b, c, d) => Math.max(c - (a + b), a - (c + d));
          const apart = gap(left, width, other[0], other[2]) >= Math.max(.3 * s.basis, 1.5 * height)
            || gap(top, height, other[1], other[3]) >= .3 * s.basis;
          assert(!apart || gap(x, across, other[0], other[2]) >= -slack || gap(y, down, other[1], other[3]) >= -slack,
            "Detail includes the other marked area: " + s.key + "#" + f.index);
        });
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
      act("actual-size"); assert($(".pixels"));
      assert.equal($(".zpart").style.width, sizes[s.shot][0] + "px");
      assert.equal($(".zoom-toggle").getAttribute("aria-label"), "Fit to window");
      act("actual-size"); assert(!$(".pixels"));
      assert.equal($(".zpart").style.width, ""); act("close");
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
      checkLinks(".sources", s.sources);
      if (s.idea) {
        act("view-2");
        for (const j of s.findings.keys()) {
          $$(".finding-head")[j].click();
          assert(!$(".finding-body[hidden]"), "Compare hides a finding");
          assert.deepEqual($$(".finding-head").map(head => head.getAttribute("aria-pressed")),
            s.findings.map((_, n) => String(n === j)));
        }
        act("zoom-proposal");
        checkDrawing(s.key);
        act("close"); act("view-0");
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
    const known = screens.at(-1), last = known.findings.at(-1);
    change("q", last.title.trim().split(/[\r\n]/, 1)[0]);
    assert($('.finding-row[href="#s/' + known.key + "/" + last.index + '/0/0"]'), "Search misses a known title");
    change("q", "absent " + "q".repeat(70)); assert($(".nohits")); act("reset");
    assert.equal($$(".finding-row").length, count);
    click('nav a[href="#method"]');
    assert.equal($$(".contrast-row").length, data.swatches.length);
    checkLinks(".bench", data.references);
    if (!embedded) {
      nav("decisions"); assert($(".decision"));
      const findings = screens.flatMap(s => s.findings.map(f => ({s, f})));
      const highest = Math.min(...findings.map(({f}) => f.level));
      const linked = data.priorities.length
        ? data.priorities.flatMap(item => item.refs).map(ref => findings.find(({s, f}) => s.key + "#" + f.index === ref))
        : findings.filter(({f}) => f.level === highest);
      assert.equal($$(".decision .see").length, linked.length);
      linked.forEach(({s, f}, j) => {
        nav("decisions"); $$(".decision .see")[j].click();
        assert.equal($("#main h1").textContent, s.title);
        assert.equal($(".chosen .hn strong").textContent, f.title);
      });
      if (plan) {
        nav("plan");
        assert.equal($$(".step-list article").length, plan.steps.length);
        for (const c of plan.concepts) { act("large-" + c.key); checkStudy(c.title); act("close"); }
      }
      const target = screens.at(-1);
      for (const c of plan?.concepts ?? []) { nav("plan"); act("large-" + c.key); checkDrawing(c.key); act("close"); }
      nav("s/" + target.key + "/1/2/0");
      assert.equal($("#main h1").textContent, target.title);
      assert.equal(Boolean($(".study")), Boolean(target.idea));
      assert.equal($('[data-act="print"]').title, "Print audit summary");
      act("print");
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(printed, 1);
      assert(!$(".print-plate"));
      const settle = () => new Promise(resolve => setImmediate(resolve));
      for (const fails of [true, false]) {
        held = []; printed = 0; alerts = 0;
        act("print");
        const shown = $$("#print img, #print image").map(el => el.getAttribute("src") || el.getAttribute("href"));
        assert.deepEqual(held.map(item => item.value).sort(), [...new Set(shown)].sort());
        const final = held.pop().image;
        for (const {image} of held) image.onload();
        await settle();
        assert.equal(printed, 0, "Printed before every image loaded");
        assert($('[data-act="print"]').disabled);
        if (fails) final.onerror(); else final.onload();
        await settle();
        assert.equal(printed, fails ? 0 : 1);
        assert.equal(alerts, fails ? 1 : 0);
        assert(!$(".print-plate") && !$('[data-act="print"]').disabled);
      }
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
