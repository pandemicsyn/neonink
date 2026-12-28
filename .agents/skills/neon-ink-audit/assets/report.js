// No framework, external requests or storage. The same document also opens via file://.
(() => {
  "use strict";
  const $ = selector => document.querySelector(selector);
  const audit = JSON.parse($("#payload").textContent);
  const { screens, sizes, files, media, mock, icons, plan } = audit;
  const embedded = document.documentElement.classList.contains("embed");
  const main = $("#main"), dialog = $("#overlay");
  const all = screens.flatMap(screen => screen.findings.map(f => ({ ...f, screen })));
  const first = all.filter(f => f.level === 1);
  const levels = ["", "First", "Next", "Polish"];
  const views = ["Actual app", "Proposed", "Compare"];
  const navigation = new Map([["s", "Screens"], ["findings", "Findings"]]);
  if (!embedded) navigation.set("decisions", "Priorities");
  if (plan) navigation.set("plan", plan.label);
  navigation.set("method", "Method");

  const esc = value => String(value).replaceAll("&", "&amp;").replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;").replaceAll('"', "&quot;");
  const icon = (name, size = 16) => `<svg aria-hidden="true" width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${icons[name]}</svg>`;
  const nn = n => String(n).padStart(2, "0");
  const clamp = (n, a, b) => Math.min(b, Math.max(n, a));
  const plural = (n, label) => `${n} ${label}${n === 1 ? "" : "s"}`;
  const count = Object.keys(sizes).length;
  const totals = [plural(count, "original capture"), plural(screens.length, "screen"), plural(all.length, "finding")].join(" · ");
  const attr = (key, v) => ` ${key}="${esc(v)}"`;
  const pressed = on => attr("aria-pressed", Boolean(on));
  const button = (action, name, html, cls = "plain ib", attrs = "") =>
    `<button type="button" data-act="${action}" class="${cls}" aria-label="${esc(name)}" title="${esc(name)}"${attrs}>${html}</button>`;
  const link = (target, html, cls = "", attrs = "") =>
    `<a href="#${esc(target)}" class="${cls}"${attrs}>${html}</a>`;
  const ref = item => `<a class="out" href="${esc(item.url)}" target="_blank" rel="noopener noreferrer">${esc(item.label)} ${icon("ArrowUpRight", 13)}</a>`;
  const text = str => str.split(/\n\s*\n/).map(p => `<p>${esc(p)}</p>`).join("");
  const heading = (label, title, description) =>
    `<div class="page-title"><span class="over">${esc(label)}</span><h1>${esc(title)}</h1><p>${esc(description)}</p></div>`;
  // Only our bundled icons and validated drawing elements are inserted as markup.
  const study = key => mock[key].replace(/ href="@@([a-z0-9-]+)@@"/g, (_, name) => ` href="${media[name]}"`);
  const route = (s, index = 1, mode = 0, take = 0) => `s/${s.key}/${index}/${mode}/${take}`;
  const shot = (s, take) => take ? s.more[take - 1].shot : s.shot;
  const filters = () => ({ q: "", kind: "", level: "", area: "" });
  const announce = message => { $("#live").textContent = message; };

  let current, lastScreen = route(screens[0]), filter = filters(), pins = true, detail = false;
  let zoom, printing = false, internalRoute = "";

  function readLocation() {
    let [page, key, index, mode, take] = (internalRoute || location.hash.slice(1)).split("/");
    if (!navigation.has(page)) page = plan && page === plan.label.toLowerCase() ? "plan" : "s";
    if (page !== "s") return { page };
    const s = screens.find(item => item.key === key) || screens[0];
    const f = s.findings[Number(index) - 1] || s.findings[0];
    mode = s.idea && ["1", "2"].includes(mode) ? Number(mode) : 0;
    take = mode === 1 || !Number.isInteger(+take) ? 0 : clamp(+take, 0, s.more.length);
    return { page, s, f, mode, take, i: screens.indexOf(s) };
  }

  function header() {
    const brand = `<img class="logo" src="${media.logo}" width="30" height="30" alt=""><b>Neon Ink</b><span class="slash">/</span><span>${embedded ? "Audit selection" : "Interface audit"}</span>`;
    const nav = Array.from(navigation, ([page, title]) => {
      const badge = page === "findings" ? `<span class="ncount">${all.length}</span>` : "";
      return link(page === "s" ? lastScreen : page, esc(title) + badge, "navlink",
        current.page === page ? attr("aria-current", "page") : "");
    }).join("");
    $("#masthead").innerHTML = `<div class="bar">${link(route(screens[0]), brand, "brand")}
      <nav aria-label="Report">${nav}</nav>
      <div class="tools"><span class="ed">${esc(audit.version)} · ${plural(count, "capture")}</span>
      ${embedded ? "" : button("print", "Print audit summary", icon("Printer", 17))}
      ${button("keys", "Keyboard shortcuts", icon("CircleHelp", 18))}</div></div>`;
  }

  function sideButton(dir) {
    const target = screens[current.i + dir], previous = dir < 0;
    const name = (previous ? "Previous" : "Next") + " screen";
    const arrow = icon(previous ? "ChevronLeft" : "ChevronRight", 19);
    if (!target) return `<button type="button" class="plain ib" disabled aria-label="${name}">${arrow}</button>`;
    const label = name + ", " + target.short;
    return link(route(target), arrow, "plain ib", attr("aria-label", label) + attr("title", label));
  }

  function modes() {
    if (!current.s.idea) return "";
    return `<div class="seg" role="group" aria-label="View">${views.map((name, i) =>
      button("view-" + i, name, (i === 2 ? icon("Columns2", 14) : "") + name, "mode", pressed(current.mode === i))
    ).join("")}</div>`;
  }

  // Coordinates refer to the width used by the author. Scale the overlay,
  // the magnifier and the pixel viewer against the same original image.
  function markers(s, active, interactive) {
    const [width, height] = sizes[s.shot], w = s.basis, h = w * height / width;
    const rect = ([x, y, a, b], cls) => `<span aria-hidden="true" class="framebox ${cls}"
      style="left:${x / w * 100}%;top:${y / h * 100}%;width:${a / w * 100}%;height:${b / h * 100}%"></span>`;
    return `<div class="marks">${s.findings.map(f => {
      const on = f.index === active, [x, y, a, b] = f.box;
      const [px, py] = f.pin || [x < w * .05 ? x + a : x, y < h * .05 ? y + b : y];
      const style = `left:clamp(12px, ${px / w * 100}%, 100% - 12px);top:clamp(12px, ${py / h * 100}%, 100% - 12px)`;
      const pin = interactive
        ? button("pin-" + f.index, `${f.index}. ${f.title}`, f.index, on ? "pin on" : "pin", attr("style", style) + pressed(on))
        : `<span class="pin printpin" style="${style}">${f.index}</span>`;
      return rect(f.box, on ? "on" : "") + (on && f.witness ? rect(f.witness, "paired") : "") + pin;
    }).join("")}</div>`;
  }

  function magnify(s, [x, y, a, b], label) {
    const [width, height] = sizes[s.shot], w = s.basis, h = w * height / width;
    const cw = Math.min(w, Math.max(w * .30, a + w * .045, b * 1.32));
    const ch = Math.min(h, Math.max(w * .11, b + w * .043, Math.min(w * .27, cw / 2.7)));
    const crop = [clamp(x - (cw - a) / 2, 0, w - cw), clamp(y - (ch - b) / 2, 0, h - ch), cw, ch];
    return `<div><svg class="detail-svg" viewBox="${crop.join(" ")}" role="img" aria-label="${esc(label)}" overflow="hidden">
      <image width="${w}" height="${h}" href="${media[s.shot]}"/></svg></div>`;
  }

  function evidence(s, finding, take = 0, interactive = true) {
    const file = shot(s, take), [w, h] = sizes[file];
    const alt = take ? s.more[take - 1].caption : s.short + ". " + s.trial;
    if (interactive && !take && detail) {
      return `<div class="closeup">${magnify(s, finding.box, finding.title)}
        ${finding.witness ? magnify(s, finding.witness, "Related detail in the same capture") : ""}</div>`;
    }
    return `<div class="capture" style="--ar:${w}/${h};--aspect:${w / h}">
      <img class="original" width="${w}" height="${h}" src="${media[file]}" alt="${esc(alt)}">
      ${!take && (!interactive || pins) ? markers(s, interactive ? finding.index : 0, interactive) : ""}</div>`;
  }

  function figure(proposed) {
    const { s, f, mode, take } = current;
    const crop = detail && !take && !proposed;
    const marked = pins && !crop;
    const annotations = take || proposed ? "" :
      button("pins", marked ? "Hide annotations" : "Show annotations",
        icon(marked ? "Eye" : "EyeOff") + "<span>Marks</span>", marked ? "tool active" : "tool", pressed(marked)) +
      button("detail", crop ? "Return to the whole app window" : "Magnify the marked area",
        icon(crop ? "Minimize2" : "ScanSearch") + (crop ? "<span>Whole</span>" : "<span>Detail</span>"),
        crop ? "tool active" : "tool", pressed(crop));
    const tag = proposed
      ? `<span class="stamptag concept">${icon("PencilRuler", 15)} Proposed design</span><span class="note hide-narrow">Mockup</span>`
      : `<span class="stamptag">${icon("Camera")} ${crop ? "Actual detail" : "Actual app"}</span>
        <span class="note hide-narrow">${crop ? "From this capture" : take ? "Related capture" : "Build " + esc(audit.build)}</span>`;
    const img = proposed ? `<div class="concept-img">${study(s.key)}</div>` : evidence(s, f, take);
    const enlarge = button(proposed ? "zoom-proposal" : "zoom-original",
      proposed ? "Enlarge proposed design" : "Inspect full-resolution capture", icon("Maximize2", 15), "tool enlarge");
    const related = !proposed && s.more.length ? `<div class="related" role="group" aria-label="Captures">
      ${["Main capture", ...s.more.map(v => v.label)].map((label, i) =>
        button("take-" + i, label, (i ? "" : icon("Image", 14)) + esc(label), "evi", pressed(take === i))
      ).join("")}</div>` : "";
    const description = proposed ? s.idea : take ? s.more[take - 1].caption : s.trial;
    return `<figure class="plate ${proposed ? "design-plate" : "original-plate"}">
      <div class="platebar"><div class="badgegroup">${tag}</div><div class="plate-controls">${annotations}${enlarge}</div></div>
      <div class="surface${crop ? " detail" : ""}${mode === 2 ? " pair" : ""}">${img}</div>${related}
      <figcaption><b>${proposed ? "Design intent" : take ? "What changed" : "Walkthrough"}</b> ${esc(description)}</figcaption></figure>`;
  }

  function note(f) {
    const { s, mode } = current, active = current.f === f, pair = mode === 2;
    const id = s.key + "-n-" + f.index;
    const label = `<span class="fnum">${f.index}</span>
      <span class="hn"><span class="metadata"><span class="type">${f.kind}</span>
      <span class="level l${f.level}">${levels[f.level]}</span></span><strong>${esc(f.title)}</strong></span>
      ${icon(pair ? "Crosshair" : active ? "ChevronUp" : "ChevronDown", 17)}`;
    const toggle = pair ? pressed(active) : attr("aria-expanded", active) + attr("aria-controls", id);
    return `<article class="finding${active ? " chosen" : ""}">
      ${button("pin-" + f.index, `${f.index}. ${f.kind}, ${levels[f.level]}. ${f.title}`, label, "finding-head", toggle)}
      <div id="${id}" class="finding-body"${active || pair ? "" : " hidden"}><p>${esc(f.problem)}</p>
      <div class="advice"><b>${icon("ArrowRight", 15)} Recommendation</b><p>${esc(f.change)}</p></div>
      <details class="check"><summary>${icon("CircleCheck", 15)} How to verify</summary><p>${esc(f.check)}</p></details></div></article>`;
  }

  function sceneView() {
    const { s, i, mode } = current;
    const picker = icon("Grid2X2") + `<span class="group">${esc(s.group)}</span>${icon("ChevronRight", 13)}
      <b>${esc(s.short)}</b>${icon("ChevronDown", 15)}`;
    const refs = s.sources.length ? `<details class="sources"><summary>${icon("Braces")} Source and reference points</summary>
      <div>${s.sources.map(item => ref(item) + (item.note ? text(item.note) : "")).join(" ")}</div></details>` : "";
    const next = screens[i + 1];
    const forward = next ? link(route(next), "<span>Next</span> " + esc(next.short) + icon("ArrowRight", 18), "advance")
      : link("findings", "See all findings " + icon("ArrowRight", 18), "advance");
    main.innerHTML = `<div class="page"><div class="stage-lead">
      <div class="crumbs"><div class="turn">${sideButton(-1)}<span class="pos">${nn(i + 1)} <span>/</span> ${nn(screens.length)}</span>
      ${sideButton(1)}</div><i></i>${button("index", "Browse all screens", picker, "crumbselect")}</div>
      <div class="heading"><h1>${esc(s.title)}</h1>${modes()}</div></div>
      <div class="workarea${mode === 2 ? " comparing" : ""}">
      <section class="visuals" aria-label="Visual evidence">${mode !== 1 ? figure(false) : ""}${mode ? figure(true) : ""}</section>
      <section class="notations" aria-label="Findings for this screen"><div class="section-label">
      <span>Findings</span><span>${nn(s.findings.length)}</span></div>${s.findings.map(note).join("")}${refs}</section></div>
      <footer class="scene-foot"><div>${button("index", "All screens", icon("Grid2X2") + " All screens", "quiet")}
      <span class="khelp">Use ← → to browse</span></div>${forward}</footer></div>`;
  }

  function showDialog(kind, title, body, actions = "") {
    if (dialog.open) dialog.close();
    dialog.className = kind;
    dialog.innerHTML = `<div class="dialogbar"><h2 id="dialog-title">${esc(title)}</h2>
      <div>${actions}${button("close", "Close", icon("X", 20))}</div></div>${body}`;
    dialog.showModal();
  }

  function indexDialog() {
    const groups = [...new Set(screens.map(s => s.group))];
    const rows = group => screens.filter(s => s.group === group).map(s =>
      link(route(s), `<span class="loc">${nn(screens.indexOf(s) + 1)}</span>
        <span>${esc(s.short)}</span><span class="cc">${s.findings.length}</span>`,
        s === current.s ? "pick-row chosen" : "pick-row")).join("");
    showDialog("picker", "Browse screens", `<div class="picker-body">
      ${groups.map(group => `<section><h3>${esc(group)}</h3>${rows(group)}</section>`).join("")}</div>`);
  }

  function keysDialog() {
    const keys = [
      ["←  →", "Previous or next screen"], ["1 – 9", "Select a numbered finding"],
      ["V", "Actual, proposed or both where available"], ["A", "Show or hide annotations"],
      ["D", "Magnify the active area"], ["Z", "Enlarge the capture or mockup"],
      ["G", "Browse all screens"], ["Esc", "Close a dialog"], ["?", "Show keyboard shortcuts"],
    ];
    showDialog("keys", "Keyboard shortcuts", `<dl>${keys.map(([key, title]) =>
      `<div><dt><kbd>${key}</kbd></dt><dd>${title}</dd></div>`).join("")}</dl>`);
  }

  function enlarge(key, proposed = false) {
    const name = current.s?.short ?? plan.concepts.find(c => c.key === key).title;
    const title = (proposed ? "Proposed design" : "Actual app · Build " + audit.build) + "  /  " + name;
    const image = proposed ? study(key) : `<img class="big-original" src="${media[key]}" width="${sizes[key][0]}"
      height="${sizes[key][1]}" alt="${esc(title)}">`;
    const download = proposed ? "" : `<a class="plain ib" href="${media[key]}" download="${esc(files[key])}"
      title="Save original" aria-label="Save original">${icon("Download", 18)}</a>`;
    const toggle = button("actual-size", proposed ? "Enlarge design" : "View original pixels",
      icon("ZoomIn", 17) + "<span>" + (proposed ? "2×" : "100%") + "</span>", "zoom-toggle");
    zoom = { key, proposed };
    showDialog("viewer", title, `<div class="zoom-area" tabindex="0" aria-label="Enlarged visual. Use arrow keys to pan when zoomed.">
      <div class="zpart">${image}</div></div>`, toggle + download);
  }

  function toggleZoom() {
    const host = $(".zoom-area"), toggle = $(".zoom-toggle");
    if (!host) return;
    const { key, proposed } = zoom;
    const active = host.classList.toggle("pixels");
    $(".zpart").style.width = active ? (proposed ? Math.max(1400, host.clientWidth * 2) : sizes[key][0]) + "px" : "";
    toggle.innerHTML = icon(active ? "ZoomOut" : "ZoomIn", 17) + "<span>" + (active ? "Fit" : proposed ? "2×" : "100%") + "</span>";
    toggle.title = active ? "Fit to window" : proposed ? "Enlarge design" : "View original pixels";
    toggle.setAttribute("aria-label", toggle.title);
    if (active && !proposed && key === current.s.shot) {
      const [x, y, a, b] = current.f.box, scale = sizes[key][0] / current.s.basis;
      host.scrollLeft = (x + a / 2) * scale - host.clientWidth / 2;
      host.scrollTop = (y + b / 2) * scale - host.clientHeight / 2;
    } else {
      host.scrollLeft = host.scrollTop = 0;
    }
  }

  function findingsView() {
    const select = (name, title, items) => `<label class="select-label"><span class="sr">${title}</span>
      <select data-f="${name}"><option value="">${title}</option>
      ${items.map(([value, label]) => `<option value="${esc(value)}"${filter[name] === value ? " selected" : ""}>${esc(label)}</option>`).join("")}
      </select>${icon("ChevronDown", 15)}</label>`;
    const areas = [...new Set(screens.map(s => s.group))].map(group => [group, group]);
    const design = all.filter(f => f.kind === "Design").length;
    const intro = `${plural(design, "design finding")} and ${plural(all.length - design, "workflow finding")}. Select a row to inspect the evidence and a test for the recommendation.`;
    main.innerHTML = `<div class="page general">${heading("Finding index", plural(all.length, "finding"), intro)}
      <div class="filters"><label class="query">${icon("Search", 18)}<input type="search" data-f="q" aria-label="Search findings"
      placeholder="Search files, tools, behaviors…" value="${esc(filter.q)}"></label>
      ${select("kind", "Both audits", [["Design", "Design"], ["UX", "UX"]])}
      ${select("level", "All priorities", levels.slice(1).map((v, i) => [String(i + 1), v]))}
      ${select("area", "All areas", areas)}${button("reset", "Clear filters", "Clear", "quiet")}</div>
      <div class="findings-count" role="status"></div><div class="rows"></div></div>`;
    filterRows();
  }

  function filterRows() {
    const q = filter.q.trim().toLowerCase();
    const list = all.filter(f =>
      (!filter.kind || filter.kind === f.kind) && (!filter.level || filter.level === String(f.level)) &&
      (!filter.area || filter.area === f.screen.group) &&
      [f.screen.short, f.screen.group, f.screen.title, f.title, f.problem, f.change, f.check].join(" ").toLowerCase().includes(q)
    ).sort((a, b) => a.level - b.level || a.id - b.id);
    $(".findings-count").textContent = `${list.length} of ${all.length} findings · Ordered by priority`;
    $(".rows").innerHTML = list.length ? list.map(f => link(route(f.screen, f.index),
      `<span class="level l${f.level}">${levels[f.level]}</span><span class="tabletype">${f.kind}</span>
      <span class="rowtitle">${esc(f.title)}</span><span class="rowname">${esc(f.screen.short)}</span>${icon("ChevronRight", 17)}`,
      "finding-row")).join("") :
      `<div class="nohits">No matches. ${button("reset", "Show all findings", "Show all findings", "quiet")}</div>`;
  }

  function findingLink(key) {
    const [slug, index] = key.split("#");
    const s = screens.find(screen => screen.key === slug);
    return link(route(s, index), esc(s.short) + " · " + index + " " + icon("ArrowRight", 14), "see");
  }

  function decisions() {
    const highest = Math.min(...all.map(item => item.level));
    const groups = audit.priorities.length ? audit.priorities :
      all.filter(f => f.level === highest).map(f => ({
        title: f.title, text: f.change, refs: [f.screen.key + "#" + f.index]
      }));
    const list = (items, title, tag) => items.length ?
      `<h2>${title}</h2><${tag}>${items.map(item => `<li>${esc(item)}</li>`).join("")}</${tag}>` : "";
    const principles = audit.principles.length ? `<section class="system"><h2>Design principles</h2><div class="principles">
      ${audit.principles.map(item => `<div><h3>${esc(item.title)}</h3>${text(item.text)}</div>`).join("")}</div></section>` : "";
    const action = first.length ? button("first", "Show first-priority findings",
      `Show top priority (${first.length}) ${icon("ArrowRight", 15)}`, "action") :
      link("findings", "See all findings " + icon("ArrowRight", 15), "action");
    main.innerHTML = `<div class="page general">${heading("Recommendation", audit.headline, audit.summary)}
      <div class="decision-layout"><div class="decision-list"><h2 class="line-heading">Recommended order</h2>
      ${groups.map((item, i) => `<article class="decision"><span class="dno">${nn(i + 1)}</span>
        <div><h2>${esc(item.title)}</h2>${text(item.text)}<div class="paths">${item.refs.map(findingLink).join("")}</div>
        </div></article>`).join("")}</div>
      <aside class="summary">${list(audit.keep, "Keep these behaviors", "ul")}${list(audit.tests, "Validate before shipping", "ol")}
      ${action}</aside></div>${principles}</div>`;
  }

  function planned() {
    const concepts = plan.concepts.map(c => `<figure class="future">
      <div class="platebar"><span class="stamptag concept">${icon("PencilRuler", 15)} Proposed · ${esc(c.title)}</span>
      ${button("large-" + c.key, "Enlarge " + c.title, icon("Maximize2"), "tool")}</div>
      <div class="surface"><div class="concept-img">${study(c.key)}</div></div>
      <figcaption>${esc(c.idea)}</figcaption></figure>`);
    main.innerHTML = `<div class="page general">${heading(plan.label + " / Proposed", plan.title, plan.intro)}
      ${concepts.length ? '<div class="two-studies">' + concepts.join("") + "</div>" : ""}
      <div class="step-list">${plan.steps.map((step, i) => `<article><span class="dno">${nn(i + 1)}</span><div>
        <h2>${esc(step.title)}</h2>${text(step.text)}</div></article>`).join("")}</div>
      ${plan.test ? '<div class="finish"><h2>End-to-end check</h2>' + text(plan.test) + "</div>" : ""}</div>`;
  }

  function swatches() {
    if (!audit.swatches.length) return "";
    const luminance = hex => {
      const values = hex.slice(1).match(/../g).map(part => {
        const c = parseInt(part, 16) / 255;
        return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
      });
      return .2126 * values[0] + .7152 * values[1] + .0722 * values[2];
    };
    return `<h2>Text contrast</h2><div class="contrast-list">${audit.swatches.map(row => {
      const fg = row.foreground, bg = row.background, a = luminance(fg), b = luminance(bg);
      const ratio = (Math.max(a, b) + .05) / (Math.min(a, b) + .05);
      return `<div class="contrast-row"><span style="background:${bg};color:${fg}">${esc(row.sample)}</span>
        <span><b>${esc(row.label)}</b><small>${fg} on ${bg}</small></span><strong>${ratio.toFixed(2)}∶1</strong></div>`;
    }).join("")}</div><p class="smallprint">Ratios use the supplied sRGB values. ${esc(audit.contrast_note)}</p>`;
  }

  function method() {
    const references = audit.references.length ? `<section class="bench"><h2>References</h2><div class="bench-grid">
      ${audit.references.map(item => `<div>${ref(item)}${item.note ? text(item.note) : ""}</div>`).join("")}</div></section>` : "";
    main.innerHTML = `<div class="page general">
      ${heading("Evidence and limits", audit.title, totals)}
      <div class="method-grid"><section><h2>What was tested</h2>
      <p>${esc(audit.date)} · ${esc(audit.version)} · Build ${esc(audit.build)}<br>${esc(audit.environment)}</p>
      ${text(audit.method)}
      <h2>Reading the annotations</h2>
      <p>The numbers mark findings on the original app captures. A dashed outline marks related context. Use Detail to inspect the selected area or enlarge to see the original without annotations. Proposed designs illustrate changes.</p>
      <dl class="levels"><div><dt>First</dt><dd>Protect a high-stakes decision or unblock a common task.</dd></div>
      <div><dt>Next</dt><dd>Remove a recurring obstacle as the workflow changes.</dd></div>
      <div><dt>Polish</dt><dd>Improve consistency, hierarchy or feedback.</dd></div></dl></section>
      <section><h2>Boundaries</h2>${text(audit.limits)}${swatches()}</section></div>${references}</div>`;
  }

  function printVersion() {
    if (printing) return;
    printing = true;
    const intro = `<section class="print-intro"><img width="54" height="54" alt="" src="${media.logo}">
      <h1>${esc(audit.title)}</h1><p>Audit summary · ${plural(screens.length, "screen")} · ${plural(all.length, "finding")}<br>${esc(audit.date)} · ${esc(audit.version)}
      · Build ${esc(audit.build)} · ${esc(audit.environment)}</p>
      <h2>${esc(audit.headline)}</h2>${text(audit.summary)}<h2>Method</h2>${text(audit.method)}
      <h2>Limits</h2>${text(audit.limits)}</section>`;
    const plates = screens.map((s, i) => `<section class="print-plate">
      <div class="print-head"><span>Neon Ink / ${esc(s.group)} / ${esc(s.short)}</span><span>${nn(i + 1)} / ${nn(screens.length)}</span></div>
      <h2>${esc(s.title)}</h2><p>${esc(s.trial)}</p>
      <div class="print-pair"><div><b>Actual app · Build ${esc(audit.build)}</b>${evidence(s, s.findings[0], 0, false)}</div>
      ${s.idea ? `<div><b>Proposed design · Mockup</b>${study(s.key)}</div>` : ""}</div>
      <div class="print-notes">${s.findings.map(f => `<div><b>${f.index}. ${esc(f.title)}</b>
        <small>${f.kind} · ${levels[f.level]}</small><p>${esc(f.problem)}</p>
        <p><b>Change</b> ${esc(f.change)}</p><p><b>Verify</b> ${esc(f.check)}</p></div>`).join("")}</div></section>`);
    const future = plan ? `<section class="print-plate"><h2>${esc(plan.label)} · ${esc(plan.title)}</h2>${text(plan.intro)}
      <div class="print-pair">${plan.concepts.map(c => `<div><b>Proposed · ${esc(c.title)}</b>${study(c.key)}</div>`).join("")}</div>
      <div class="print-notes">${plan.steps.map(item => `<div><b>${esc(item.title)}</b>${text(item.text)}</div>`).join("")}</div>
      ${plan.test ? text(plan.test) : ""}</section>` : "";
    $("#print").innerHTML = intro + plates.join("") + future;
  }

  function afterPrint() {
    printing = false;
    $("#print").replaceChildren();
  }

  async function printReady() {
    if (printing) return;
    printVersion();
    const control = $('[data-act="print"]');
    control.disabled = true;
    control.setAttribute("aria-busy", "true");
    announce("Preparing images for printing");
    // The web edition only fetches the current screen until the reader prints.
    const sources = new Set(Array.from($("#print").querySelectorAll("img, image"),
      image => image.getAttribute("src") || image.getAttribute("href")));
    try {
      await Promise.all([...sources].map(src => new Promise((resolve, reject) => {
        const image = new Image();
        image.onload = resolve;
        image.onerror = reject;
        image.src = src;
      })));
      if (printing) window.print();
    } catch {
      afterPrint();
      window.alert("An image could not load. Check the report files or your connection and try again.");
    } finally {
      control.disabled = false;
      control.removeAttribute("aria-busy");
    }
  }

  function render(options = {}) {
    const previous = current, focus = document.activeElement;
    const target = focus?.dataset?.act, wasNote = focus?.classList.contains("finding-head");
    current = readLocation();
    const { page, s, f, mode, take } = current;
    const same = s && previous?.s === s;
    if (!same || options.clear) detail = false;
    if (dialog.open) dialog.close();
    if (s) lastScreen = route(s, f.index, mode, take);
    header();
    const views = { s: sceneView, findings: findingsView, decisions, method, plan: planned };
    views[page]();
    if (!same) {
      if (!embedded) window.scrollTo(0, 0);
      if (previous) main.focus({ preventScroll: true });
    } else if (target) {
      const next = [...document.querySelectorAll("[data-act]")].find(el =>
        el.dataset.act === target && el.classList.contains("finding-head") === wasNote);
      next?.focus({ preventScroll: true });
    }
    if (!embedded && s && options.pin && window.innerWidth < 850) {
      const note = $(".finding.chosen"), rect = note.getBoundingClientRect();
      if (rect.top > window.innerHeight * .78 || rect.top < 0) note.scrollIntoView({block: "center"});
    }
    const title = s ? s.short : navigation.get(page);
    document.title = title + " · " + audit.title;
    announce(s ? title + ". " + f.title : title);
  }

  function go(hash, options = {}) {
    if (embedded) internalRoute = hash;
    else if (location.hash.slice(1) !== hash) {
      try {
        history[options.replace ? "replaceState" : "pushState"]({}, "", "#" + hash);
      } catch {
        location.hash = hash;
      }
    }
    render(options);
  }

  function action(what, el) {
    const { s, f, take, mode } = current;
    if (what === "close") return dialog.close();
    if (what === "actual-size") return toggleZoom();
    if (what === "print") return printReady();
    if (what === "first") {
      filter = { ...filters(), level: "1" };
      return go("findings");
    }
    if (what === "reset") {
      filter = filters();
      findingsView();
      return $(".query input").focus();
    }
    if (what === "index") return indexDialog();
    if (what === "keys") return keysDialog();
    if (what.startsWith("large-")) return enlarge(what.slice(6), true);
    if (!s) return;
    if (what === "zoom-proposal" && s.idea) return enlarge(s.key, true);
    if (what === "zoom-original") return enlarge(shot(s, take));
    if (what === "detail") {
      detail = !detail;
      return render();
    }
    if (what === "pins") {
      pins = detail || !pins;
      detail = false;
      return render();
    }
    if (what.startsWith("take-"))
      return go(route(s, f.index, mode, +what.slice(5)), { replace: true, clear: true });
    if (what.startsWith("view-") && s.idea)
      return go(route(s, f.index, +what.slice(5)), { replace: true, clear: true });
    if (what.startsWith("pin-")) {
      const n = Number(what.slice(4));
      if (!s.findings[n - 1]) return;
      if (el?.classList.contains("finding-head") && f.index === n && !take && mode !== 2) {
        const body = el.nextElementSibling;
        body.hidden = !body.hidden;
        el.setAttribute("aria-expanded", !body.hidden);
        el.querySelector("svg").innerHTML = icons[body.hidden ? "ChevronDown" : "ChevronUp"];
        el.closest(".finding").classList.toggle("folded", body.hidden);
        return;
      }
      pins = true;
      go(route(s, n, mode), { replace: true, pin: true });
    }
  }

  document.addEventListener("click", event => {
    const target = event.target;
    if (target === dialog) {
      const r = dialog.getBoundingClientRect();
      if (event.clientX < r.left || event.clientX > r.right || event.clientY < r.top || event.clientY > r.bottom) dialog.close();
      return;
    }
    if (target.closest(".zpart")) return toggleZoom();
    const el = target.closest("[data-act],a");
    if (!el || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    if (el.hasAttribute("data-act")) {
      event.preventDefault();
      return action(el.dataset.act, el);
    }
    const href = el.getAttribute("href");
    if (!href?.startsWith("#")) return;
    event.preventDefault();
    if (href === "#main") return main.focus();
    go(href.slice(1));
  });

  function applyFilter(event) {
    const key = event.target.dataset.f;
    if (Object.hasOwn(filter, key)) {
      filter[key] = event.target.value;
      filterRows();
    }
  }
  document.addEventListener("input", applyFilter);
  document.addEventListener("change", applyFilter);
  document.addEventListener("keydown", event => {
    if (dialog.open || event.ctrlKey || event.metaKey || event.altKey ||
        event.target.closest("input,textarea,select,[contenteditable=true]")) return;
    const key = event.key.toLowerCase(), { s, mode, i, take } = current;
    if (key === "?") return keysDialog();
    if (key === "g") return indexDialog();
    if (!s) return;
    if (key === "arrowleft" || key === "arrowright") {
      event.preventDefault();
      const next = screens[i + (key === "arrowright" ? 1 : -1)];
      if (next) go(route(next));
    } else if (/^[1-9]$/.test(key)) action("pin-" + key);
    else if (key === "v") action("view-" + (mode + 1) % 3);
    else if (key === "z") action(mode === 1 ? "zoom-proposal" : "zoom-original");
    else if ((key === "a" || key === "d") && mode !== 1 && !take) action(key === "a" ? "pins" : "detail");
  });
  window.addEventListener("hashchange", () => render());
  window.addEventListener("beforeprint", printVersion);
  window.addEventListener("afterprint", afterPrint);
  dialog.addEventListener("close", () => { if (!dialog.open) dialog.replaceChildren(); });
  render();
})();
