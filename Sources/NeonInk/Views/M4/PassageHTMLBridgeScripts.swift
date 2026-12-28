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
      const docCreateTreeWalker = Document.prototype.createTreeWalker;
      const docHasFocus = Document.prototype.hasFocus;
      const docElementFromPoint = typeof Document.prototype.elementFromPoint === "function"
        ? Document.prototype.elementFromPoint
        : (typeof document.elementFromPoint === "function" ? document.elementFromPoint : null);
      const rangeGetClientRects = Range.prototype.getClientRects;
      const rangeGetBoundingClientRect = Range.prototype.getBoundingClientRect;
      const rangeIntersectsNode = Range.prototype.intersectsNode;
      const elemGetBoundingClientRect = Element.prototype.getBoundingClientRect;
      const getComputedStyleFn = window.getComputedStyle;
      const MAX_NATIVE_HIGHLIGHT_RECTS = 512;
      // A supported quote can contain one text node per UTF-16 unit.
      const MAX_TEXT_RANGES_PER_SPEC = 16 * 1024;
      const MAX_SYNC_OCCLUSION_RECTS = 32;
      const MAX_SETTLE_OCCLUSION_RECTS = 128;
      const getDocBody = protoGetter(Document.prototype, "body", HTMLDocument.prototype);
      const getDocHead = protoGetter(Document.prototype, "head", HTMLDocument.prototype);
      const getDocElement = protoGetter(Document.prototype, "documentElement");
      const getDocCompatMode = protoGetter(Document.prototype, "compatMode");
      const getDocFonts = protoGetter(Document.prototype, "fonts");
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
      const getElemClientWidth = protoGetter(Element.prototype, "clientWidth");
      const getElemClientHeight = protoGetter(Element.prototype, "clientHeight");
      const getElemClientLeft = protoGetter(Element.prototype, "clientLeft");
      const getElemClientTop = protoGetter(Element.prototype, "clientTop");
      const elemHasAttribute = Element.prototype.hasAttribute;
      const elemSetAttribute = Element.prototype.setAttribute;
      const getElemChildren = protoGetter(Element.prototype, "children");
      const getShadowRoot = protoGetter(Element.prototype, "shadowRoot");
      const TRUSTED_GESTURE_WINDOW_MS = 350;
      const MUTATION_RECONCILE_INTERVAL_MS = 80;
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
        token: "",
        highlightPrefix: "h0-",
        maxPreviewLength: 240,
        lastNonEmptyRange: null,
        lastSelectedText: "",
        lastPreview: "",
        rangeVersion: 0,
        lastPostedRangeVersion: 0,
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
        highlightRevision: 0,
        nativeRectsSequence: 0,
        nativeSyncTimer: null,
        nativeSyncRAF: null,
        nativeSettleTimer: null,
        nativePendingFromScroll: false,
        nativeNeedsValidation: false,
        lastPostedNativeRectsSignature: "",
        appliedPalette: {},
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
        mutationObserver: null,
        resizeObserver: null
      };

      const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });
      function selectionPreview(raw, limit) {
        if (raw.length <= limit) return raw;
        // Two extra UTF-16 units include the next scalar without segmenting the whole selection.
        const boundary = graphemes.segment(raw.slice(0, limit + 2)).containing(limit).index;
        return raw.slice(0, boundary);
      }

      function postSelectionMessage(kind, preview) {
        if (!state.token) return;
        const safePreview = typeof preview === "string" ? preview : "";
        if (state.lastPostedKind === kind && state.lastPostedPreview === safePreview && state.lastPostedRangeVersion === state.rangeVersion) {
          return;
        }
        state.lastPostedRangeVersion = state.rangeVersion;
        state.lastPostedKind = kind;
        state.lastPostedPreview = safePreview;
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.neonInkPassageSelection) {
            window.webkit.messageHandlers.neonInkPassageSelection.postMessage({
              token: state.token,
              kind: kind,
              rangeVersion: state.rangeVersion,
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

      function rememberTrustedRange(range, text) {
        if (!rangesEqual(range, state.lastNonEmptyRange) || text !== state.lastSelectedText) {
          state.rangeVersion += 1;
        }
        state.lastNonEmptyRange = range.cloneRange();
        state.lastSelectedText = text;
      }

      function hasRecentTrustedGesture() {
        if (!state.pageScriptsEnabled) return true;
        if (state.trustedPointerDown) return true;
        return state.lastTrustedGestureAt > 0 && (Date.now() - state.lastTrustedGestureAt) <= TRUSTED_GESTURE_WINDOW_MS;
      }

      function isSelectionTrusted(liveRange) {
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
                rememberTrustedRange(range, rangeText);
              } catch (_) {
                state.lastNonEmptyRange = null;
                state.lastSelectedText = "";
              }
              const limit = Math.max(16, state.maxPreviewLength || 240);
              const preview = selectionPreview(raw, limit);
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
          } else if (state.highlightMode !== "css" && spec.range.startContainer !== spec.range.endContainer) {
            // Previously hidden interior nodes may now be visible again.
            spec.textRanges = [];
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
                  spec.textRanges = buildTextRangesFromSegments(
                    walked.segments, mapped.startSegIndex, mapped.endSegIndex,
                    mapped.startNodeOffset, mapped.endNodeOffset, mapped.range
                  );
                }
              }
            }
            if (remappedRange !== null) {
              spec.range = remappedRange;
              spec.expectedRangeText = remappedRangeText;
              anyChanged = true;
            } else if (hadRange) {
              spec.range = null;
              spec.textRanges = [];
              spec.textRangeEntries = [];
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
        } else if (state.highlightMode === "native") {
          cancelNativeHighlightSync();
          state.nativeNeedsValidation = false;
          for (let i = 0; i < activeSpecs.length; i += 1) {
            ensureSpecTextRangesValid(activeSpecs[i]);
          }
          refreshSpecTextEntries(activeSpecs);
          postNativeHighlightRects(activeSpecs, false, true);
        } else if (state.highlightMode === "overlay") {
          if (!anyChanged && !dirtyLayout) {
            return;
          }
          if (activeSpecs.length === 0) {
            removeOwnedOverlay();
            return;
          }
          for (let i = 0; i < activeSpecs.length; i += 1) {
            ensureSpecTextRangesValid(activeSpecs[i]);
          }
          const outcome = renderOverlayRects(activeSpecs, state.appliedPalette);
          if (!outcome.ok) {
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
        // Keep the first deadline so continuous updates cannot starve reconciliation.
        if (!state.token || state.mutationReconcileTimer !== null) return;
        state.mutationReconcileTimer = setTimeout(reconcileAfterDOMMutation, MUTATION_RECONCILE_INTERVAL_MS);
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
          return { visibleText: "", utf16Length: 0, segments: [], rangeStart: null, rangeEnd: null };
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
            if (pendingSpace) pendingElementStart = true;
            else selStart = visLen;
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
          rangeEnd: selEnd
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
          return { range: collapsed };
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
          return { range: collapsed };
        }
        const endSeg = segments[endSegIndex];

        let endNodeOffset;
        if (end >= endSeg.visEnd) {
          endNodeOffset = endSeg.nodeEnd;
        } else if ((endSeg.nodeEnd - endSeg.nodeStart) === (endSeg.visEnd - endSeg.visStart)) {
          endNodeOffset = endSeg.nodeStart + (end - endSeg.visStart);
        } else {
          endNodeOffset = endSeg.nodeEnd;
        }

        const range = docCreateRange.call(document);
        range.setStart(startSeg.node, startNodeOffset);
        range.setEnd(endSeg.node, endNodeOffset);
        return {
          range: range,
          startSegIndex: startSegIndex,
          endSegIndex: endSegIndex,
          startNodeOffset: startNodeOffset,
          endNodeOffset: endNodeOffset
        };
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

      function cancelNativeHighlightSync() {
        if (state.nativeSyncRAF !== null) { try { cancelAnimationFrame(state.nativeSyncRAF); } catch (_) {} state.nativeSyncRAF = null; }
        if (state.nativeSyncTimer !== null) { clearTimeout(state.nativeSyncTimer); state.nativeSyncTimer = null; }
        if (state.nativeSettleTimer !== null) { clearTimeout(state.nativeSettleTimer); state.nativeSettleTimer = null; }
        state.nativePendingFromScroll = false;
      }

      function getViewportSize() {
        const winW = Math.max(0, window.innerWidth || 0);
        const winH = Math.max(0, window.innerHeight || 0);
        const root = (getDocCompatMode(document) === "BackCompat" ? getDocBody(document) : getDocElement(document)) || getDocElement(document);
        if (!root) return { width: winW, height: winH };
        const cw = getElemClientWidth(root);
        const ch = getElemClientHeight(root);
        const vw = (cw > 0 && (winW === 0 || cw <= winW)) ? cw : winW;
        const vh = (ch > 0 && (winH === 0 || ch <= winH)) ? ch : winH;
        return { width: vw, height: vh };
      }

      function buildTextRangesFromSegments(segments, startSegIndex, endSegIndex, startNodeOffset, endNodeOffset, fallbackRange) {
        if (!segments || typeof startSegIndex !== "number" || typeof endSegIndex !== "number" || startSegIndex > endSegIndex) {
          return fallbackRange ? [fallbackRange] : [];
        }
        const firstSeg = segments[startSegIndex];
        const lastSeg = segments[endSegIndex];
        if (!firstSeg || !lastSeg) {
          return fallbackRange ? [fallbackRange] : [];
        }
        if (firstSeg.node === lastSeg.node) {
          return fallbackRange ? [fallbackRange] : [];
        }
        const ranges = [];
        let runNode = null;
        let runStart = 0;
        let runEnd = 0;

        function flushRun() {
          if (!runNode || runEnd <= runStart || ranges.length >= MAX_TEXT_RANGES_PER_SPEC) return;
          try {
            const r = docCreateRange.call(document);
            r.setStart(runNode, runStart);
            r.setEnd(runNode, runEnd);
            ranges.push(r);
          } catch (_) {}
        }

        for (let k = startSegIndex; k <= endSegIndex; k += 1) {
          const seg = segments[k];
          const segStart = (k === startSegIndex) ? startNodeOffset : seg.nodeStart;
          const segEnd = (k === endSegIndex) ? endNodeOffset : seg.nodeEnd;
          if (segEnd <= segStart) continue;
          if (seg.node === runNode) {
            if (segEnd > runEnd) runEnd = segEnd;
          } else {
            flushRun();
            if (ranges.length >= MAX_TEXT_RANGES_PER_SPEC) break;
            runNode = seg.node;
            runStart = segStart;
            runEnd = segEnd;
          }
        }
        flushRun();
        return ranges;
      }

      function rebuildTextRangesFromRange(range) {
        if (!range || range.collapsed) return [];
        const sc = range.startContainer;
        const ec = range.endContainer;
        if (sc === ec && getNodeType(sc) === Node.TEXT_NODE) {
          return isNodeOrAncestorHidden(sc) ? [] : [range];
        }
        const root = range.commonAncestorContainer;
        if (!root) return [range];
        const ranges = [];
        try {
          const walker = docCreateTreeWalker.call(document, root, NodeFilter.SHOW_TEXT, null);
          let node = walker.nextNode();
          while (node && ranges.length < MAX_TEXT_RANGES_PER_SPEC) {
            const val = getNodeValue(node) || "";
            if (val.length > 0 && !isNodeOrAncestorHidden(node)) {
              let intersects = false;
              try { intersects = rangeIntersectsNode.call(range, node); } catch (_) { intersects = false; }
              if (intersects) {
                const startOff = (node === sc) ? Math.min(Math.max(0, range.startOffset), val.length) : 0;
                const endOff = (node === ec) ? Math.min(Math.max(0, range.endOffset), val.length) : val.length;
                if (endOff > startOff) {
                  const sub = docCreateRange.call(document);
                  sub.setStart(node, startOff);
                  sub.setEnd(node, endOff);
                  ranges.push(sub);
                }
              }
            }
            node = walker.nextNode();
          }
        } catch (_) {
          return [range];
        }
        return ranges;
      }

      function ensureSpecTextRangesValid(spec) {
        if (!spec || !spec.range) return;
        const existing = spec.textRanges;
        let needsRebuild = !Array.isArray(existing) || existing.length === 0;
        if (!needsRebuild) {
          for (let i = 0; i < existing.length; i += 1) {
            const tr = existing[i];
            if (
              !tr ||
              tr.collapsed ||
              tr.startContainer !== tr.endContainer ||
              getNodeType(tr.startContainer) !== Node.TEXT_NODE ||
              !isRangeConnected(tr) ||
              isNodeOrAncestorHidden(tr.startContainer)
            ) {
              needsRebuild = true;
              break;
            }
          }
        }
        if (needsRebuild) {
          spec.textRanges = rebuildTextRangesFromRange(spec.range);
        }
      }

      function userScrollable(overflow) {
        return overflow === "auto" || overflow === "scroll" || overflow === "overlay";
      }

      function collectClipAncestors(startEl) {
        const clips = [];
        if (!startEl) return clips;
        const docEl = getDocElement(document);
        const docBody = getDocBody(document);
        let current = startEl;
        while (current && current !== docEl && current !== docBody) {
          let style = null;
          try { style = getComputedStyleFn.call(window, current); } catch (_) { break; }
          if (style) {
            const display = style.display || "";
            if (display !== "inline" && display !== "contents") {
              const ox = style.overflowX || style.overflow || "visible";
              const oy = style.overflowY || style.overflow || "visible";
              const clipX = (ox !== "visible");
              const clipY = (oy !== "visible");
              if (clipX || clipY) {
                clips.push({ el: current, clipX, clipY, scrollX: userScrollable(ox), scrollY: userScrollable(oy) });
              }
            }
            if (style.position === "fixed") {
              break;
            }
          }
          current = getParentElement(current);
        }
        return clips;
      }

      function clientBox(el) {
        const rect = elemGetBoundingClientRect.call(el);
        const left = rect.left + getElemClientLeft(el);
        const top = rect.top + getElemClientTop(el);
        return { left, top, right: left + getElemClientWidth(el), bottom: top + getElemClientHeight(el) };
      }

      function clipBounds(clips, cache, width, height) {
        let minX = width === Infinity ? -Infinity : 0;
        let minY = height === Infinity ? -Infinity : 0;
        let maxX = width, maxY = height;
        for (const clip of clips) {
          let box = cache.get(clip.el);
          if (!box) {
            box = clientBox(clip.el);
            cache.set(clip.el, box);
          }
          if (clip.clipX) {
            minX = Math.max(minX, box.left);
            maxX = Math.min(maxX, box.right);
          }
          if (clip.clipY) {
            minY = Math.max(minY, box.top);
            maxY = Math.min(maxY, box.bottom);
          }
          if (maxX <= minX || maxY <= minY) break;
        }
        return { minX, minY, maxX, maxY };
      }

      function revealRange(range, isCaretTarget) {
        // Separators map to the start of the following text node, EOF to
        // the end of the last one. Measure a character without changing selection.
        const caret = isCaretTarget || range.collapsed;
        const parent = getParentElement(range.startContainer);
        if (range.collapsed && getNodeType(range.startContainer) === Node.TEXT_NODE) {
          range = range.cloneRange();
          if (range.startOffset > 0) {
            range.setStart(range.startContainer, range.startOffset - 1);
          } else if (getNodeValue(range.startContainer)) {
            range.setEnd(range.startContainer, 1);
          }
        }
        function firstLine() {
          const rects = rangeGetClientRects.call(range);
          for (let i = 0; i < rects.length; i += 1) {
            if (rects[i].width > 0 && rects[i].height > 0) return rects[i];
          }
          // A zero-size inline token at the caret may have no glyph box.
          // Stop at its containing block rather than jumping to an unrelated ancestor.
          if (caret) {
            let el = parent;
            while (el && el !== getDocRoot()) {
              const rect = elemGetBoundingClientRect.call(el);
              if (rect.width > 0 && rect.height > 0) return rect;
              if (getComputedStyleFn.call(window, el).display !== "inline") break;
              el = getParentElement(el);
            }
          }
          return null;
        }
        function revealed(start, end, low, high) {
          if (high <= low) return false;
          if (end - start > high - low) return start < high && end > low;
          // WebKit may round a fractional scroll offset to a whole pixel.
          return start >= low - 1 && end <= high + 1;
        }
        function offset(start, end, low, high) {
          if (start >= low && end <= high) return 0;
          return start - low - Math.max(0, (high - low - (end - start)) / 2);
        }
        // Only the portion inside fixed clips can ever be revealed. Scroll
        // outer panels to that portion and remeasure it after each movement.
        const fixedClips = [];
        function intersect(line, box, clipX, clipY) {
          const left = clipX ? Math.max(line.left, box.left) : line.left;
          const right = clipX ? Math.min(line.right, box.right) : line.right;
          const top = clipY ? Math.max(line.top, box.top) : line.top;
          const bottom = clipY ? Math.min(line.bottom, box.bottom) : line.bottom;
          return left < right && top < bottom ? { left, right, top, bottom } : null;
        }
        function visibleLine() {
          let line = firstLine();
          for (const clip of fixedClips) {
            if (!line) break;
            line = intersect(line, clientBox(clip.el), clip.clipX, clip.clipY);
          }
          return line;
        }
        let line = firstLine();
        if (!line) return false;
        const clips = collectClipAncestors(parent);
        for (const clip of clips) {
          const box = clientBox(clip.el);
          const clipX = clip.clipX && !clip.scrollX;
          const clipY = clip.clipY && !clip.scrollY;
          if (clipX || clipY) {
            fixedClips.push({ el: clip.el, clipX, clipY });
            line = intersect(line, box, clipX, clipY);
            if (!line) return false;
          }
          const left = clip.scrollX ? offset(line.left, line.right, box.left, box.right) : 0;
          const top = clip.scrollY ? offset(line.top, line.bottom, box.top, box.bottom) : 0;
          if (left || top) {
            Element.prototype.scrollBy.call(clip.el, { left, top, behavior: "instant" });
            line = visibleLine();
            if (!line) return false;
          }
        }
        const vp = getViewportSize();
        window.scrollBy({
          left: offset(line.left, line.right, 0, vp.width),
          top: line.top - Math.round(vp.height * 0.25),
          behavior: "instant"
        });
        const bounds = clipBounds(clips, new Map(), vp.width, vp.height);
        const result = visibleLine();
        return result !== null && revealed(result.top, result.bottom, bounds.minY, bounds.maxY) &&
          revealed(result.left, result.right, bounds.minX, bounds.maxX);
      }

      function refreshSpecTextEntries(specs) {
        if (!specs || specs.length === 0) return;
        const clipCache = new Map();
        for (let i = 0; i < specs.length; i += 1) {
          const spec = specs[i];
          const textRanges = (spec.textRanges && spec.textRanges.length > 0) ? spec.textRanges : [spec.range];
          const entries = [];
          for (let j = 0; j < textRanges.length; j += 1) {
            const tr = textRanges[j];
            if (!tr) continue;
            const sc = tr.startContainer;
            const parent = sc && getNodeType(sc) === Node.ELEMENT_NODE ? sc : getParentElement(sc);
            let clips = null;
            if (parent) {
              clips = clipCache.get(parent);
              if (clips === undefined) {
                clips = collectClipAncestors(parent);
                clipCache.set(parent, clips);
              }
            }
            entries.push({ range: tr, parent: parent, clips: clips || [] });
          }
          spec.textRangeEntries = entries;
        }
      }

      function isHitOwnedByText(hit, textNode, textParent) {
        if (!hit) return true;
        if (hit === textParent) return true;
        try {
          return nodeContains.call(hit, textNode);
        } catch (_) {
          return true;
        }
      }

      function resolveOccluderRect(hit, textNode, textParent, sampleX, sampleY) {
        let bestRect = null;
        try { bestRect = elemGetBoundingClientRect.call(hit); } catch (_) { return null; }
        if (!bestRect || bestRect.width <= 0 || bestRect.height <= 0) return null;
        const docEl = getDocElement(document);
        const docBody = getDocBody(document);
        let cur = getParentElement(hit);
        let depth = 0;
        while (cur && cur !== docEl && cur !== docBody && depth < 8) {
          depth += 1;
          if (isHitOwnedByText(cur, textNode, textParent)) break;
          let r = null;
          try { r = elemGetBoundingClientRect.call(cur); } catch (_) { break; }
          if (r && r.left <= sampleX + 0.5 && r.right >= sampleX - 0.5 && r.top <= sampleY + 0.5 && r.bottom >= sampleY - 0.5) {
            bestRect = r;
          } else {
            break;
          }
          cur = getParentElement(cur);
        }
        return bestRect;
      }

      function clipRectForOcclusion(left, top, right, bottom, textNode, textParent) {
        if (!docElementFromPoint) return { left: left, top: top, right: right, bottom: bottom };
        const eps = 0.5;
        let l = left, t = top, r = right, b = bottom;

        for (let pass = 0; pass < 2; pass += 1) {
          const w = r - l, h = b - t;
          if (w <= 0.5 || h <= 0.5) return null;
          const cx = l + w * 0.5;
          const cy = t + h * 0.5;
          let midHit = null;
          try { midHit = docElementFromPoint.call(document, cx, cy); } catch (_) { return { left: l, top: t, right: r, bottom: b }; }
          if (!isHitOwnedByText(midHit, textNode, textParent)) {
            const occ = resolveOccluderRect(midHit, textNode, textParent, cx, cy);
            if (!occ) return null;
            const coversH = (occ.left <= l + eps && occ.right >= r - eps);
            const coversV = (occ.top <= t + eps && occ.bottom >= b - eps);
            if (coversH && coversV) return null;
            if (coversH) {
              if (occ.top <= t + eps && occ.bottom < b - eps) {
                t = occ.bottom;
                continue;
              }
              if (occ.bottom >= b - eps && occ.top > t + eps) {
                b = occ.top;
                continue;
              }
              return null;
            }
            if (coversV) {
              if (occ.left <= l + eps && occ.right < r - eps) {
                l = occ.right;
                continue;
              }
              if (occ.right >= r - eps && occ.left > l + eps) {
                r = occ.left;
                continue;
              }
              return null;
            }
            const lx = l + Math.min(2, w * 0.2);
            const rx = r - Math.min(2, w * 0.2);
            let leftHit = null, rightHit = null;
            try {
              leftHit = docElementFromPoint.call(document, lx, cy);
              rightHit = docElementFromPoint.call(document, rx, cy);
            } catch (_) {}
            if (!isHitOwnedByText(leftHit, textNode, textParent) && !isHitOwnedByText(rightHit, textNode, textParent)) {
              return null;
            }
            return { left: l, top: t, right: r, bottom: b };
          }

          if (pass === 0 && h > 3) {
            const inset = Math.min(1, h * 0.15);
            let trimmed = false;
            try {
              const topHit = docElementFromPoint.call(document, cx, t + inset);
              if (!isHitOwnedByText(topHit, textNode, textParent)) {
                const occ = resolveOccluderRect(topHit, textNode, textParent, cx, t + inset);
                if (occ && occ.left <= l + eps && occ.right >= r - eps && occ.top <= t + eps && occ.bottom > t && occ.bottom < b) {
                  t = occ.bottom;
                  trimmed = true;
                }
              }
              if (b - t > 3) {
                const botHit = docElementFromPoint.call(document, cx, b - inset);
                if (!isHitOwnedByText(botHit, textNode, textParent)) {
                  const occ = resolveOccluderRect(botHit, textNode, textParent, cx, b - inset);
                  if (occ && occ.left <= l + eps && occ.right >= r - eps && occ.bottom >= b - eps && occ.top < b && occ.top > t) {
                    b = occ.top;
                    trimmed = true;
                  }
                }
              }
            } catch (_) {}
            if (trimmed) continue;
          }

          return { left: l, top: t, right: r, bottom: b };
        }

        return (r - l > 0.5 && b - t > 0.5) ? { left: l, top: t, right: r, bottom: b } : null;
      }

      function computeNativeHighlightRects(specs, allowFullOcclusion) {
        const vp = getViewportSize();
        const vw = vp.width, vh = vp.height;
        const candidates = [];
        if (vw > 0 && vh > 0 && specs) {
          const clipBoxCache = new Map();
          for (let i = 0; i < specs.length && candidates.length < MAX_NATIVE_HIGHLIGHT_RECTS; i += 1) {
            const spec = specs[i];
            if (!spec.range) continue;
            const slot = typeof spec.slot === "number" ? spec.slot : 0;
            let specBounds = null;
            try { specBounds = rangeGetBoundingClientRect.call(spec.range); } catch (_) { continue; }
            if (
              !specBounds ||
              !Number.isFinite(specBounds.left) || !Number.isFinite(specBounds.top) ||
              !Number.isFinite(specBounds.right) || !Number.isFinite(specBounds.bottom) ||
              specBounds.width <= 0 || specBounds.height <= 0 ||
              specBounds.right <= 0 || specBounds.left >= vw ||
              specBounds.bottom <= 0 || specBounds.top >= vh
            ) {
              continue;
            }
            const entries = spec.textRangeEntries;
            if (!entries || entries.length === 0) continue;
            for (let e = 0; e < entries.length && candidates.length < MAX_NATIVE_HIGHLIGHT_RECTS; e += 1) {
              const entry = entries[e];
              const { minX, minY, maxX, maxY } = clipBounds(entry.clips, clipBoxCache, vw, vh);
              if (maxX <= minX || maxY <= minY) continue;
              let clientRects;
              try { clientRects = rangeGetClientRects.call(entry.range); } catch (_) { continue; }
              for (let j = 0; j < clientRects.length && candidates.length < MAX_NATIVE_HIGHLIGHT_RECTS; j += 1) {
                const r = clientRects[j];
                if (
                  !Number.isFinite(r.left) || !Number.isFinite(r.top) ||
                  !Number.isFinite(r.width) || !Number.isFinite(r.height) ||
                  r.width <= 0 || r.height <= 0
                ) {
                  continue;
                }
                const left = Math.max(minX, r.left);
                const top = Math.max(minY, r.top);
                const right = Math.min(maxX, r.left + r.width);
                const bottom = Math.min(maxY, r.top + r.height);
                if (right - left <= 0.25 || bottom - top <= 0.25) continue;
                candidates.push({
                  slot: slot,
                  left: left,
                  top: top,
                  right: right,
                  bottom: bottom,
                  textNode: entry.range.startContainer,
                  textParent: entry.parent
                });
              }
            }
          }
        }

        const deferredOcclusion = !allowFullOcclusion && candidates.length > MAX_SYNC_OCCLUSION_RECTS;
        const occlusionLimit = deferredOcclusion ? 0 : (allowFullOcclusion ? MAX_SETTLE_OCCLUSION_RECTS : MAX_SYNC_OCCLUSION_RECTS);
        const rects = [];
        const sigParts = [String(state.highlightRevision)];
        for (let i = 0; i < candidates.length && rects.length < MAX_NATIVE_HIGHLIGHT_RECTS; i += 1) {
          const cand = candidates[i];
          let box = cand;
          if (i < occlusionLimit) {
            box = clipRectForOcclusion(cand.left, cand.top, cand.right, cand.bottom, cand.textNode, cand.textParent);
            if (!box) continue;
          }
          const x = Math.round(box.left * 2) / 2;
          const y = Math.round(box.top * 2) / 2;
          const w = (Math.round(box.right * 2) / 2) - x;
          const h = (Math.round(box.bottom * 2) / 2) - y;
          if (w <= 0 || h <= 0) continue;
          rects.push({ slot: cand.slot, x: x, y: y, w: w, h: h });
          sigParts.push(cand.slot + "," + x + "," + y + "," + w + "," + h);
        }
        return {
          rects: rects,
          signature: sigParts.join(";"),
          deferredOcclusion: deferredOcclusion
        };
      }

      function postNativeHighlightRects(specs, force, allowFullOcclusion) {
        if (!state.token) return { rects: [], sequence: state.nativeRectsSequence, deferredOcclusion: false };
        const computed = computeNativeHighlightRects(specs, allowFullOcclusion);
        if (!force && computed.signature === state.lastPostedNativeRectsSignature) {
          return { rects: computed.rects, sequence: state.nativeRectsSequence, deferredOcclusion: computed.deferredOcclusion };
        }
        state.lastPostedNativeRectsSignature = computed.signature;
        state.nativeRectsSequence += 1;
        const seq = state.nativeRectsSequence;
        try {
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.neonInkPassageSelection;
          if (handler) {
            handler.postMessage({
              token: state.token,
              kind: "highlightRects",
              revision: state.highlightRevision,
              sequence: seq,
              rects: computed.rects
            });
          }
        } catch (_) {}
        return { rects: computed.rects, sequence: seq, deferredOcclusion: computed.deferredOcclusion };
      }

      function scheduleNativeHighlightSettle() {
        if (!state.token || state.highlightMode !== "native" || state.activeHighlightSpecs.length === 0) return;
        if (state.nativeSettleTimer !== null) clearTimeout(state.nativeSettleTimer);
        state.nativeSettleTimer = setTimeout(function() {
          state.nativeSettleTimer = null;
          if (!state.token || state.highlightMode !== "native" || state.activeHighlightSpecs.length === 0) return;
          postNativeHighlightRects(state.activeHighlightSpecs, false, true);
        }, 64);
      }

      function flushNativeHighlightRects() {
        const fromScroll = state.nativePendingFromScroll;
        cancelNativeHighlightSync();
        if (!state.token || state.highlightMode !== "native") return;
        if (state.nativeNeedsValidation) { state.nativeNeedsValidation = false; reconcileHighlightsAfterMutation([], true, true); return; }
        const res = postNativeHighlightRects(state.activeHighlightSpecs, false, !fromScroll);
        if (fromScroll && res.deferredOcclusion) {
          scheduleNativeHighlightSettle();
        }
      }

      function scheduleNativeHighlightSync(fromScroll) {
        if (!state.token || state.highlightMode !== "native" || state.activeHighlightSpecs.length === 0) return;
        if (!fromScroll) {
          state.nativePendingFromScroll = false;
        } else if (state.nativeSyncTimer === null && state.nativeSyncRAF === null) {
          state.nativePendingFromScroll = true;
        }
        if (state.nativeSyncTimer !== null || state.nativeSyncRAF !== null) return;
        if (typeof requestAnimationFrame === "function") state.nativeSyncRAF = requestAnimationFrame(flushNativeHighlightRects);
        state.nativeSyncTimer = setTimeout(flushNativeHighlightRects, 24);
      }

      function clearHighlightsInternal(removeStyleElement) {
        cancelNativeHighlightSync();
        state.nativeNeedsValidation = false;
        state.nativeRectsSequence = 0;
        state.lastPostedNativeRectsSignature = "";
        if (state.ownedHighlightKeys.length > 0 && typeof CSS !== "undefined" && CSS.highlights) {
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

        removeOwnedOverlay();
        if (removeStyleElement) {
          removeOwnedStyleElement();
        }
      }

      function renderOverlayRects(specs, palette) {
        removeOwnedOverlay();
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

        const origin = elemGetBoundingClientRect.call(container);
        const clipCache = new Map();
        refreshSpecTextEntries(specs);

        for (let i = 0; i < specs.length; i += 1) {
          const spec = specs[i];
          const color = palette[spec.bucket] || "rgba(255, 77, 184, 0.24)";
          for (const entry of spec.textRangeEntries) {
            const bounds = clipBounds(entry.clips, clipCache, Infinity, Infinity);
            let rects = [];
            try {
              rects = rangeGetClientRects.call(entry.range);
            } catch (_) {
              continue;
            }
            for (let j = 0; j < rects.length; j += 1) {
              const r = rects[j];
              const left = Math.max(r.left, bounds.minX);
              const top = Math.max(r.top, bounds.minY);
              const width = Math.min(r.right, bounds.maxX) - left;
              const height = Math.min(r.bottom, bounds.maxY) - top;
              if (!(width > 0 && height > 0)) continue;
              const box = docCreateElement.call(document, "div");
              state.ownedNodes.add(box);
              box.style.position = "absolute";
              box.style.left = (left - origin.left) + "px";
              box.style.top = (top - origin.top) + "px";
              box.style.width = width + "px";
              box.style.height = height + "px";
              box.style.backgroundColor = color;
              box.style.borderRadius = "2px";
              box.style.pointerEvents = "none";
              box.style.userSelect = "none";
              nodeAppendChild.call(container, box);
            }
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

      function handleTrustedGestureStart(event) {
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

      function handleBlur() {
        state.trustedPointerDown = false;
        state.lastTrustedGestureAt = 0;
        flushImmediatelyIfPending();
      }

      function handleScroll(event) {
        if (state.highlightMode === "native" && state.activeHighlightSpecs.length > 0) {
          scheduleNativeHighlightSync(true);
        } else if (state.highlightMode === "overlay" && event.target !== document) {
          state.dirtyLayout = true;
          scheduleMutationReconciliation();
        }
      }

      function handleLayoutChange(needsValidation) {
        if (state.highlightMode === "native" && state.activeHighlightSpecs.length > 0) {
          if (needsValidation) {
            state.nativeNeedsValidation = true;
          }
          scheduleNativeHighlightSync(false);
        } else if (needsValidation && state.highlightMode === "overlay" && state.activeHighlightSpecs.length > 0) {
          reconcileHighlightsAfterMutation([], true, true);
        }
      }

      function handlePassiveLayoutEvent() {
        handleLayoutChange(false);
      }

      function handleCacheInvalidatingLayoutEvent() {
        invalidateWalkCache();
        handleLayoutChange(true);
      }

      function stopResizeObserver() {
        if (state.resizeObserver) {
          try { state.resizeObserver.disconnect(); } catch (_) {}
          state.resizeObserver = null;
        }
      }

      function startResizeObserver() {
        stopResizeObserver();
        if (typeof ResizeObserver !== "function") return;
        try {
          const observer = new ResizeObserver(function() {
            handleLayoutChange(false);
          });
          const docEl = getDocElement(document);
          const docBody = getDocBody(document);
          if (docEl) observer.observe(docEl);
          if (docBody && docBody !== docEl) observer.observe(docBody);
          state.resizeObserver = observer;
        } catch (_) {
          state.resizeObserver = null;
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
        eventAddListener.call(document, "keydown", handleTrustedGestureStart, true);
        eventAddListener.call(document, "keyup", handleTrustedKeyUp, true);
        eventAddListener.call(document, "selectstart", handleTrustedGestureStart, true);
        eventAddListener.call(document, "change", invalidateWalkCache, true);
        eventAddListener.call(document, "toggle", handleCacheInvalidatingLayoutEvent, true);
        eventAddListener.call(document, "load", handlePassiveLayoutEvent, true);
        eventAddListener.call(document, "transitionend", handleCacheInvalidatingLayoutEvent, true);
        eventAddListener.call(document, "transitioncancel", handleCacheInvalidatingLayoutEvent, true);
        eventAddListener.call(document, "animationend", handleCacheInvalidatingLayoutEvent, true);
        eventAddListener.call(document, "animationcancel", handleCacheInvalidatingLayoutEvent, true);
        eventAddListener.call(window, "blur", handleBlur, false);
        eventAddListener.call(window, "hashchange", invalidateWalkCache, { passive: true });
        eventAddListener.call(window, "scroll", handleScroll, { capture: true, passive: true });
        eventAddListener.call(window, "resize", handleCacheInvalidatingLayoutEvent, { passive: true });
        try {
          const fonts = getDocFonts(document);
          if (fonts) eventAddListener.call(fonts, "loadingdone", handlePassiveLayoutEvent, false);
        } catch (_) {}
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
        eventRemoveListener.call(document, "keydown", handleTrustedGestureStart, true);
        eventRemoveListener.call(document, "keyup", handleTrustedKeyUp, true);
        eventRemoveListener.call(document, "selectstart", handleTrustedGestureStart, true);
        eventRemoveListener.call(document, "change", invalidateWalkCache, true);
        eventRemoveListener.call(document, "toggle", handleCacheInvalidatingLayoutEvent, true);
        eventRemoveListener.call(document, "load", handlePassiveLayoutEvent, true);
        eventRemoveListener.call(document, "transitionend", handleCacheInvalidatingLayoutEvent, true);
        eventRemoveListener.call(document, "transitioncancel", handleCacheInvalidatingLayoutEvent, true);
        eventRemoveListener.call(document, "animationend", handleCacheInvalidatingLayoutEvent, true);
        eventRemoveListener.call(document, "animationcancel", handleCacheInvalidatingLayoutEvent, true);
        eventRemoveListener.call(window, "blur", handleBlur, false);
        eventRemoveListener.call(window, "hashchange", invalidateWalkCache, false);
        eventRemoveListener.call(window, "scroll", handleScroll, true);
        eventRemoveListener.call(window, "resize", handleCacheInvalidatingLayoutEvent, false);
        try {
          const fonts = getDocFonts(document);
          if (fonts) eventRemoveListener.call(fonts, "loadingdone", handlePassiveLayoutEvent, false);
        } catch (_) {}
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
          state.highlightRevision = 0;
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
          startResizeObserver();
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
          stopResizeObserver();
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
                  rememberTrustedRange(liveRange, liveRangeText);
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
              selectionSource: "none"
            };
          }

          return {
            visibleText: walked.visibleText,
            selectionSource: selectionSource,
            rangeVersion: state.rangeVersion,
            rangeStart: walked.rangeStart,
            rangeLength: walked.rangeEnd - walked.rangeStart
          };
        },
        applyHighlights: function(token, highlights, palette, nativeOverlay, highlightRevision) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          const useNative = !!nativeOverlay;
          flushPendingMutationReconciliation();
          clearHighlightsInternal(useNative);

          if (!Array.isArray(highlights) || highlights.length === 0) {
            if (useNative) {
              state.highlightRevision = typeof highlightRevision === "number" ? highlightRevision : 0;
              return { mode: "overlay", appliedCount: 0, skippedOutOfBoundsCount: 0, rects: [] };
            }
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
          let lastHighlightApplied = false;
          let appliedCount = 0;
          let skippedCount = 0;

          for (let i = 0; i < highlights.length; i += 1) {
            const item = highlights[i];
            const start = typeof item.start === "number" ? item.start : -1;
            const length = typeof item.length === "number" ? item.length : 0;
            const bucket = typeof item.bucket === "string" ? item.bucket : "b0";
            const slot = typeof item.slot === "number" ? item.slot : 0;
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
            lastHighlightApplied = i === highlights.length - 1;
            appliedCount += 1;
            if (!useNative) {
              if (!byBucket[bucket]) {
                byBucket[bucket] = [];
              }
              byBucket[bucket].push(mapped.range);
            }
            const textRanges = buildTextRangesFromSegments(
              walked.segments,
              mapped.startSegIndex,
              mapped.endSegIndex,
              mapped.startNodeOffset,
              mapped.endNodeOffset,
              mapped.range
            );
            resolvedSpecs.push({
              bucket: bucket,
              slot: slot,
              range: mapped.range,
              textRanges: textRanges,
              textRangeEntries: [],
              start: start,
              length: clampedLen,
              expectedText: expectedVisibleText,
              expectedRangeText: expectedRangeText
            });
          }

          if (useNative) {
            state.highlightRevision = typeof highlightRevision === "number" ? highlightRevision : 0;
            if (appliedCount === 0) return { mode: "overlay", appliedCount: 0, skippedOutOfBoundsCount: skippedCount, rects: [], sequence: 0 };
            refreshSpecTextEntries(resolvedSpecs);
            state.activeHighlightSpecs = resolvedSpecs;
            state.highlightMode = "native";
            const computed = computeNativeHighlightRects(resolvedSpecs, true);
            state.lastPostedNativeRectsSignature = computed.signature;
            state.nativeRectsSequence += 1;
            return {
              mode: "overlay",
              lastHighlightApplied: lastHighlightApplied,
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount,
              rects: computed.rects,
              sequence: state.nativeRectsSequence
            };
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
              lastHighlightApplied: lastHighlightApplied,
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount
            };
          }

          const overlayOutcome = renderOverlayRects(resolvedSpecs, palette || {});
          if (overlayOutcome.ok) {
            state.activeHighlightSpecs = resolvedSpecs;
            state.highlightMode = "overlay";
            state.appliedPalette = palette || {};
            return {
              mode: "overlay",
              lastHighlightApplied: lastHighlightApplied,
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

          const didScroll = revealRange(mapped.range, effectiveLen === 0);
          if (didScroll && state.highlightMode === "native" && state.activeHighlightSpecs.length > 0) {
            scheduleNativeHighlightSync(false);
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
    return globalThis.__neonInkPassageBridge.applyHighlights(token, highlights, palette, nativeOverlay, highlightRevision);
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
