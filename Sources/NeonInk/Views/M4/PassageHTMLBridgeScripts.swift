/// Compile-time constant scripts executed strictly inside `WKContentWorld.world(name: "app.neonink.m4.passage-bridge")`.
/// Never interpolates user content, URLs, or arbitrary code.
enum PassageHTMLBridgeScripts {
    /// Core runtime installed inside the isolated content world.
    /// Exposes helper functions ONLY on `globalThis.__neonInkPassageBridge` in the isolated world.
    static let bootstrapUserScript: String = #"""
    (function() {
      if (globalThis.__neonInkPassageBridge && globalThis.__neonInkPassageBridge.installed) {
        return;
      }

      const SKIPPED_TAGS = new Set([
        "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "HEAD", "TITLE",
        "META", "LINK", "IFRAME", "OBJECT", "EMBED", "AUDIO", "VIDEO"
      ]);

      const BLOCK_TAGS = new Set([
        "ADDRESS", "ARTICLE", "ASIDE", "BLOCKQUOTE", "CAPTION", "DD", "DETAILS",
        "DIALOG", "DIV", "DL", "DT", "FIELDSET", "FIGCAPTION", "FIGURE", "FOOTER",
        "FORM", "H1", "H2", "H3", "H4", "H5", "H6", "HEADER", "HR", "LI", "MAIN",
        "NAV", "OL", "P", "PRE", "SECTION", "SUMMARY", "TABLE", "TBODY", "TFOOT",
        "THEAD", "TR", "UL"
      ]);

      const CELL_TAGS = new Set(["TD", "TH"]);
      const HIGHLIGHT_PREFIX = "neonink-passage-";

      const state = {
        installed: true,
        token: "",
        maxPreviewLength: 240,
        lastNonEmptyRange: null,
        lastPreview: "",
        lastPostedKind: "",
        lastPostedPreview: "",
        debounceTimer: null,
        ownedHighlightKeys: [],
        overlaySpecs: [],
        overlayPalette: {},
        ownedNodes: new WeakSet(),
        overlayContainer: null,
        styleElement: null,
        appliedStyleSignature: "",
        walkCache: null,
        walkCount: 0,
        styleRewriteCount: 0,
        listenersAttached: false,
        mutationObserver: null
      };

      function postSelectionMessage(kind, preview) {
        if (!state.token) return;
        const safePreview = typeof preview === "string" ? preview : "";
        if (state.lastPostedKind === kind && state.lastPostedPreview === safePreview) {
          return;
        }
        state.lastPostedKind = kind;
        state.lastPostedPreview = safePreview;
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.neonInkPassageSelection) {
            window.webkit.messageHandlers.neonInkPassageSelection.postMessage({
              token: state.token,
              kind: kind,
              preview: safePreview
            });
          }
        } catch (_) {}
      }

      function isRangeConnected(range) {
        if (!range) return false;
        try {
          return document.contains(range.startContainer) && document.contains(range.endContainer);
        } catch (_) {
          return false;
        }
      }

      function flushSelectionChange() {
        state.debounceTimer = null;
        if (!state.token) return;

        const sel = window.getSelection();
        if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
          const range = sel.getRangeAt(0);
          const raw = sel.toString();
          if (raw && raw.length > 0) {
            try {
              state.lastNonEmptyRange = range.cloneRange();
            } catch (_) {
              state.lastNonEmptyRange = null;
            }
            const limit = Math.max(16, state.maxPreviewLength || 240);
            const preview = raw.length > limit ? raw.slice(0, limit) : raw;
            state.lastPreview = preview;
            postSelectionMessage("selected", preview);
            return;
          }
        }

        // Selection is collapsed or empty. If focus moved outside the webView (e.g. to a SwiftUI
        // toolbar button or inspector control), preserve the last non-empty DOM Range.
        if (!document.hasFocus() && isRangeConnected(state.lastNonEmptyRange)) {
          postSelectionMessage("preserved", state.lastPreview);
          return;
        }

        state.lastNonEmptyRange = null;
        state.lastPreview = "";
        postSelectionMessage("cleared", "");
      }

      function scheduleSelectionFlush() {
        if (state.debounceTimer !== null) {
          clearTimeout(state.debounceTimer);
        }
        state.debounceTimer = setTimeout(flushSelectionChange, 36);
      }

      function flushImmediatelyIfPending() {
        if (state.debounceTimer !== null) {
          clearTimeout(state.debounceTimer);
          state.debounceTimer = null;
        }
        flushSelectionChange();
      }

      function invalidateWalkCache() {
        state.walkCache = null;
      }

      function isOwnedNodeList(nodeList) {
        if (!nodeList || nodeList.length === 0) return true;
        for (let i = 0; i < nodeList.length; i += 1) {
          if (!state.ownedNodes.has(nodeList[i])) {
            return false;
          }
        }
        return true;
      }

      function processMutationRecords(records) {
        if (!records || records.length === 0) return;
        for (let i = 0; i < records.length; i += 1) {
          const rec = records[i];
          if (state.ownedNodes.has(rec.target)) {
            continue;
          }
          if (rec.type === "childList" && isOwnedNodeList(rec.addedNodes) && isOwnedNodeList(rec.removedNodes)) {
            continue;
          }
          invalidateWalkCache();
          return;
        }
      }

      function stopMutationObserver() {
        if (state.mutationObserver) {
          try {
            state.mutationObserver.disconnect();
          } catch (_) {}
          state.mutationObserver = null;
        }
      }

      function startMutationObserver() {
        stopMutationObserver();
        if (typeof MutationObserver === "undefined") return;
        try {
          const observer = new MutationObserver(function(records) {
            processMutationRecords(records);
          });
          observer.observe(document, {
            childList: true,
            subtree: true,
            characterData: true,
            attributes: true
          });
          state.mutationObserver = observer;
        } catch (_) {
          state.mutationObserver = null;
        }
      }

      function inspectElement(el, alreadyPreformatted) {
        if (!el || el.nodeType !== Node.ELEMENT_NODE) {
          return { hidden: false, preformatted: alreadyPreformatted };
        }
        const tag = el.tagName;
        if (SKIPPED_TAGS.has(tag)) {
          return { hidden: true, preformatted: alreadyPreformatted };
        }
        if (state.ownedNodes.has(el)) {
          return { hidden: true, preformatted: alreadyPreformatted };
        }
        if (Element.prototype.hasAttribute.call(el, "hidden")) {
          return { hidden: true, preformatted: alreadyPreformatted };
        }
        let pre = alreadyPreformatted || tag === "PRE";
        try {
          const style = window.getComputedStyle(el);
          if (style) {
            if (style.display === "none" || style.visibility === "hidden") {
              return { hidden: true, preformatted: pre };
            }
            if (!pre) {
              const ws = style.whiteSpace || "";
              if (ws === "pre" || ws === "pre-wrap" || ws === "break-spaces") {
                pre = true;
              }
            }
          }
        } catch (_) {}
        return { hidden: false, preformatted: pre };
      }

      function isWhitespaceCodeUnit(code) {
        return code === 0x20 || code === 0x09 || code === 0x0A || code === 0x0D || code === 0x0C || code === 0x0B;
      }

      // Deterministic visible-text extraction and exact UTF-16 <-> DOM Range mapping.
      function walkVisibleDocument(options) {
        const collectSegments = !!(options && options.collectSegments);
        const targetRange = (options && options.targetRange) || null;
        const root = document.body || document.documentElement;
        if (!root) {
          return { visibleText: "", utf16Length: 0, segments: [], rangeStart: null, rangeEnd: null };
        }

        const chunks = [];
        const segments = collectSegments ? [] : null;
        let visLen = 0;
        let atBlockStart = true;
        let needsBlockBreak = false;
        let needsCellTab = false;
        let pendingSpace = null;

        let selStart = null;
        let selEnd = null;
        let pendingElementStart = false;
        let pendingWsStartMode = 0; // 0 = none, 1 = before space, 2 = after space
        let pendingWsEnd = false;

        function emitText(str, node, nodeStart, nodeEnd) {
          if (!str || str.length === 0) return;
          const s = visLen;
          visLen += str.length;
          chunks.push(str);
          if (segments && node) {
            segments.push({
              node: node,
              nodeStart: nodeStart,
              nodeEnd: nodeEnd,
              visStart: s,
              visEnd: visLen
            });
          }
          atBlockStart = false;
        }

        function discardPendingSpace() {
          if (pendingWsStartMode !== 0 && selStart === null) {
            selStart = visLen;
            pendingWsStartMode = 0;
          }
          if (pendingWsEnd && selEnd === null) {
            selEnd = visLen;
            pendingWsEnd = false;
          }
          pendingSpace = null;
        }

        function flushSeparatorsBeforeContent() {
          if (needsBlockBreak) {
            discardPendingSpace();
            if (visLen > 0) {
              emitText("\n", null, 0, 0);
            }
            needsBlockBreak = false;
            needsCellTab = false;
            atBlockStart = true;
          } else if (needsCellTab) {
            discardPendingSpace();
            if (visLen > 0 && !atBlockStart) {
              emitText("\t", null, 0, 0);
            }
            needsCellTab = false;
          } else if (pendingSpace) {
            const spaceStart = visLen;
            if (pendingWsStartMode === 1 && selStart === null) {
              selStart = spaceStart;
              pendingWsStartMode = 0;
            }
            emitText(" ", pendingSpace.node, pendingSpace.start, pendingSpace.end);
            if (pendingWsStartMode === 2 && selStart === null) {
              selStart = visLen;
              pendingWsStartMode = 0;
            }
            if (pendingWsEnd && selEnd === null) {
              selEnd = visLen;
              pendingWsEnd = false;
            }
            pendingSpace = null;
          }

          if (pendingElementStart && selStart === null) {
            selStart = visLen;
            pendingElementStart = false;
          }
        }

        function visitTextNode(node, preformatted) {
          const raw = node.nodeValue || "";
          const len = raw.length;
          const isStartNode = !!(targetRange && node === targetRange.startContainer);
          const isEndNode = !!(targetRange && node === targetRange.endContainer);

          if (len === 0) {
            if (isStartNode && selStart === null) selStart = visLen;
            if (isEndNode && selEnd === null) selEnd = visLen;
            return;
          }

          if (preformatted) {
            flushSeparatorsBeforeContent();
            const baseVis = visLen;
            if (isStartNode && selStart === null) {
              selStart = baseVis + Math.min(Math.max(0, targetRange.startOffset), len);
            }
            if (isEndNode && selEnd === null) {
              selEnd = baseVis + Math.min(Math.max(0, targetRange.endOffset), len);
            }
            emitText(raw, node, 0, len);
            return;
          }

          let i = 0;
          while (i < len) {
            if (isWhitespaceCodeUnit(raw.charCodeAt(i))) {
              const wsStart = i;
              while (i < len && isWhitespaceCodeUnit(raw.charCodeAt(i))) {
                i += 1;
              }
              const wsEnd = i;
              const canHoldSpace = !atBlockStart && !needsBlockBreak && !needsCellTab && !pendingSpace;
              if (canHoldSpace) {
                pendingSpace = { node: node, start: wsStart, end: wsEnd };
              }
              if (isStartNode && selStart === null && targetRange.startOffset >= wsStart && targetRange.startOffset < wsEnd) {
                if (canHoldSpace) {
                  pendingWsStartMode = (targetRange.startOffset === wsStart) ? 1 : 2;
                } else {
                  pendingElementStart = true;
                }
              }
              if (isEndNode && selEnd === null && targetRange.endOffset > wsStart && targetRange.endOffset <= wsEnd) {
                if (canHoldSpace) {
                  pendingWsEnd = true;
                } else {
                  selEnd = visLen;
                }
              }
            } else {
              const runStart = i;
              while (i < len && !isWhitespaceCodeUnit(raw.charCodeAt(i))) {
                i += 1;
              }
              const runEnd = i;
              flushSeparatorsBeforeContent();
              const baseVis = visLen;
              if (isStartNode && selStart === null && targetRange.startOffset >= runStart && targetRange.startOffset <= runEnd) {
                selStart = baseVis + (targetRange.startOffset - runStart);
              }
              if (isEndNode && selEnd === null && targetRange.endOffset >= runStart && targetRange.endOffset <= runEnd) {
                selEnd = baseVis + (targetRange.endOffset - runStart);
              }
              emitText(raw.slice(runStart, runEnd), node, runStart, runEnd);
            }
          }

          if (isStartNode && selStart === null && targetRange.startOffset >= len) {
            selStart = visLen;
          }
          if (isEndNode && selEnd === null && targetRange.endOffset >= len) {
            selEnd = visLen;
          }
        }

        function visitNode(node, preformatted) {
          if (node.nodeType === Node.TEXT_NODE) {
            visitTextNode(node, preformatted);
            return;
          }
          if (node.nodeType !== Node.ELEMENT_NODE) {
            return;
          }
          const elementInfo = inspectElement(node, preformatted);
          if (elementInfo.hidden) {
            return;
          }

          const tag = node.tagName;
          if (tag === "BR") {
            discardPendingSpace();
            emitText("\n", null, 0, 0);
            atBlockStart = true;
            return;
          }

          const isBlock = BLOCK_TAGS.has(tag);
          const isCell = CELL_TAGS.has(tag);
          if (isBlock && visLen > 0) {
            discardPendingSpace();
            needsBlockBreak = true;
          } else if (isCell && visLen > 0 && !atBlockStart && !needsBlockBreak) {
            discardPendingSpace();
            needsCellTab = true;
          }

          const nextPre = elementInfo.preformatted;
          const children = node.childNodes;
          const isStartEl = !!(targetRange && node === targetRange.startContainer);
          const isEndEl = !!(targetRange && node === targetRange.endContainer);

          for (let k = 0; k < children.length; k += 1) {
            if (isStartEl && selStart === null && targetRange.startOffset === k) {
              pendingElementStart = true;
            }
            if (isEndEl && selEnd === null && targetRange.endOffset === k) {
              selEnd = visLen;
            }
            visitNode(children[k], nextPre);
          }

          if (isStartEl && selStart === null && targetRange.startOffset === children.length) {
            pendingElementStart = true;
          }
          if (isEndEl && selEnd === null && targetRange.endOffset === children.length) {
            selEnd = visLen;
          }

          if (isBlock && visLen > 0) {
            discardPendingSpace();
            needsBlockBreak = true;
          }
        }

        visitNode(root, false);

        if (pendingElementStart && selStart === null) {
          selStart = visLen;
        }
        if (pendingWsStartMode !== 0 && selStart === null) {
          selStart = visLen;
        }
        if (pendingWsEnd && selEnd === null) {
          selEnd = visLen;
        }

        // Fallback via Range.comparePoint if either boundary landed inside a hidden/skipped node.
        if (targetRange && (selStart === null || selEnd === null) && segments) {
          const needStart = (selStart === null);
          const needEnd = (selEnd === null);
          for (let idx = 0; idx < segments.length; idx += 1) {
            const seg = segments[idx];
            if (needStart && selStart === null) {
              try {
                const cmpEnd = targetRange.comparePoint(seg.node, seg.nodeEnd);
                if (cmpEnd >= 0) {
                  selStart = seg.visStart;
                }
              } catch (_) {}
            }
            if (needEnd) {
              try {
                const cmpStart = targetRange.comparePoint(seg.node, seg.nodeStart);
                if (cmpStart <= 0) {
                  selEnd = seg.visEnd;
                }
              } catch (_) {}
            }
          }
        }

        const visibleText = chunks.join("");
        if (selStart !== null && selEnd !== null) {
          selStart = Math.min(Math.max(0, selStart), visLen);
          selEnd = Math.min(Math.max(selStart, selEnd), visLen);
        }

        return {
          visibleText: visibleText,
          utf16Length: visLen,
          segments: segments || [],
          rangeStart: selStart,
          rangeEnd: selEnd
        };
      }

      function storeWalkCache(walked) {
        const root = document.body || document.documentElement;
        if (!root) {
          state.walkCache = null;
          return;
        }
        state.walkCache = {
          token: state.token,
          root: root,
          innerWidth: window.innerWidth || 0,
          innerHeight: window.innerHeight || 0,
          visibleText: walked.visibleText,
          utf16Length: walked.utf16Length,
          segments: walked.segments
        };
      }

      function getCachedWalk() {
        if (state.mutationObserver) {
          try {
            processMutationRecords(state.mutationObserver.takeRecords());
          } catch (_) {
            invalidateWalkCache();
          }
        }
        const root = document.body || document.documentElement;
        const width = window.innerWidth || 0;
        const height = window.innerHeight || 0;
        const cached = state.walkCache;
        if (
          cached &&
          cached.token === state.token &&
          cached.root === root &&
          cached.innerWidth === width &&
          cached.innerHeight === height
        ) {
          return cached;
        }
        const walked = walkVisibleDocument({ collectSegments: true });
        state.walkCount += 1;
        storeWalkCache(walked);
        return state.walkCache || walked;
      }

      function domRangeForUTF16(segments, totalLength, rawStart, rawLength) {
        if (!segments || segments.length === 0 || totalLength <= 0) {
          return null;
        }
        const start = Math.min(Math.max(0, rawStart), totalLength);
        const end = Math.min(Math.max(start, start + Math.max(0, rawLength)), totalLength);

        // Binary search for the first segment ending strictly after `start`, or last segment for EOF.
        let startLo = 0;
        let startHi = segments.length;
        while (startLo < startHi) {
          const mid = (startLo + startHi) >>> 1;
          if (segments[mid].visEnd > start) {
            startHi = mid;
          } else {
            startLo = mid + 1;
          }
        }
        const startSegIndex = startLo < segments.length ? startLo : (segments.length - 1);
        const startSeg = segments[startSegIndex];

        let startNodeOffset;
        if (start <= startSeg.visStart) {
          startNodeOffset = startSeg.nodeStart;
        } else if (start >= startSeg.visEnd) {
          startNodeOffset = startSeg.nodeEnd;
        } else if ((startSeg.nodeEnd - startSeg.nodeStart) === (startSeg.visEnd - startSeg.visStart)) {
          startNodeOffset = startSeg.nodeStart + (start - startSeg.visStart);
        } else {
          startNodeOffset = startSeg.nodeStart;
        }

        if (end <= start) {
          const collapsed = document.createRange();
          collapsed.setStart(startSeg.node, startNodeOffset);
          collapsed.setEnd(startSeg.node, startNodeOffset);
          return { range: collapsed, resolvedStart: start, resolvedLength: 0 };
        }

        // Binary search for the last segment starting strictly before `end`.
        let endLo = startSegIndex;
        let endHi = segments.length;
        while (endLo < endHi) {
          const mid = (endLo + endHi) >>> 1;
          if (segments[mid].visStart < end) {
            endLo = mid + 1;
          } else {
            endHi = mid;
          }
        }
        const endSegIndex = endLo - 1;
        if (endSegIndex < startSegIndex) {
          const collapsed = document.createRange();
          collapsed.setStart(startSeg.node, startNodeOffset);
          collapsed.setEnd(startSeg.node, startNodeOffset);
          return { range: collapsed, resolvedStart: start, resolvedLength: 0 };
        }
        const endSeg = segments[endSegIndex];

        let endNodeOffset;
        if (end >= endSeg.visEnd) {
          endNodeOffset = endSeg.nodeEnd;
        } else if (end <= endSeg.visStart) {
          endNodeOffset = endSeg.nodeStart;
        } else if ((endSeg.nodeEnd - endSeg.nodeStart) === (endSeg.visEnd - endSeg.visStart)) {
          endNodeOffset = endSeg.nodeStart + (end - endSeg.visStart);
        } else {
          endNodeOffset = endSeg.nodeEnd;
        }

        const range = document.createRange();
        range.setStart(startSeg.node, startNodeOffset);
        range.setEnd(endSeg.node, endNodeOffset);
        return { range: range, resolvedStart: start, resolvedLength: end - start };
      }

      function removeOwnedOverlay() {
        if (state.overlayContainer) {
          if (state.overlayContainer.parentNode) {
            state.overlayContainer.parentNode.removeChild(state.overlayContainer);
          }
          state.overlayContainer = null;
        }
      }

      function removeOwnedStyleElement() {
        if (state.styleElement) {
          if (state.styleElement.parentNode) {
            state.styleElement.parentNode.removeChild(state.styleElement);
          }
          state.styleElement = null;
        }
        state.appliedStyleSignature = "";
      }

      function clearHighlightsInternal(removeStyleElement) {
        if (typeof CSS !== "undefined" && CSS.highlights) {
          for (let i = 0; i < state.ownedHighlightKeys.length; i += 1) {
            try {
              CSS.highlights.delete(state.ownedHighlightKeys[i]);
            } catch (_) {}
          }
        }
        state.ownedHighlightKeys = [];
        state.overlaySpecs = [];
        state.overlayPalette = {};

        removeOwnedOverlay();
        if (removeStyleElement) {
          removeOwnedStyleElement();
        }
      }

      function renderOverlayRects(specs, palette) {
        removeOwnedOverlay();
        if (!specs || specs.length === 0) {
          return { ok: true };
        }
        const host = document.body || document.documentElement;
        if (!host) {
          return { ok: false, reason: "Document body unavailable for highlight overlays." };
        }

        const container = document.createElement("div");
        state.ownedNodes.add(container);
        container.setAttribute("aria-hidden", "true");
        container.style.position = "absolute";
        container.style.top = "0px";
        container.style.left = "0px";
        container.style.width = "0px";
        container.style.height = "0px";
        container.style.pointerEvents = "none";
        container.style.userSelect = "none";
        container.style.zIndex = "2147483640";
        host.appendChild(container);

        // Verify inline styles were not stripped/blocked by a strict document CSP.
        const computed = window.getComputedStyle(container);
        if (computed && computed.pointerEvents !== "none") {
          if (container.parentNode) container.parentNode.removeChild(container);
          return { ok: false, reason: "Document Content-Security-Policy blocked highlight styles." };
        }
        state.overlayContainer = container;

        const scrollX = window.scrollX || 0;
        const scrollY = window.scrollY || 0;

        for (let i = 0; i < specs.length; i += 1) {
          const spec = specs[i];
          const color = palette[spec.bucket] || "rgba(255, 77, 184, 0.24)";
          const rects = spec.range.getClientRects();
          for (let j = 0; j < rects.length; j += 1) {
            const r = rects[j];
            if (r.width <= 0 || r.height <= 0) continue;
            const box = document.createElement("div");
            state.ownedNodes.add(box);
            box.style.position = "absolute";
            box.style.left = (r.left + scrollX) + "px";
            box.style.top = (r.top + scrollY) + "px";
            box.style.width = r.width + "px";
            box.style.height = r.height + "px";
            box.style.backgroundColor = color;
            box.style.borderRadius = "2px";
            box.style.pointerEvents = "none";
            box.style.userSelect = "none";
            container.appendChild(box);
          }
        }
        return { ok: true };
      }

      function ensureHighlightStyleSheet(palette) {
        const rules = [];
        // WebKit can enumerate the same Swift dictionary in a different order on each call.
        const keys = Object.keys(palette || {}).sort();
        for (let i = 0; i < keys.length; i += 1) {
          const bucket = keys[i];
          if (!/^[a-zA-Z0-9_-]+$/.test(bucket)) continue;
          const color = palette[bucket];
          if (typeof color !== "string" || !/^rgba\(\d{1,3},\s*\d{1,3},\s*\d{1,3},\s*[0-9.]+\)$/.test(color)) {
            continue;
          }
          rules.push("::highlight(" + HIGHLIGHT_PREFIX + bucket + ") { background-color: " + color + "; }");
        }
        const cssText = rules.join("\n");
        if (!cssText) {
          removeOwnedStyleElement();
          return false;
        }

        if (state.styleElement && state.styleElement.isConnected && state.appliedStyleSignature === cssText) {
          try {
            if (state.styleElement.sheet && state.styleElement.sheet.cssRules && state.styleElement.sheet.cssRules.length > 0) {
              return true;
            }
          } catch (_) {}
        }

        if (!state.styleElement || !state.styleElement.isConnected) {
          removeOwnedStyleElement();
          const parent = document.head || document.documentElement;
          if (!parent) return false;
          const styleEl = document.createElement("style");
          state.ownedNodes.add(styleEl);
          parent.appendChild(styleEl);
          state.styleElement = styleEl;
        }

        state.styleElement.textContent = cssText;
        state.styleRewriteCount += 1;
        try {
          if (state.styleElement.sheet && state.styleElement.sheet.cssRules && state.styleElement.sheet.cssRules.length > 0) {
            state.appliedStyleSignature = cssText;
            return true;
          }
        } catch (_) {}

        removeOwnedStyleElement();
        return false;
      }

      function handleBlur() {
        flushImmediatelyIfPending();
      }

      function handleResize() {
        invalidateWalkCache();
        if (state.overlaySpecs.length > 0) {
          renderOverlayRects(state.overlaySpecs, state.overlayPalette);
        }
      }

      function attachDocumentListeners() {
        if (state.listenersAttached) return;
        document.addEventListener("selectionchange", scheduleSelectionFlush, false);
        document.addEventListener("mouseup", flushImmediatelyIfPending, false);
        document.addEventListener("keyup", flushImmediatelyIfPending, false);
        document.addEventListener("change", invalidateWalkCache, true);
        document.addEventListener("toggle", invalidateWalkCache, true);
        window.addEventListener("blur", handleBlur, false);
        window.addEventListener("hashchange", invalidateWalkCache, { passive: true });
        window.addEventListener("resize", handleResize, { passive: true });
        state.listenersAttached = true;
      }

      function detachDocumentListeners() {
        if (!state.listenersAttached) return;
        document.removeEventListener("selectionchange", scheduleSelectionFlush, false);
        document.removeEventListener("mouseup", flushImmediatelyIfPending, false);
        document.removeEventListener("keyup", flushImmediatelyIfPending, false);
        document.removeEventListener("change", invalidateWalkCache, true);
        document.removeEventListener("toggle", invalidateWalkCache, true);
        window.removeEventListener("blur", handleBlur, false);
        window.removeEventListener("hashchange", invalidateWalkCache, false);
        window.removeEventListener("resize", handleResize, false);
        state.listenersAttached = false;
      }

      globalThis.__neonInkPassageBridge = {
        installed: true,
        activate: function(token, maxPreviewLength) {
          if (state.debounceTimer !== null) {
            clearTimeout(state.debounceTimer);
            state.debounceTimer = null;
          }
          clearHighlightsInternal(true);
          invalidateWalkCache();
          state.walkCount = 0;
          state.styleRewriteCount = 0;
          state.token = token || "";
          state.maxPreviewLength = maxPreviewLength || 240;
          state.lastNonEmptyRange = null;
          state.lastPreview = "";
          state.lastPostedKind = "";
          state.lastPostedPreview = "";
          attachDocumentListeners();
          startMutationObserver();
          return { ok: true };
        },
        invalidate: function(tokens) {
          const tokenList = Array.isArray(tokens) ? tokens : (typeof tokens === "string" && tokens ? [tokens] : []);
          if (!state.token || tokenList.indexOf(state.token) === -1) {
            return { stale: true };
          }
          if (state.debounceTimer !== null) {
            clearTimeout(state.debounceTimer);
            state.debounceTimer = null;
          }
          clearHighlightsInternal(true);
          invalidateWalkCache();
          detachDocumentListeners();
          stopMutationObserver();
          state.token = "";
          state.lastNonEmptyRange = null;
          state.lastPreview = "";
          state.lastPostedKind = "";
          state.lastPostedPreview = "";
          return { ok: true };
        },
        captureSnapshot: function(token, includeSelection) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          let targetRange = null;
          let selectionSource = "none";

          if (includeSelection) {
            const sel = window.getSelection();
            if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
              const liveRange = sel.getRangeAt(0);
              if (sel.toString().length > 0) {
                targetRange = liveRange;
                selectionSource = "live";
                try {
                  state.lastNonEmptyRange = liveRange.cloneRange();
                } catch (_) {}
              }
            }
            if (!targetRange && isRangeConnected(state.lastNonEmptyRange)) {
              targetRange = state.lastNonEmptyRange;
              selectionSource = "preservedAcrossFocusLoss";
            }
          }

          let walked;
          if (targetRange) {
            walked = walkVisibleDocument({
              collectSegments: true,
              targetRange: targetRange
            });
            state.walkCount += 1;
            if (state.mutationObserver) {
              try {
                state.mutationObserver.takeRecords();
              } catch (_) {}
            }
            storeWalkCache(walked);
          } else {
            walked = getCachedWalk();
          }

          if (!targetRange || walked.rangeStart === null || walked.rangeEnd === null || walked.rangeEnd <= walked.rangeStart) {
            return {
              visibleText: walked.visibleText,
              utf16Length: walked.utf16Length,
              selectionSource: "none"
            };
          }

          return {
            visibleText: walked.visibleText,
            utf16Length: walked.utf16Length,
            selectionSource: selectionSource,
            rangeStart: walked.rangeStart,
            rangeLength: walked.rangeEnd - walked.rangeStart
          };
        },
        applyHighlights: function(token, highlights, palette) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          clearHighlightsInternal(false);

          if (!Array.isArray(highlights) || highlights.length === 0) {
            const cssSupported = (typeof CSS !== "undefined" && !!CSS.highlights && typeof Highlight !== "undefined");
            return {
              mode: cssSupported ? "css" : "overlay",
              appliedCount: 0,
              skippedOutOfBoundsCount: 0
            };
          }

          const walked = getCachedWalk();
          const totalLen = walked.utf16Length;
          const byBucket = {};
          const resolvedSpecs = [];
          let appliedCount = 0;
          let skippedCount = 0;

          for (let i = 0; i < highlights.length; i += 1) {
            const item = highlights[i];
            const start = typeof item.start === "number" ? item.start : -1;
            const length = typeof item.length === "number" ? item.length : 0;
            const bucket = typeof item.bucket === "string" ? item.bucket : "sharedComment";
            if (start < 0 || length <= 0 || start >= totalLen) {
              skippedCount += 1;
              continue;
            }
            const clampedLen = Math.min(length, totalLen - start);
            const mapped = domRangeForUTF16(walked.segments, totalLen, start, clampedLen);
            if (!mapped || !mapped.range) {
              skippedCount += 1;
              continue;
            }
            appliedCount += 1;
            if (!byBucket[bucket]) {
              byBucket[bucket] = [];
            }
            byBucket[bucket].push(mapped.range);
            resolvedSpecs.push({ bucket: bucket, range: mapped.range });
          }

          const canUseCSSHighlight = (
            typeof CSS !== "undefined" &&
            !!CSS.highlights &&
            typeof Highlight !== "undefined" &&
            ensureHighlightStyleSheet(palette)
          );

          if (canUseCSSHighlight) {
            const buckets = Object.keys(byBucket);
            for (let i = 0; i < buckets.length; i += 1) {
              const bucket = buckets[i];
              const key = HIGHLIGHT_PREFIX + bucket;
              CSS.highlights.set(key, new Highlight(...byBucket[bucket]));
              state.ownedHighlightKeys.push(key);
            }
            return {
              mode: "css",
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount
            };
          }

          const overlayOutcome = renderOverlayRects(resolvedSpecs, palette || {});
          if (overlayOutcome.ok) {
            state.overlaySpecs = resolvedSpecs;
            state.overlayPalette = palette || {};
            return {
              mode: "overlay",
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount
            };
          }

          return {
            mode: "degraded",
            reason: overlayOutcome.reason || "Highlight styles were blocked by document security policy.",
            appliedCount: 0,
            skippedOutOfBoundsCount: skippedCount
          };
        },
        jumpToRange: function(token, start, length) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          const walked = getCachedWalk();
          const totalLen = walked.utf16Length;
          if (totalLen <= 0) {
            return { error: "empty", documentUTF16Length: 0 };
          }
          if (start < 0 || start > totalLen || (length > 0 && start >= totalLen)) {
            return { error: "outOfBounds", documentUTF16Length: totalLen };
          }

          const effectiveLen = length > 0 ? Math.min(length, totalLen - start) : 0;
          const measureLen = effectiveLen > 0 ? effectiveLen : (start < totalLen ? 1 : 0);
          const mapped = domRangeForUTF16(walked.segments, totalLen, start, measureLen);
          if (!mapped || !mapped.range) {
            return { error: "outOfBounds", documentUTF16Length: totalLen };
          }

          let didScroll = false;
          const rect = mapped.range.getBoundingClientRect();
          if (rect && (rect.width > 0 || rect.height > 0)) {
            const viewportHeight = window.innerHeight || 600;
            const targetY = Math.max(0, (window.scrollY || 0) + rect.top - Math.round(viewportHeight * 0.25));
            window.scrollTo({ top: targetY, behavior: "auto" });
            didScroll = true;
          } else {
            const container = mapped.range.startContainer;
            const el = container && container.nodeType === Node.ELEMENT_NODE ? container : (container && container.parentElement);
            if (el && typeof el.scrollIntoView === "function") {
              el.scrollIntoView({ block: "center", inline: "nearest" });
              didScroll = true;
            }
          }

          return {
            didScroll: didScroll,
            resolvedStart: start,
            resolvedLength: effectiveLen
          };
        },
        clearSelection: function(token) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          state.lastNonEmptyRange = null;
          state.lastPreview = "";
          state.lastPostedKind = "cleared";
          state.lastPostedPreview = "";
          const sel = window.getSelection();
          if (sel) {
            sel.removeAllRanges();
          }
          return { ok: true };
        },
        inspectDiagnostics: function() {
          let cssCount = 0;
          if (typeof CSS !== "undefined" && CSS.highlights) {
            CSS.highlights.forEach(function(_, key) {
              if (String(key).startsWith(HIGHLIGHT_PREFIX)) cssCount += 1;
            });
          }
          const overlayConnected = !!(state.overlayContainer && state.overlayContainer.isConnected);
          const overlayBoxCount = overlayConnected ? state.overlayContainer.children.length : 0;
          const styleConnected = !!(state.styleElement && state.styleElement.isConnected);
          return {
            cssCount: cssCount,
            overlayCount: overlayConnected ? (1 + overlayBoxCount) : 0,
            styleCount: styleConnected ? 1 : 0,
            walkCount: state.walkCount,
            styleRewriteCount: state.styleRewriteCount,
            hasWalkCache: state.walkCache !== null,
            listenersAttached: state.listenersAttached
          };
        }
      };
    })();
    """#

    static let activateDocumentScript: String = bootstrapUserScript
        + "\nreturn globalThis.__neonInkPassageBridge.activate(token, maxPreviewLength);"

    static let captureSnapshotScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.captureSnapshot(token, includeSelection);
    """

    static let applyHighlightsScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.applyHighlights(token, highlights, palette);
    """

    static let jumpToRangeScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.jumpToRange(token, start, length);
    """

    static let clearSelectionScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.clearSelection(token);
    """

    static let invalidateBridgeScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.invalidate(tokens);
    """
}
