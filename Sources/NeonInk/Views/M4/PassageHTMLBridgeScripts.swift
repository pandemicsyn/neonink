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

      function protoGetter(proto, prop, fallbackProto) {
        const desc = (proto && Object.getOwnPropertyDescriptor(proto, prop))
          || (fallbackProto && Object.getOwnPropertyDescriptor(fallbackProto, prop));
        const fn = desc && typeof desc.get === "function" ? desc.get : null;
        return fn ? function(obj) { return fn.call(obj); } : function(obj) { return obj[prop]; };
      }

      const docCreateElement = Document.prototype.createElement;
      const docCreateRange = Document.prototype.createRange;
      const docHasFocus = Document.prototype.hasFocus;
      const getDocBody = protoGetter(Document.prototype, "body", HTMLDocument.prototype);
      const getDocHead = protoGetter(Document.prototype, "head", HTMLDocument.prototype);
      const getDocElement = protoGetter(Document.prototype, "documentElement");
      const eventAddListener = EventTarget.prototype.addEventListener;
      const eventRemoveListener = EventTarget.prototype.removeEventListener;
      const nodeContains = Node.prototype.contains;
      const nodeAppendChild = Node.prototype.appendChild;
      const nodeRemoveChild = Node.prototype.removeChild;
      const getNodeType = protoGetter(Node.prototype, "nodeType");
      const getNodeValue = protoGetter(Node.prototype, "nodeValue");
      const getChildNodes = protoGetter(Node.prototype, "childNodes");
      const getParentNode = protoGetter(Node.prototype, "parentNode");
      const getParentElement = protoGetter(Node.prototype, "parentElement");
      const isNodeConnected = protoGetter(Node.prototype, "isConnected");
      const nodeGetRootNode = Node.prototype.getRootNode;
      const getTagName = protoGetter(Element.prototype, "tagName");
      const elemHasAttribute = Element.prototype.hasAttribute;
      const elemSetAttribute = Element.prototype.setAttribute;
      const getElemChildren = protoGetter(Element.prototype, "children");
      const getShadowRoot = protoGetter(Element.prototype, "shadowRoot");
      const TRUSTED_GESTURE_WINDOW_MS = 350;
      const MUTATION_RECONCILE_DEBOUNCE_MS = 80;
      const OBSERVED_ATTRIBUTES = ["style", "class", "hidden", "open"];
      function getDocRoot() { return getDocBody(document) || getDocElement(document); }

      function makeOpaqueHighlightPrefix() {
        try {
          if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
            const bytes = new Uint8Array(6);
            crypto.getRandomValues(bytes);
            let hex = "";
            for (let i = 0; i < bytes.length; i += 1) {
              hex += bytes[i].toString(16).padStart(2, "0");
            }
            return "h" + hex + "-";
          }
        } catch (_) {}
        return "h" + Math.floor(Math.random() * 0xffffffffffff).toString(16) + "-";
      }

      const state = {
        installed: true,
        token: "",
        highlightPrefix: "h0-",
        maxPreviewLength: 240,
        lastNonEmptyRange: null,
        lastSelectedText: "",
        lastPreview: "",
        lastPostedKind: "",
        lastPostedPreview: "",
        debounceTimer: null,
        mutationReconcileTimer: null,
        domMutationVersion: 0,
        reconciledDomMutationVersion: 0,
        dirtyTargets: [],
        dirtyGlobalMutation: false,
        dirtyLayout: false,
        ownedHighlightKeys: [],
        activeHighlightSpecs: [],
        highlightMode: "none",
        appliedPalette: {},
        overlaySpecs: [],
        overlayPalette: {},
        ownedNodes: new WeakSet(),
        overlayContainer: null,
        styleElement: null,
        appliedStyleSignature: "",
        walkCache: null,
        pageScriptsEnabled: false,
        trustedPointerDown: false,
        lastTrustedGestureAt: 0,
        hasShadowDOM: false,
        walkCount: 0,
        reconcileCount: 0,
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
          return nodeContains.call(document, range.startContainer) && nodeContains.call(document, range.endContainer);
        } catch (_) {
          return false;
        }
      }

      function safeRangeText(range) {
        if (!range) return "";
        try {
          return range.toString() || "";
        } catch (_) {
          return "";
        }
      }

      function isNodeInShadowDOM(node) {
        if (!node) return false;
        try {
          if (typeof nodeGetRootNode === "function") {
            const root = nodeGetRootNode.call(node);
            if (root && root !== document) {
              return true;
            }
          }
        } catch (_) {}
        return false;
      }

      function isRangeInShadowDOM(range) {
        if (!range) return false;
        try {
          if (
            isNodeInShadowDOM(range.startContainer) ||
            isNodeInShadowDOM(range.endContainer) ||
            isNodeInShadowDOM(range.commonAncestorContainer)
          ) {
            return true;
          }
          const rangeText = safeRangeText(range);
          if (rangeText.length === 0) {
            if (getNodeType(range.startContainer) === Node.ELEMENT_NODE && getShadowRoot(range.startContainer)) {
              return true;
            }
            if (getNodeType(range.endContainer) === Node.ELEMENT_NODE && getShadowRoot(range.endContainer)) {
              return true;
            }
            if (
              getNodeType(range.startContainer) === Node.ELEMENT_NODE &&
              range.startContainer === range.endContainer &&
              range.endOffset === range.startOffset + 1
            ) {
              const kids = getChildNodes(range.startContainer);
              const child = kids && kids[range.startOffset];
              if (child && getNodeType(child) === Node.ELEMENT_NODE && getShadowRoot(child)) {
                return true;
              }
            }
          }
          return false;
        } catch (_) {
          return true;
        }
      }

      function rangesEqual(a, b) {
        if (!a || !b) return false;
        try {
          return (
            a.startContainer === b.startContainer &&
            a.startOffset === b.startOffset &&
            a.endContainer === b.endContainer &&
            a.endOffset === b.endOffset
          );
        } catch (_) {
          return false;
        }
      }

      function hasRecentTrustedGesture() {
        if (!state.pageScriptsEnabled) return true;
        if (state.trustedPointerDown) return true;
        return state.lastTrustedGestureAt > 0 && (Date.now() - state.lastTrustedGestureAt) <= TRUSTED_GESTURE_WINDOW_MS;
      }

      function isSelectionTrusted(liveRange) {
        if (!state.pageScriptsEnabled) return true;
        if (hasRecentTrustedGesture()) return true;
        if (
          state.lastNonEmptyRange &&
          rangesEqual(liveRange, state.lastNonEmptyRange) &&
          isPreservedRangeValid(state.lastNonEmptyRange, state.lastSelectedText)
        ) {
          return true;
        }
        return false;
      }

      function isNodeOrAncestorHidden(node) {
        if (!node) return true;
        try {
          let current = getNodeType(node) === Node.ELEMENT_NODE ? node : getParentElement(node);
          let childOfCurrent = node;
          while (current) {
            const info = inspectElement(current, false);
            if (info.hidden) {
              return true;
            }
            if (getTagName(current) === "DETAILS" && !elemHasAttribute.call(current, "open")) {
              let firstSummary = null;
              const kids = getElemChildren(current);
              for (let i = 0; i < kids.length; i += 1) {
                if (getTagName(kids[i]) === "SUMMARY") {
                  firstSummary = kids[i];
                  break;
                }
              }
              if (!firstSummary || (childOfCurrent !== firstSummary && !nodeContains.call(firstSummary, childOfCurrent))) {
                return true;
              }
            }
            childOfCurrent = current;
            current = getParentElement(current);
          }
          return false;
        } catch (_) {
          return true;
        }
      }

      function isPreservedRangeValid(range, expectedText) {
        if (!range || !expectedText || expectedText.length === 0) return false;
        try {
          if (range.collapsed) return false;
          if (!isRangeConnected(range)) return false;
          if (isNodeOrAncestorHidden(range.commonAncestorContainer)) return false;
          const currentText = range.toString();
          return currentText.length > 0 && currentText === expectedText;
        } catch (_) {
          return false;
        }
      }

      function isHighlightSpecValid(spec) {
        if (!spec || !spec.range) return false;
        try {
          const r = spec.range;
          if (r.collapsed) return false;
          if (!isRangeConnected(r)) return false;
          const common = r.commonAncestorContainer;
          if (isNodeOrAncestorHidden(common)) {
            return false;
          }
          if (r.startContainer !== common && isNodeOrAncestorHidden(r.startContainer)) {
            return false;
          }
          if (r.endContainer !== common && r.endContainer !== r.startContainer && isNodeOrAncestorHidden(r.endContainer)) {
            return false;
          }
          if (typeof spec.expectedRangeText === "string" && r.toString() !== spec.expectedRangeText) {
            return false;
          }
          return true;
        } catch (_) {
          return false;
        }
      }

      function clearPreservedSelectionState() {
        state.lastNonEmptyRange = null;
        state.lastSelectedText = "";
        state.lastPreview = "";
      }

      function flushSelectionChange() {
        state.debounceTimer = null;
        if (!state.token) return;

        const sel = window.getSelection();
        if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
          const range = sel.getRangeAt(0);
          const rangeText = safeRangeText(range);
          const raw = sel.toString();
          if (
            raw && raw.length > 0 &&
            rangeText.length > 0 &&
            isRangeConnected(range) &&
            !isRangeInShadowDOM(range) &&
            !isNodeOrAncestorHidden(range.commonAncestorContainer)
          ) {
            if (isSelectionTrusted(range)) {
              try {
                state.lastNonEmptyRange = range.cloneRange();
                state.lastSelectedText = state.lastNonEmptyRange.toString();
              } catch (_) {
                state.lastNonEmptyRange = null;
                state.lastSelectedText = "";
              }
              const limit = Math.max(16, state.maxPreviewLength || 240);
              const preview = raw.length > limit ? raw.slice(0, limit) : raw;
              state.lastPreview = preview;
              postSelectionMessage("selected", preview);
              return;
            }
            // Untrusted script-driven selection change while page scripts are enabled:
            // never adopt the substituted range; preserve any still-valid trusted range.
            if (isPreservedRangeValid(state.lastNonEmptyRange, state.lastSelectedText)) {
              postSelectionMessage("preserved", state.lastPreview);
              return;
            }
            clearPreservedSelectionState();
            postSelectionMessage("cleared", "");
            return;
          }
        }

        // Selection is collapsed, empty, shadow-DOM, or hidden. Preserve the last trusted
        // non-empty DOM Range across focus loss (or untrusted script collapse) only if still valid.
        const allowPreserve = !docHasFocus.call(document) || (state.pageScriptsEnabled && !hasRecentTrustedGesture());
        if (allowPreserve && isPreservedRangeValid(state.lastNonEmptyRange, state.lastSelectedText)) {
          postSelectionMessage("preserved", state.lastPreview);
          return;
        }

        clearPreservedSelectionState();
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

      function isNodeRelatedToRange(target, range) {
        if (!target || !range) return true;
        try {
          const ancestor = range.commonAncestorContainer;
          if (!ancestor) return true;
          if (target === ancestor) return true;
          if (nodeContains.call(target, ancestor)) return true;
          if (nodeContains.call(ancestor, target)) return true;
          return false;
        } catch (_) {
          return true;
        }
      }

      function isRangeAffectedByMutation(range, dirtyTargets, dirtyGlobal) {
        if (dirtyGlobal) return true;
        if (!range) return true;
        try {
          if (range.collapsed || !isRangeConnected(range)) {
            return true;
          }
          if (!dirtyTargets || dirtyTargets.length === 0) {
            return false;
          }
          for (let i = 0; i < dirtyTargets.length; i += 1) {
            if (isNodeRelatedToRange(dirtyTargets[i], range)) {
              return true;
            }
          }
          return false;
        } catch (_) {
          return true;
        }
      }

      function reconcileHighlightsAfterMutation(dirtyTargets, dirtyGlobal, dirtyLayout) {
        if (state.activeHighlightSpecs.length === 0) {
          return;
        }

        const specsNeedingRemap = [];
        for (let i = 0; i < state.activeHighlightSpecs.length; i += 1) {
          const spec = state.activeHighlightSpecs[i];
          if (spec.range === null) {
            specsNeedingRemap.push(spec);
            continue;
          }
          if (!isRangeAffectedByMutation(spec.range, dirtyTargets, dirtyGlobal)) {
            continue;
          }
          if (!isHighlightSpecValid(spec)) {
            specsNeedingRemap.push(spec);
          }
        }

        let anyChanged = false;
        if (specsNeedingRemap.length > 0) {
          const walked = getCachedWalk();
          const totalLen = walked.utf16Length;
          for (let i = 0; i < specsNeedingRemap.length; i += 1) {
            const spec = specsNeedingRemap[i];
            const hadRange = spec.range !== null;
            let remappedRange = null;
            let remappedRangeText = "";
            if (
              typeof spec.expectedText === "string" &&
              spec.expectedText.length > 0 &&
              spec.start >= 0 &&
              spec.length > 0 &&
              spec.start + spec.length <= totalLen &&
              walked.visibleText.slice(spec.start, spec.start + spec.length) === spec.expectedText
            ) {
              const mapped = domRangeForUTF16(walked.segments, totalLen, spec.start, spec.length);
              if (mapped && mapped.range) {
                const candidateText = safeRangeText(mapped.range);
                if (
                  !mapped.range.collapsed &&
                  candidateText.length > 0 &&
                  isHighlightSpecValid({ range: mapped.range, expectedRangeText: candidateText })
                ) {
                  remappedRange = mapped.range;
                  remappedRangeText = candidateText;
                }
              }
            }
            if (remappedRange !== null) {
              spec.range = remappedRange;
              spec.expectedRangeText = remappedRangeText;
              anyChanged = true;
            } else if (hadRange) {
              spec.range = null;
              anyChanged = true;
            }
          }
        }

        const activeSpecs = [];
        for (let i = 0; i < state.activeHighlightSpecs.length; i += 1) {
          if (state.activeHighlightSpecs[i].range !== null) {
            activeSpecs.push(state.activeHighlightSpecs[i]);
          }
        }

        if (state.highlightMode === "css") {
          if (!anyChanged) {
            return;
          }
          if (typeof CSS !== "undefined" && CSS.highlights) {
            for (let i = 0; i < state.ownedHighlightKeys.length; i += 1) {
              try {
                CSS.highlights.delete(state.ownedHighlightKeys[i]);
              } catch (_) {}
            }
          }
          state.ownedHighlightKeys = [];
          if (activeSpecs.length === 0) {
            return;
          }
          ensureHighlightStyleSheet(state.appliedPalette);
          const byBucket = {};
          for (let i = 0; i < activeSpecs.length; i += 1) {
            const spec = activeSpecs[i];
            if (!byBucket[spec.bucket]) {
              byBucket[spec.bucket] = [];
            }
            byBucket[spec.bucket].push(spec.range);
          }
          if (typeof CSS !== "undefined" && CSS.highlights && typeof Highlight !== "undefined") {
            const buckets = Object.keys(byBucket);
            for (let i = 0; i < buckets.length; i += 1) {
              const bucket = buckets[i];
              const key = state.highlightPrefix + bucket;
              try {
                CSS.highlights.set(key, new Highlight(...byBucket[bucket]));
                state.ownedHighlightKeys.push(key);
              } catch (_) {}
            }
          }
        } else if (state.highlightMode === "overlay") {
          if (!anyChanged && !dirtyLayout) {
            return;
          }
          state.overlaySpecs = activeSpecs;
          if (activeSpecs.length === 0) {
            removeOwnedOverlay();
            return;
          }
          const outcome = renderOverlayRects(activeSpecs, state.overlayPalette);
          if (!outcome.ok) {
            state.overlaySpecs = [];
            state.activeHighlightSpecs = [];
            state.highlightMode = "none";
          }
        }
      }

      function reconcileSelectionAfterMutation(dirtyTargets, dirtyGlobal) {
        if (!state.token) return;
        const hadSelectionState = !!(
          state.lastNonEmptyRange ||
          state.lastPostedKind === "selected" ||
          state.lastPostedKind === "preserved"
        );
        if (!hadSelectionState) return;
        if (state.lastNonEmptyRange && !isRangeAffectedByMutation(state.lastNonEmptyRange, dirtyTargets, dirtyGlobal)) {
          const sel = window.getSelection();
          if (!sel || sel.isCollapsed || sel.rangeCount === 0 || !isRangeAffectedByMutation(sel.getRangeAt(0), dirtyTargets, dirtyGlobal)) {
            return;
          }
        }
        flushSelectionChange();
      }

      function reconcileAfterDOMMutation() {
        if (state.mutationReconcileTimer !== null) {
          clearTimeout(state.mutationReconcileTimer);
          state.mutationReconcileTimer = null;
        }
        const dirtyTargets = state.dirtyTargets;
        const dirtyGlobal = state.dirtyGlobalMutation;
        const dirtyLayout = state.dirtyLayout;
        state.dirtyTargets = [];
        state.dirtyGlobalMutation = false;
        state.dirtyLayout = false;
        state.reconciledDomMutationVersion = state.domMutationVersion;
        if (!state.token) return;
        state.reconcileCount += 1;
        reconcileSelectionAfterMutation(dirtyTargets, dirtyGlobal);
        reconcileHighlightsAfterMutation(dirtyTargets, dirtyGlobal, dirtyLayout);
      }

      function scheduleMutationReconciliation() {
        if (!state.token) return;
        if (state.mutationReconcileTimer !== null) {
          clearTimeout(state.mutationReconcileTimer);
        }
        state.mutationReconcileTimer = setTimeout(reconcileAfterDOMMutation, MUTATION_RECONCILE_DEBOUNCE_MS);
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

      function isStyleElementMutation(rec) {
        if (!rec) return false;
        const target = rec.target;
        if (target) {
          if (getNodeType(target) === Node.ELEMENT_NODE) {
            const tag = getTagName(target);
            if (tag === "STYLE" || tag === "LINK") return true;
          }
          const parentEl = getParentElement(target);
          if (parentEl && getTagName(parentEl) === "STYLE") {
            return true;
          }
        }
        if (rec.type === "childList") {
          const lists = [rec.addedNodes, rec.removedNodes];
          for (let l = 0; l < lists.length; l += 1) {
            const list = lists[l];
            if (!list) continue;
            for (let i = 0; i < list.length; i += 1) {
              const node = list[i];
              if (getNodeType(node) === Node.ELEMENT_NODE) {
                const tag = getTagName(node);
                if (tag === "STYLE" || tag === "LINK") return true;
              }
            }
          }
        }
        return false;
      }

      function processMutationRecords(records) {
        if (!records || records.length === 0) return;
        let sawRelevantMutation = false;
        for (let i = 0; i < records.length; i += 1) {
          const rec = records[i];
          if (state.ownedNodes.has(rec.target)) {
            continue;
          }
          if (rec.type === "childList" && isOwnedNodeList(rec.addedNodes) && isOwnedNodeList(rec.removedNodes)) {
            continue;
          }
          sawRelevantMutation = true;
          state.dirtyLayout = true;
          if ((rec.type === "attributes" && rec.attributeName === "class") || isStyleElementMutation(rec)) {
            state.dirtyGlobalMutation = true;
          } else if (!state.dirtyGlobalMutation) {
            if (state.dirtyTargets.length < 64) {
              if (state.dirtyTargets.indexOf(rec.target) === -1) {
                state.dirtyTargets.push(rec.target);
              }
            } else {
              state.dirtyGlobalMutation = true;
            }
          }
        }
        if (sawRelevantMutation) {
          invalidateWalkCache();
          state.domMutationVersion += 1;
          scheduleMutationReconciliation();
        }
      }

      function drainPendingMutationRecords() {
        if (state.mutationObserver) {
          try {
            processMutationRecords(state.mutationObserver.takeRecords());
          } catch (_) {
            invalidateWalkCache();
            state.dirtyGlobalMutation = true;
            state.dirtyLayout = true;
            state.domMutationVersion += 1;
          }
        }
      }

      function flushPendingMutationReconciliation() {
        drainPendingMutationRecords();
        if (state.mutationReconcileTimer !== null || state.reconciledDomMutationVersion !== state.domMutationVersion) {
          reconcileAfterDOMMutation();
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
            attributes: true,
            attributeFilter: OBSERVED_ATTRIBUTES
          });
          state.mutationObserver = observer;
        } catch (_) {
          state.mutationObserver = null;
        }
      }

      function inspectElement(el, alreadyPreformatted) {
        if (!el || getNodeType(el) !== Node.ELEMENT_NODE) {
          return { hidden: false, preformatted: alreadyPreformatted };
        }
        const tag = getTagName(el);
        if (SKIPPED_TAGS.has(tag)) {
          return { hidden: true, preformatted: alreadyPreformatted };
        }
        if (state.ownedNodes.has(el)) {
          return { hidden: true, preformatted: alreadyPreformatted };
        }
        if (elemHasAttribute.call(el, "hidden")) {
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
        const root = getDocRoot();
        if (!root) {
          state.hasShadowDOM = false;
          return { visibleText: "", utf16Length: 0, segments: [], rangeStart: null, rangeEnd: null, hasShadowDOM: false };
        }

        const chunks = [];
        const segments = collectSegments ? [] : null;
        let visLen = 0;
        let hasShadowDOM = false;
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
          const raw = getNodeValue(node) || "";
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
          const nodeType = getNodeType(node);
          if (nodeType === Node.TEXT_NODE) {
            visitTextNode(node, preformatted);
            return;
          }
          if (nodeType !== Node.ELEMENT_NODE) {
            return;
          }
          const elementInfo = inspectElement(node, preformatted);
          if (elementInfo.hidden) {
            return;
          }
          if (!hasShadowDOM && getShadowRoot(node)) {
            hasShadowDOM = true;
          }

          const tag = getTagName(node);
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
          const children = getChildNodes(node);
          const isStartEl = !!(targetRange && node === targetRange.startContainer);
          const isEndEl = !!(targetRange && node === targetRange.endContainer);

          if (tag === "DETAILS" && !elemHasAttribute.call(node, "open")) {
            let summaryIndex = -1;
            for (let k = 0; k < children.length; k += 1) {
              if (getNodeType(children[k]) === Node.ELEMENT_NODE && getTagName(children[k]) === "SUMMARY") {
                summaryIndex = k;
                break;
              }
            }
            for (let k = 0; k < children.length; k += 1) {
              if (isStartEl && selStart === null && targetRange.startOffset === k) {
                pendingElementStart = true;
              }
              if (isEndEl && selEnd === null && targetRange.endOffset === k) {
                selEnd = visLen;
              }
              if (k === summaryIndex) {
                visitNode(children[k], nextPre);
              }
            }
          } else {
            for (let k = 0; k < children.length; k += 1) {
              if (isStartEl && selStart === null && targetRange.startOffset === k) {
                pendingElementStart = true;
              }
              if (isEndEl && selEnd === null && targetRange.endOffset === k) {
                selEnd = visLen;
              }
              visitNode(children[k], nextPre);
            }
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
        state.hasShadowDOM = hasShadowDOM;

        return {
          visibleText: visibleText,
          utf16Length: visLen,
          segments: segments || [],
          rangeStart: selStart,
          rangeEnd: selEnd,
          hasShadowDOM: hasShadowDOM
        };
      }

      function storeWalkCache(walked) {
        // CSSOM edits can change visible text without a DOM mutation or rule-count change.
        // Only a script-free report can reuse the text walk across separate bridge calls.
        if (state.pageScriptsEnabled) return;
        const root = getDocRoot();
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
        drainPendingMutationRecords();
        const root = getDocRoot();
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
          const collapsed = docCreateRange.call(document);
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
          const collapsed = docCreateRange.call(document);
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

        const range = docCreateRange.call(document);
        range.setStart(startSeg.node, startNodeOffset);
        range.setEnd(endSeg.node, endNodeOffset);
        return { range: range, resolvedStart: start, resolvedLength: end - start };
      }

      function removeOwnedOverlay() {
        if (state.overlayContainer) {
          const parent = getParentNode(state.overlayContainer);
          if (parent) {
            try {
              nodeRemoveChild.call(parent, state.overlayContainer);
            } catch (_) {}
          }
          state.overlayContainer = null;
        }
      }

      function removeOwnedStyleElement() {
        if (state.styleElement) {
          const parent = getParentNode(state.styleElement);
          if (parent) {
            try {
              nodeRemoveChild.call(parent, state.styleElement);
            } catch (_) {}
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
        state.activeHighlightSpecs = [];
        state.highlightMode = "none";
        state.appliedPalette = {};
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
        const host = getDocRoot();
        if (!host) {
          return { ok: false, reason: "Document body unavailable for highlight overlays." };
        }

        const container = docCreateElement.call(document, "div");
        state.ownedNodes.add(container);
        elemSetAttribute.call(container, "aria-hidden", "true");
        container.style.position = "absolute";
        container.style.top = "0px";
        container.style.left = "0px";
        container.style.width = "0px";
        container.style.height = "0px";
        container.style.pointerEvents = "none";
        container.style.userSelect = "none";
        container.style.zIndex = "2147483640";
        nodeAppendChild.call(host, container);

        // Verify inline styles were not stripped/blocked by a strict document CSP.
        const computed = window.getComputedStyle(container);
        if (computed && computed.pointerEvents !== "none") {
          const parent = getParentNode(container);
          if (parent) {
            try {
              nodeRemoveChild.call(parent, container);
            } catch (_) {}
          }
          return { ok: false, reason: "Document Content-Security-Policy blocked highlight styles." };
        }
        state.overlayContainer = container;

        const scrollX = window.scrollX || 0;
        const scrollY = window.scrollY || 0;

        for (let i = 0; i < specs.length; i += 1) {
          const spec = specs[i];
          const color = palette[spec.bucket] || "rgba(255, 77, 184, 0.24)";
          let rects = [];
          try {
            rects = spec.range.getClientRects();
          } catch (_) {
            continue;
          }
          for (let j = 0; j < rects.length; j += 1) {
            const r = rects[j];
            if (r.width <= 0 || r.height <= 0) continue;
            const box = docCreateElement.call(document, "div");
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
            nodeAppendChild.call(container, box);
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
          rules.push("::highlight(" + state.highlightPrefix + bucket + ") { background-color: " + color + "; }");
        }
        const cssText = rules.join("\n");
        if (!cssText) {
          removeOwnedStyleElement();
          return false;
        }

        if (state.styleElement && isNodeConnected(state.styleElement) && state.appliedStyleSignature === cssText) {
          try {
            if (state.styleElement.sheet && state.styleElement.sheet.cssRules && state.styleElement.sheet.cssRules.length > 0) {
              return true;
            }
          } catch (_) {}
        }

        if (!state.styleElement || !isNodeConnected(state.styleElement)) {
          removeOwnedStyleElement();
          const parent = getDocHead(document) || getDocElement(document);
          if (!parent) return false;
          const styleEl = docCreateElement.call(document, "style");
          state.ownedNodes.add(styleEl);
          nodeAppendChild.call(parent, styleEl);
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

      function handleTrustedPointerDown(event) {
        if (event && event.isTrusted) {
          state.trustedPointerDown = true;
          state.lastTrustedGestureAt = Date.now();
        }
      }

      function handleTrustedPointerUp(event) {
        if (event && event.isTrusted) {
          state.trustedPointerDown = false;
          state.lastTrustedGestureAt = Date.now();
          flushImmediatelyIfPending();
          state.lastTrustedGestureAt = 0;
        } else if (!state.pageScriptsEnabled) {
          flushImmediatelyIfPending();
        }
      }

      function handleTrustedKeyDown(event) {
        if (event && event.isTrusted) {
          state.lastTrustedGestureAt = Date.now();
        }
      }

      function handleTrustedKeyUp(event) {
        if (event && event.isTrusted) {
          state.lastTrustedGestureAt = Date.now();
          flushImmediatelyIfPending();
          state.lastTrustedGestureAt = 0;
        } else if (!state.pageScriptsEnabled) {
          flushImmediatelyIfPending();
        }
      }

      function handleTrustedSelectionGesture(event) {
        if (event && event.isTrusted) {
          state.lastTrustedGestureAt = Date.now();
          flushImmediatelyIfPending();
          state.lastTrustedGestureAt = 0;
        }
      }

      function handleTrustedSelectStart(event) {
        if (event && event.isTrusted) {
          state.lastTrustedGestureAt = Date.now();
        }
      }

      function handleBlur() {
        state.trustedPointerDown = false;
        state.lastTrustedGestureAt = 0;
        flushImmediatelyIfPending();
      }

      function handleResize() {
        invalidateWalkCache();
        if (state.highlightMode === "overlay" && state.activeHighlightSpecs.length > 0) {
          reconcileHighlightsAfterMutation([], false, true);
        }
      }

      function attachDocumentListeners() {
        if (state.listenersAttached) return;
        eventAddListener.call(document, "selectionchange", scheduleSelectionFlush, false);
        eventAddListener.call(document, "pointerdown", handleTrustedPointerDown, true);
        eventAddListener.call(document, "mousedown", handleTrustedPointerDown, true);
        eventAddListener.call(document, "pointerup", handleTrustedPointerUp, true);
        eventAddListener.call(document, "mouseup", handleTrustedPointerUp, true);
        eventAddListener.call(document, "dblclick", handleTrustedSelectionGesture, true);
        eventAddListener.call(document, "contextmenu", handleTrustedSelectionGesture, true);
        eventAddListener.call(document, "keydown", handleTrustedKeyDown, true);
        eventAddListener.call(document, "keyup", handleTrustedKeyUp, true);
        eventAddListener.call(document, "selectstart", handleTrustedSelectStart, true);
        eventAddListener.call(document, "change", invalidateWalkCache, true);
        eventAddListener.call(document, "toggle", invalidateWalkCache, true);
        eventAddListener.call(window, "blur", handleBlur, false);
        eventAddListener.call(window, "hashchange", invalidateWalkCache, { passive: true });
        eventAddListener.call(window, "resize", handleResize, { passive: true });
        state.listenersAttached = true;
      }

      function detachDocumentListeners() {
        if (!state.listenersAttached) return;
        eventRemoveListener.call(document, "selectionchange", scheduleSelectionFlush, false);
        eventRemoveListener.call(document, "pointerdown", handleTrustedPointerDown, true);
        eventRemoveListener.call(document, "mousedown", handleTrustedPointerDown, true);
        eventRemoveListener.call(document, "pointerup", handleTrustedPointerUp, true);
        eventRemoveListener.call(document, "mouseup", handleTrustedPointerUp, true);
        eventRemoveListener.call(document, "dblclick", handleTrustedSelectionGesture, true);
        eventRemoveListener.call(document, "contextmenu", handleTrustedSelectionGesture, true);
        eventRemoveListener.call(document, "keydown", handleTrustedKeyDown, true);
        eventRemoveListener.call(document, "keyup", handleTrustedKeyUp, true);
        eventRemoveListener.call(document, "selectstart", handleTrustedSelectStart, true);
        eventRemoveListener.call(document, "change", invalidateWalkCache, true);
        eventRemoveListener.call(document, "toggle", invalidateWalkCache, true);
        eventRemoveListener.call(window, "blur", handleBlur, false);
        eventRemoveListener.call(window, "hashchange", invalidateWalkCache, false);
        eventRemoveListener.call(window, "resize", handleResize, false);
        state.listenersAttached = false;
      }

      globalThis.__neonInkPassageBridge = {
        installed: true,
        activate: function(token, maxPreviewLength, pageScriptsEnabled) {
          if (state.debounceTimer !== null) {
            clearTimeout(state.debounceTimer);
            state.debounceTimer = null;
          }
          if (state.mutationReconcileTimer !== null) {
            clearTimeout(state.mutationReconcileTimer);
            state.mutationReconcileTimer = null;
          }
          clearHighlightsInternal(true);
          invalidateWalkCache();
          state.walkCount = 0;
          state.reconcileCount = 0;
          state.styleRewriteCount = 0;
          state.domMutationVersion = 0;
          state.reconciledDomMutationVersion = 0;
          state.dirtyTargets = [];
          state.dirtyGlobalMutation = false;
          state.dirtyLayout = false;
          state.trustedPointerDown = false;
          state.lastTrustedGestureAt = 0;
          state.hasShadowDOM = false;
          state.token = token || "";
          state.highlightPrefix = makeOpaqueHighlightPrefix();
          state.maxPreviewLength = maxPreviewLength || 240;
          state.pageScriptsEnabled = !!pageScriptsEnabled;
          clearPreservedSelectionState();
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
          if (state.mutationReconcileTimer !== null) {
            clearTimeout(state.mutationReconcileTimer);
            state.mutationReconcileTimer = null;
          }
          clearHighlightsInternal(true);
          invalidateWalkCache();
          detachDocumentListeners();
          stopMutationObserver();
          state.token = "";
          state.dirtyTargets = [];
          state.dirtyGlobalMutation = false;
          state.dirtyLayout = false;
          state.trustedPointerDown = false;
          state.lastTrustedGestureAt = 0;
          state.hasShadowDOM = false;
          clearPreservedSelectionState();
          state.lastPostedKind = "";
          state.lastPostedPreview = "";
          return { ok: true };
        },
        captureSnapshot: function(token, includeSelection) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          flushPendingMutationReconciliation();

          let targetRange = null;
          let selectionSource = "none";

          if (includeSelection) {
            const sel = window.getSelection();
            if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
              const liveRange = sel.getRangeAt(0);
              const liveRangeText = safeRangeText(liveRange);
              if (
                sel.toString().length > 0 &&
                liveRangeText.length > 0 &&
                isRangeConnected(liveRange) &&
                !isRangeInShadowDOM(liveRange) &&
                !isNodeOrAncestorHidden(liveRange.commonAncestorContainer) &&
                isSelectionTrusted(liveRange)
              ) {
                targetRange = liveRange;
                selectionSource = "live";
                try {
                  state.lastNonEmptyRange = liveRange.cloneRange();
                  state.lastSelectedText = state.lastNonEmptyRange.toString();
                } catch (_) {}
              }
            }
            if (!targetRange) {
              if (isPreservedRangeValid(state.lastNonEmptyRange, state.lastSelectedText)) {
                targetRange = state.lastNonEmptyRange;
                selectionSource = "preservedAcrossFocusLoss";
              } else if (state.lastNonEmptyRange) {
                clearPreservedSelectionState();
                postSelectionMessage("cleared", "");
              }
            }
          }

          let walked;
          if (targetRange) {
            walked = walkVisibleDocument({
              collectSegments: true,
              targetRange: targetRange
            });
            state.walkCount += 1;
            drainPendingMutationRecords();
            storeWalkCache(walked);
          } else {
            walked = getCachedWalk();
          }

          if (!targetRange || walked.rangeStart === null || walked.rangeEnd === null || walked.rangeEnd <= walked.rangeStart) {
            if (includeSelection && targetRange) {
              clearPreservedSelectionState();
              postSelectionMessage("cleared", "");
            }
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
          flushPendingMutationReconciliation();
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
            const bucket = typeof item.bucket === "string" ? item.bucket : "b0";
            const expectedText = typeof item.expectedText === "string" ? item.expectedText : null;
            if (start < 0 || length <= 0 || start >= totalLen) {
              skippedCount += 1;
              continue;
            }
            if (expectedText !== null) {
              if (start + length > totalLen || walked.visibleText.slice(start, start + length) !== expectedText) {
                skippedCount += 1;
                continue;
              }
            }
            const clampedLen = Math.min(length, totalLen - start);
            const mapped = domRangeForUTF16(walked.segments, totalLen, start, clampedLen);
            if (!mapped || !mapped.range) {
              skippedCount += 1;
              continue;
            }
            let expectedRangeText = "";
            try {
              expectedRangeText = mapped.range.toString();
            } catch (_) {
              skippedCount += 1;
              continue;
            }
            const expectedVisibleText = expectedText !== null
              ? expectedText
              : walked.visibleText.slice(start, start + clampedLen);
            appliedCount += 1;
            if (!byBucket[bucket]) {
              byBucket[bucket] = [];
            }
            byBucket[bucket].push(mapped.range);
            resolvedSpecs.push({
              bucket: bucket,
              range: mapped.range,
              start: start,
              length: clampedLen,
              expectedText: expectedVisibleText,
              expectedRangeText: expectedRangeText
            });
          }

          if (appliedCount === 0) {
            const cssSupported = (typeof CSS !== "undefined" && !!CSS.highlights && typeof Highlight !== "undefined");
            return {
              mode: cssSupported ? "css" : "overlay",
              appliedCount: 0,
              skippedOutOfBoundsCount: skippedCount
            };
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
              const key = state.highlightPrefix + bucket;
              CSS.highlights.set(key, new Highlight(...byBucket[bucket]));
              state.ownedHighlightKeys.push(key);
            }
            state.activeHighlightSpecs = resolvedSpecs;
            state.highlightMode = "css";
            state.appliedPalette = palette || {};
            return {
              mode: "css",
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount
            };
          }

          const overlayOutcome = renderOverlayRects(resolvedSpecs, palette || {});
          if (overlayOutcome.ok) {
            state.activeHighlightSpecs = resolvedSpecs;
            state.highlightMode = "overlay";
            state.appliedPalette = palette || {};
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
        jumpToRange: function(token, start, length, expectedText, expectedContext, expectedContextOffset) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          flushPendingMutationReconciliation();
          const walked = getCachedWalk();
          const totalLen = walked.utf16Length;
          if (totalLen <= 0) {
            if (typeof expectedText === "string" && expectedText.length > 0) {
              return { error: "staleText", documentUTF16Length: 0 };
            }
            return { error: "empty", documentUTF16Length: 0 };
          }
          if (typeof expectedText === "string" && expectedText.length > 0) {
            if (
              start < 0 ||
              length <= 0 ||
              start + length > totalLen ||
              walked.visibleText.slice(start, start + length) !== expectedText
            ) {
              return { error: "staleText", documentUTF16Length: totalLen };
            }
          } else if (
            length === 0 &&
            typeof expectedContext === "string" &&
            typeof expectedContextOffset === "number"
          ) {
            if (start < 0 || start > totalLen) {
              return { error: "staleText", documentUTF16Length: totalLen };
            }
            const winStart = Math.max(0, start - expectedContextOffset);
            const winEnd = Math.min(totalLen, winStart + expectedContext.length);
            if (walked.visibleText.slice(winStart, winEnd) !== expectedContext) {
              return { error: "staleText", documentUTF16Length: totalLen };
            }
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
            const el = container && getNodeType(container) === Node.ELEMENT_NODE
              ? container
              : (container && getParentElement(container));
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
          clearPreservedSelectionState();
          state.lastPostedKind = "cleared";
          state.lastPostedPreview = "";
          const sel = window.getSelection();
          if (sel) {
            sel.removeAllRanges();
          }
          return { ok: true };
        },
        inspectDiagnostics: function() {
          flushPendingMutationReconciliation();
          let cssCount = 0;
          if (typeof CSS !== "undefined" && CSS.highlights) {
            for (let i = 0; i < state.ownedHighlightKeys.length; i += 1) {
              if (CSS.highlights.has(state.ownedHighlightKeys[i])) {
                cssCount += 1;
              }
            }
          }
          const overlayConnected = !!(state.overlayContainer && isNodeConnected(state.overlayContainer));
          const overlayBoxCount = overlayConnected ? getElemChildren(state.overlayContainer).length : 0;
          const styleConnected = !!(state.styleElement && isNodeConnected(state.styleElement));
          return {
            cssCount: cssCount,
            overlayCount: overlayConnected ? (1 + overlayBoxCount) : 0,
            styleCount: styleConnected ? 1 : 0,
            walkCount: state.walkCount,
            reconcileCount: state.reconcileCount,
            styleRewriteCount: state.styleRewriteCount,
            hasWalkCache: state.walkCache !== null,
            hasShadowDOM: state.hasShadowDOM,
            listenersAttached: state.listenersAttached
          };
        }
      };
    })();
    """#

    static let activateDocumentScript: String = bootstrapUserScript
        + "\nreturn globalThis.__neonInkPassageBridge.activate(token, maxPreviewLength, pageScriptsEnabled);"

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
    return globalThis.__neonInkPassageBridge.jumpToRange(token, start, length, expectedText, expectedContext, expectedContextOffset);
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
