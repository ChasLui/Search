import Foundation

// Page-side scripts running strictly in Search's isolated content world
// (`Web.world`), never exposed to page scripts.
//
// 1. `PageTranslator.script`: Full-page translation engine with Immersive
//    Bilingual display (7 light/dark themes, inline code & safe link
//    preservation, <br>/mixed-block anchor placement, React/SPA deduplication,
//    atomic multi-target freshness check, layout safety, smart main-content
//    filtering, fresh-on-intersect lazy streaming) and zero-element Replace
//    mode, with instant mode/style switching and exact DOM restoration.
// 2. `PageTranslator.announce`: Lightweight passive interactive script (zero
//    DOM mutations until triggered) providing Hover-to-Translate, Input Box
//    Triple-Space Translation, Selection Translation Popup (closed Shadow DOM
//    with native pasteboard copy & saved-Range replace), and YouTube SPA /
//    HTML5 Video Bilingual Subtitles — all protected by a per-document token.

extension PageTranslator {
    /// CSS rules injected only when bilingual blocks are rendered (removed on
    /// switch to replace mode or restore).
    static let bilingualCSS = #"""
    @keyframes searchTrFade {
      from { opacity: 0; transform: translateY(2px); }
      to { opacity: 1; transform: translateY(0); }
    }
    @keyframes searchTrPulse {
      0%, 80%, 100% { opacity: 0.25; }
      40% { opacity: 0.85; }
    }
    .search-tr-wrap {
      margin: 0;
      padding: 0;
      border: 0;
      background: transparent;
      text-decoration: none;
      font: inherit !important;
      color: inherit !important;
      letter-spacing: inherit !important;
      text-align: inherit !important;
      unicode-bidi: plaintext !important;
    }
    .search-tr-block {
      display: block !important;
      margin-top: 0.42em !important;
      margin-bottom: 0.14em !important;
      font-size: 0.96em !important;
      line-height: 1.62 !important;
      font-weight: inherit !important;
      word-break: break-word !important;
      overflow-wrap: break-word !important;
      white-space: pre-wrap !important;
      animation: searchTrFade 150ms ease-out !important;
    }
    .search-tr-inline {
      display: inline !important;
      margin-left: 0.35em !important;
      font-size: 0.94em !important;
      opacity: 0.84 !important;
      animation: searchTrFade 140ms ease-out !important;
    }
    .search-tr-inner {
      margin: 0;
      padding: 0;
      border: 0;
      background: transparent;
      font: inherit !important;
      color: inherit !important;
    }
    .search-tr-code {
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace !important;
      font-size: 0.88em !important;
      padding: 0.08em 0.32em !important;
      border-radius: 4px !important;
      background: color-mix(in srgb, currentColor 9%, transparent) !important;
    }
    .search-tr-link {
      color: inherit !important;
      text-decoration: underline !important;
      text-decoration-color: color-mix(in srgb, currentColor 45%, transparent) !important;
      text-underline-offset: 2px !important;
      cursor: pointer !important;
    }
    .search-tr-loading {
      display: inline-flex !important;
      align-items: center !important;
      gap: 3px !important;
      margin-left: 6px !important;
      vertical-align: middle !important;
      pointer-events: none !important;
    }
    .search-tr-loading i {
      display: inline-block !important;
      width: 4px !important;
      height: 4px !important;
      border-radius: 50% !important;
      background: currentColor !important;
      animation: searchTrPulse 1.1s infinite ease-in-out !important;
    }
    .search-tr-loading i:nth-child(2) { animation-delay: 0.16s !important; }
    .search-tr-loading i:nth-child(3) { animation-delay: 0.32s !important; }

    /* Theme: clean */
    :root[data-search-tr-style="clean"] .search-tr-block,
    .search-tr-wrap[data-style="clean"].search-tr-block {
      opacity: 0.92 !important;
    }
    /* Theme: border (Immersive Translate classic left accent bar) */
    :root[data-search-tr-style="border"] .search-tr-block,
    .search-tr-wrap[data-style="border"].search-tr-block {
      border-left: 3px solid color-mix(in srgb, currentColor 32%, #3b82f6 68%) !important;
      padding-left: 0.72em !important;
      opacity: 0.94 !important;
    }
    /* Theme: dashed */
    :root[data-search-tr-style="dashed"] .search-tr-block .search-tr-inner,
    .search-tr-wrap[data-style="dashed"].search-tr-block .search-tr-inner {
      border-bottom: 1.5px dashed color-mix(in srgb, currentColor 36%, transparent) !important;
      padding-bottom: 1px !important;
    }
    /* Theme: weak (subtle muted aid) */
    :root[data-search-tr-style="weak"] .search-tr-block,
    .search-tr-wrap[data-style="weak"].search-tr-block {
      opacity: 0.72 !important;
    }
    /* Theme: highlight (soft adaptive tint) */
    :root[data-search-tr-style="highlight"] .search-tr-block,
    .search-tr-wrap[data-style="highlight"].search-tr-block {
      background: color-mix(in srgb, currentColor 7%, transparent) !important;
      border-radius: 6px !important;
      padding: 0.38em 0.62em !important;
    }
    /* Theme: blur (language learning mode — hover to reveal) */
    :root[data-search-tr-style="blur"] .search-tr-block,
    .search-tr-wrap[data-style="blur"].search-tr-block {
      filter: blur(4.5px) !important;
      transition: filter 0.2s ease !important;
      cursor: pointer !important;
    }
    :root[data-search-tr-style="blur"] .search-tr-block:hover,
    .search-tr-wrap[data-style="blur"].search-tr-block:hover {
      filter: none !important;
    }
    /* Theme: italic */
    :root[data-search-tr-style="italic"] .search-tr-block,
    .search-tr-wrap[data-style="italic"].search-tr-block {
      font-style: italic !important;
      opacity: 0.90 !important;
    }
    """#

    /// The page-side translation engine injected into each frame once.
    static let script: String = {
        let cssJSON = (try? JSONSerialization.data(withJSONObject: [bilingualCSS]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return #"""
        if (!window.__searchTr) (function () {
          var CSS_TEXT = (__CSS_JSON__)[0];
          var SKIP = { script:1, style:1, noscript:1, textarea:1, input:1, select:1, option:1, code:1, pre:1,
                       kbd:1, samp:1, 'var':1, svg:1, math:1, canvas:1, template:1, iframe:1, frame:1,
                       object:1, embed:1, video:1, audio:1, head:1 };
          var INLINE = { a:1, abbr:1, b:1, bdi:1, bdo:1, big:1, cite:1, data:1, del:1, dfn:1, em:1, font:1,
                         i:1, ins:1, label:1, mark:1, nobr:1, q:1, s:1, small:1, span:1, strike:1, strong:1,
                         sub:1, sup:1, time:1, tt:1, u:1, img:1, wbr:1, code:1, kbd:1, samp:1, 'var':1 };
          var FIXED = { code:1, kbd:1, samp:1, 'var':1 };
          var CHROME_TAGS = { nav:1, footer:1, aside:1 };
          var CHROME_ROLES = { navigation:1, menubar:1, menu:1, toolbar:1, banner:1, contentinfo:1, tablist:1 };
          var SKIP_CLASSES = [
            'notranslate', 'katex', 'katex-mathml', 'MathJax', 'mjx-container', 'MathJax_Display',
            'CodeMirror', 'cm-editor', 'monaco-editor', 'ace_editor', 'hljs', 'prism-code',
            'blob-code-inner', 'material-icons', 'material-symbols-outlined', 'material-symbols-rounded',
            'search-tr-wrap', 'search-tr-hover-wrap', 'search-tr-loading', 'search-tr-sub'
          ];
          var ATTRS = ['title', 'alt', 'placeholder', 'aria-label'];
          var LETTER = /\p{L}/u, SPACE = /\S/;
          var NOISE_URL = /^(?:https?:\/\/|www\.|mailto:|file:\/\/|\/[\w.\-\/]+$)\S*$/i;
          var NOISE_EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
          var NOISE_HANDLE = /^@[\w.\-]{1,40}$/;
          // Commit SHAs must contain at least one digit so pure-letter words like "defaced" aren't skipped.
          var NOISE_HASH = /^(?:(?=[0-9a-f]*\d)[0-9a-f]{7,40}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i;
          var NOISE_VER = /^v?\d+(?:\.\d+){1,3}(?:-[\w.]+)?$/i;

          var config = { mode: 'bilingual', style: 'border', scope: 'smart', targetLang: '', lazy: false };
          var texts = new Map();      // text node -> { orig, ours, sent, kept }
          var attrs = new Map();      // element -> { name: rec }
          var nodeToUnit = new WeakMap(); // text node -> active unit (prevents React duplicate wraps)
          var units = [];             // id -> unit state
          var watched = [], touched = [], whole = true;
          var applying = false, timer = 0;
          var run = null, out = null;
          var styledRoots = new Set();
          var deferredEls = new Set();
          var io = null;
          var hasMainRegion = false;

          function post(m) { try { webkit.messageHandlers.officeTranslate.postMessage(m); } catch (e) {} }
          function pending(rec, v) { return rec.ours !== v && rec.sent !== v && rec.kept !== v; }

          function isNoiseText(s) {
            var t = s.trim();
            if (!t || !LETTER.test(t)) return true;
            if (NOISE_URL.test(t) || NOISE_EMAIL.test(t) || NOISE_HANDLE.test(t) || NOISE_HASH.test(t) || NOISE_VER.test(t)) return true;
            return false;
          }

          function isSafeHref(href) {
            if (!href) return false;
            var h = href.trim();
            if (!h || h === '#') return false;
            if (/^(?:javascript|vbscript|data):/i.test(h)) return false;
            return true;
          }

          function insideAnchor(el) {
            return !!(el && el.closest && el.closest('a'));
          }

          function deferred(element) {
            return (element.hidden && getComputedStyle(element).display === 'none') ||
              (element.getAttribute('aria-hidden') === 'true' && element.matches('[role="tabpanel"],[role="menu"],[role="listbox"]'));
          }

          function closed(el) {
            if (!el || el.nodeType !== 1) return false;
            if (el.getAttribute('data-search-tr') === '1') return true;
            if (el.getAttribute('translate') === 'no') return true;
            if (el.getAttribute('aria-hidden') === 'true' && !el.querySelector('p,h1,h2,h3,h4,h5,h6')) {
              var tc = (el.textContent || '').trim();
              if (tc.length <= 24) return true;
            }
            if (el.classList) {
              for (var i = 0; i < SKIP_CLASSES.length; i++) {
                if (el.classList.contains(SKIP_CLASSES[i])) return true;
              }
            }
            var c = el.getAttribute('contenteditable');
            return c !== null && c !== 'false';
          }

          function isChromeElement(el) {
            if (config.scope !== 'smart') return false;
            var name = el.localName;
            if (CHROME_TAGS[name]) return true;
            if (name === 'header' && hasMainRegion) {
              if (!el.closest('article, main, [role="main"]')) return true;
            }
            var role = (el.getAttribute('role') || '').toLowerCase();
            if (CHROME_ROLES[role]) return true;
            return false;
          }

          function isCompactOrFlexBlock(el) {
            if (!el || el.nodeType !== 1) return true;
            var name = el.localName;
            if (name === 'button' || name === 'label' || name === 'option' || name === 'a' || name === 'span') return true;
            if (name === 'p' || name === 'blockquote' || name === 'figcaption' || name === 'dd' || name === 'dt' || name === 'summary') return false;
            try {
              var cs = getComputedStyle(el);
              if (!cs) return false;
              if (cs.whiteSpace === 'nowrap' || cs.whiteSpace === 'pre') return true;
              if (cs.display === 'inline' || cs.display === 'inline-flex') return true;
              if (cs.display === 'flex' && (cs.flexDirection === 'row' || cs.flexDirection === 'row-reverse')) {
                var r = el.getBoundingClientRect();
                if (r.height > 0 && r.height < 48) return true;
              }
            } catch (e) {}
            return false;
          }

          function ensureStyle(root) {
            if (config.mode !== 'bilingual') return;
            var doc = root && root.nodeType === 11 ? root : document;
            if (styledRoots.has(doc)) return;
            var host = doc === document ? (document.head || document.documentElement) : doc;
            if (!host) return;
            if (doc === document && !document.getElementById('__search_tr_style')) {
              var st = document.createElement('style');
              st.id = '__search_tr_style';
              st.setAttribute('data-search-tr', '1');
              st.textContent = CSS_TEXT;
              host.appendChild(st);
              document.documentElement.setAttribute('data-search-tr-style', config.style);
            } else if (doc !== document && !doc.querySelector('style[data-search-tr="1"]')) {
              var st2 = document.createElement('style');
              st2.setAttribute('data-search-tr', '1');
              st2.textContent = CSS_TEXT;
              host.appendChild(st2);
            }
            styledRoots.add(doc);
          }

          function removeStyles() {
            styledRoots.forEach(function (doc) {
              try {
                var nodes = doc.querySelectorAll('style[data-search-tr="1"]');
                for (var i = 0; i < nodes.length; i++) nodes[i].remove();
              } catch (e) {}
            });
            styledRoots.clear();
            try { document.documentElement.removeAttribute('data-search-tr-style'); } catch (e) {}
          }

          function blockOf(n) {
            var el = n.parentNode;
            while (el && el.nodeType === 1 && INLINE[el.localName]) el = el.parentNode;
            return el;
          }

          function ancestorLink(n, stopAt) {
            var el = n.parentNode;
            while (el && el !== stopAt && el.nodeType === 1) {
              if (el.localName === 'a' && el.hasAttribute('href')) {
                return { href: el.getAttribute('href'), target: el.getAttribute('target') || '', rel: el.getAttribute('rel') || '' };
              }
              el = el.parentNode;
            }
            return null;
          }

          function retirePreviousUnits(unitObj) {
            for (var i = 0; i < unitObj.targets.length; i++) {
              var node = unitObj.targets[i].node;
              if (!node) continue;
              var prev = nodeToUnit.get(node);
              if (prev && prev !== unitObj) {
                prev.superseded = true;
                if (prev.wrap) { prev.wrap.remove(); prev.wrap = null; }
                if (prev.loading) { prev.loading.remove(); prev.loading = null; }
              }
              nodeToUnit.set(node, unitObj);
            }
          }

          function close() {
            if (run && run.targets.some(function (t) { return !t.fixed; })) {
              var plain = '';
              for (var i = 0; i < run.parts.length; i++) {
                if (i > 0 && run.gaps[i]) plain += ' ';
                plain += run.parts[i];
              }
              if (!isNoiseText(plain)) {
                var id = units.length;
                var blk = run.block;
                var isTitle = blk && blk.localName === 'title';
                var inlineOnly = !isTitle && isCompactOrFlexBlock(blk);
                var unitObj = {
                  id: id,
                  targets: run.targets,
                  gaps: run.gaps,
                  parts: run.parts,
                  block: blk,
                  at: run.at,
                  isAttr: false,
                  isTitle: !!isTitle,
                  inlineOnly: inlineOnly,
                  wrap: null,
                  loading: null,
                  translated: null,
                  done: false,
                  superseded: false
                };
                units.push(unitObj);
                out.push({
                  id: id,
                  parts: run.parts,
                  gaps: run.gaps,
                  fixed: run.targets.map(function (t) { return !!t.fixed; }),
                  at: run.at,
                  block: blk
                });
              } else {
                for (var j = 0; j < run.targets.length; j++) {
                  if (run.targets[j].rec) {
                    run.targets[j].rec.kept = run.targets[j].rec.sent;
                    run.targets[j].rec.sent = null;
                  }
                }
              }
            }
            run = null;
          }

          function part(text, target, at, block, lead) {
            if (run && (run.block !== block || run.parts.length >= 16 || run.chars + text.length > 1500)) close();
            if (!run) run = { block: block, parts: [], gaps: [], targets: [], chars: 0, space: false, at: at };
            run.gaps.push(run.parts.length > 0 && (run.space || lead));
            run.parts.push(text.trim());
            run.targets.push(target);
            run.chars += text.length;
            run.space = /\s$/.test(text);
          }

          function fixedPart(el) {
            var t = el.textContent;
            if (!SPACE.test(t)) { if (run) run.space = true; return; }
            var tag = el.localName;
            part(t, { fixed: true, tag: tag, origText: t.trim(), node: el }, el, blockOf(el), /^\s/.test(t));
          }

          function attributes(el) {
            var name = el.localName;
            for (var i = 0; i < ATTRS.length; i++) {
              var a = ATTRS[i];
              if (config.scope === 'smart' && (a === 'title' || a === 'aria-label')) continue;
              if (a === 'alt' && name !== 'img' && name !== 'area' && name !== 'input') continue;
              if (a === 'placeholder' && name !== 'input' && name !== 'textarea') continue;
              var v = el.getAttribute(a);
              if (!v || isNoiseText(v)) continue;
              var map = attrs.get(el);
              if (!map) { map = {}; attrs.set(el, map); }
              var rec = map[a];
              if (rec && !pending(rec, v)) continue;
              if (!rec) { rec = map[a] = { orig: v }; } else if (rec.ours !== v) { rec.orig = v; rec.ours = null; }
              rec.kept = null; rec.sent = v;
              var id = units.length;
              units.push({
                id: id,
                targets: [{ el: el, attr: a, rec: rec }],
                gaps: [false],
                parts: [v.trim()],
                block: el,
                at: el,
                isAttr: true,
                isTitle: false,
                inlineOnly: true,
                wrap: null,
                loading: null,
                translated: null,
                done: false,
                superseded: false
              });
              out.push({ id: id, parts: [v.trim()], gaps: [false], fixed: [false], at: el, block: el });
            }
          }

          function element(el) {
            var name = el.localName;
            if (name === 'br') { close(); return NodeFilter.FILTER_SKIP; }
            if (deferred(el)) { close(); return NodeFilter.FILTER_REJECT; }
            if (closed(el)) {
              if (INLINE[name] && el.getAttribute('data-search-tr') !== '1') fixedPart(el); else close();
              return NodeFilter.FILTER_REJECT;
            }
            if (isChromeElement(el)) {
              close();
              return NodeFilter.FILTER_REJECT;
            }
            if (el.hasAttribute('title') || el.hasAttribute('alt') || el.hasAttribute('placeholder') || el.hasAttribute('aria-label')) attributes(el);
            if (SKIP[name]) {
              if (FIXED[name]) fixedPart(el); else close();
              return NodeFilter.FILTER_REJECT;
            }
            if (el.shadowRoot) { close(); watch(el.shadowRoot); walk(el.shadowRoot); close(); }
            if (!INLINE[name]) close();
            return NodeFilter.FILTER_SKIP;
          }

          function text(n) {
            var v = n.nodeValue;
            if (!v || !SPACE.test(v)) { if (run) run.space = true; return; }
            var block = blockOf(n);
            if (!LETTER.test(v)) { part(v, { fixed: true, origText: v.trim(), node: n }, n.parentNode, block, /^\s/.test(v)); return; }
            var rec = texts.get(n);
            if (rec && !pending(rec, v)) { close(); return; }
            if (!rec) { rec = { orig: v }; texts.set(n, rec); }
            else if (rec.ours !== v) { rec.orig = v; rec.ours = null; }
            rec.kept = null; rec.sent = v;
            var link = ancestorLink(n, block);
            part(v, { node: n, rec: rec, link: link }, n.parentNode, block, /^\s/.test(v));
          }

          function walk(root) {
            var doc = root.ownerDocument || root;
            var w = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
              acceptNode: function (n) { return n.nodeType === 1 ? element(n) : NodeFilter.FILTER_ACCEPT; }
            });
            for (var n = w.nextNode(); n; n = w.nextNode()) if (n.nodeType === 3) text(n);
            close();
          }

          function open(el) {
            for (var e = el; e; ) {
              if (e.nodeType === 11) { e = e.host; continue; }
              if (e.nodeType !== 1) { e = e.parentNode; continue; }
              if (SKIP[e.localName] || deferred(e) || closed(e) || isChromeElement(e)) return false;
              e = e.parentNode;
            }
            return true;
          }

          function top(el) {
            if (!el || !el.getBoundingClientRect) return 1e9;
            var r = el.getBoundingClientRect();
            if (r.width === 0 && r.height === 0) return 1e8;
            return r.bottom < 0 ? 1e7 - r.bottom : r.top;
          }

          function changed(node) {
            if (!whole) touched.push(node);
            if (touched.length > 200) { whole = true; touched = []; }
            if (!timer) timer = setTimeout(function () { timer = 0; post({ dirty: 1 }); }, 280);
          }

          var observer = new MutationObserver(function (records) {
            if (applying) return;
            for (var i = 0; i < records.length; i++) {
              var r = records[i], t = r.target;
              if (t && t.nodeType === 1 && t.getAttribute('data-search-tr') === '1') continue;
              if (r.type === 'characterData') {
                var k = texts.get(t);
                if (k && (k.ours === t.nodeValue || k.sent === t.nodeValue)) continue;
                changed(t.parentNode);
              } else if (r.type === 'attributes') {
                if (r.attributeName === 'hidden' || r.attributeName === 'aria-hidden') {
                  if (open(t)) changed(t);
                  continue;
                }
                var m = attrs.get(t), rec = m && m[r.attributeName];
                if (rec && (rec.ours === t.getAttribute(r.attributeName) || rec.sent === t.getAttribute(r.attributeName))) continue;
                changed(t);
              } else {
                var real = false;
                for (var j = 0; j < r.addedNodes.length; j++) {
                  var a = r.addedNodes[j];
                  if (a.nodeType === 1 && a.getAttribute('data-search-tr') === '1') continue;
                  if (a.nodeType === 1 || (a.nodeType === 3 && LETTER.test(a.nodeValue))) { real = true; break; }
                }
                if (real) changed(t);
              }
            }
          });

          function watch(root) {
            if (watched.indexOf(root) >= 0) return;
            watched.push(root);
            observer.observe(root, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ATTRS.concat(['hidden', 'aria-hidden']) });
          }

          function ensureObserver() {
            if (io || typeof IntersectionObserver === 'undefined') return;
            io = new IntersectionObserver(function (entries) {
              var woke = false;
              for (var i = 0; i < entries.length; i++) {
                if (!entries[i].isIntersecting) continue;
                var el = entries[i].target;
                io.unobserve(el);
                if (deferredEls.delete(el) && el.isConnected) {
                  touched.push(el);
                  woke = true;
                }
              }
              if (woke && !timer) {
                timer = setTimeout(function () { timer = 0; post({ dirty: 1 }); }, 80);
              }
            }, { rootMargin: '900px 0px' });
          }

          function insertBilingualWrap(u, wrap) {
            if (!u.block || u.block.nodeType !== 1) {
              if (u.at && u.at.parentNode) u.at.parentNode.insertBefore(wrap, u.at.nextSibling);
              return;
            }
            // Anchor right after the unit's last target inside `u.block` so
            // <br>-separated lines and mixed inline + child-block containers
            // keep every translation immediately beneath its own line.
            var lastNode = null;
            for (var i = u.targets.length - 1; i >= 0; i--) {
              var n = u.targets[i].node;
              if (n && n.isConnected && u.block.contains(n)) { lastNode = n; break; }
            }
            if (lastNode) {
              var anchor = lastNode;
              while (anchor && anchor.parentNode && anchor.parentNode !== u.block) {
                anchor = anchor.parentNode;
              }
              if (anchor && anchor.parentNode === u.block) {
                var sib = anchor.nextSibling;
                while (sib && sib.nodeType === 3 && !SPACE.test(sib.nodeValue || '')) sib = sib.nextSibling;
                if (sib) {
                  u.block.insertBefore(wrap, anchor.nextSibling);
                  return;
                }
              }
            }
            u.block.appendChild(wrap);
          }

          function renderBilingualUnit(u, parts) {
            if (u.superseded || !u.block || !u.block.isConnected) return 0;
            if (u.loading) { u.loading.remove(); u.loading = null; }
            retirePreviousUnits(u);
            var root = u.block.getRootNode ? u.block.getRootNode() : document;
            ensureStyle(root);

            var hasAny = false;
            for (var k = 0; k < u.targets.length; k++) {
              if (!u.targets[k].fixed && parts[k] != null && SPACE.test(parts[k])) { hasAny = true; break; }
            }
            if (!hasAny) return 0;

            var wrap = u.wrap;
            if (!wrap) {
              wrap = document.createElement('font');
              wrap.className = 'search-tr-wrap ' + (u.inlineOnly ? 'search-tr-inline' : 'search-tr-block');
              wrap.setAttribute('data-search-tr', '1');
              wrap.setAttribute('translate', 'no');
              wrap.setAttribute('dir', 'auto');
              if (config.targetLang) wrap.setAttribute('lang', config.targetLang);
              if (root !== document) wrap.setAttribute('data-style', config.style);
              u.wrap = wrap;
            } else {
              wrap.textContent = '';
              if (root !== document) wrap.setAttribute('data-style', config.style);
            }

            var inner = document.createElement('font');
            inner.className = 'search-tr-inner';
            if (u.inlineOnly) inner.appendChild(document.createTextNode('('));

            var blockInsideLink = insideAnchor(u.block);
            var wrote = false;
            for (var j = 0; j < u.targets.length; j++) {
              var t = u.targets[j];
              var piece = t.fixed ? (t.origText || u.parts[j] || '') : (parts[j] || '');
              piece = piece.trim();
              if (!piece) continue;
              if (wrote && u.gaps[j]) inner.appendChild(document.createTextNode(' '));
              if (t.fixed && FIXED[t.tag]) {
                var codeEl = document.createElement('font');
                codeEl.className = 'search-tr-code';
                codeEl.textContent = piece;
                inner.appendChild(codeEl);
              } else if (t.link && t.link.href) {
                if (!blockInsideLink && isSafeHref(t.link.href)) {
                  var aEl = document.createElement('a');
                  aEl.className = 'search-tr-link';
                  aEl.setAttribute('href', t.link.href);
                  if (t.link.target) aEl.setAttribute('target', t.link.target);
                  if (t.link.rel) aEl.setAttribute('rel', t.link.rel);
                  aEl.textContent = piece;
                  inner.appendChild(aEl);
                } else {
                  var linkSpan = document.createElement('font');
                  linkSpan.className = 'search-tr-link';
                  linkSpan.textContent = piece;
                  inner.appendChild(linkSpan);
                }
              } else {
                inner.appendChild(document.createTextNode(piece));
              }
              wrote = true;
            }
            if (u.inlineOnly) inner.appendChild(document.createTextNode(')'));
            if (!wrote) return 0;
            wrap.appendChild(inner);

            if (!wrap.isConnected) {
              insertBilingualWrap(u, wrap);
            }
            return 1;
          }

          function renderReplaceUnit(u, parts) {
            if (u.superseded) return 0;
            if (u.wrap) { u.wrap.remove(); u.wrap = null; }
            if (u.loading) { u.loading.remove(); u.loading = null; }
            retirePreviousUnits(u);
            var n = 0;
            for (var j = 0; j < u.targets.length; j++) {
              var t = u.targets[j];
              if (t.fixed) continue;
              var p = parts && parts[j];
              if (p == null || !SPACE.test(p)) {
                if (t.rec) t.rec.kept = t.rec.orig;
                continue;
              }
              var o = t.rec.orig;
              var v = o.match(/^\s*/)[0] + p.trim() + o.match(/\s*$/)[0];
              t.rec.ours = v;
              if (t.node && t.node.isConnected) { t.node.nodeValue = v; n++; }
              else if (t.el && t.el.isConnected) { t.el.setAttribute(t.attr, v); n++; }
            }
            return n;
          }

          function restoreUnitTextNodes(u) {
            for (var j = 0; j < u.targets.length; j++) {
              var t = u.targets[j];
              if (t.fixed || !t.rec) continue;
              if (t.node && t.rec.ours != null && t.node.nodeValue === t.rec.ours) {
                t.node.nodeValue = t.rec.orig;
                t.rec.ours = null;
                t.rec.kept = t.rec.orig;
              }
            }
          }

          window.__searchTr = {
            configure: function (opts) {
              if (!opts) return;
              if (opts.mode) config.mode = opts.mode;
              if (opts.style) config.style = opts.style;
              if (opts.scope) config.scope = opts.scope;
              if (opts.targetLang != null) config.targetLang = opts.targetLang;
              if (opts.lazy != null) config.lazy = !!opts.lazy;
            },
            setStyle: function (style) {
              config.style = style;
              if (config.mode === 'bilingual') {
                try { document.documentElement.setAttribute('data-search-tr-style', style); } catch (e) {}
                for (var i = 0; i < units.length; i++) {
                  var u = units[i];
                  if (u && !u.superseded && u.wrap && u.wrap.hasAttribute('data-style')) u.wrap.setAttribute('data-style', style);
                }
              }
            },
            setMode: function (newMode) {
              if (config.mode === newMode) return 0;
              applying = true;
              config.mode = newMode;
              var changedCount = 0;
              if (newMode === 'replace') {
                removeStyles();
                for (var i = 0; i < units.length; i++) {
                  var u = units[i];
                  if (!u || u.superseded || !u.done || !u.translated || u.isAttr || u.isTitle) continue;
                  if (u.wrap) { u.wrap.remove(); u.wrap = null; }
                  changedCount += renderReplaceUnit(u, u.translated);
                }
              } else {
                for (var i = 0; i < units.length; i++) {
                  var u = units[i];
                  if (!u || u.superseded || !u.done || !u.translated || u.isAttr || u.isTitle) continue;
                  restoreUnitTextNodes(u);
                  changedCount += renderBilingualUnit(u, u.translated);
                }
              }
              observer.takeRecords();
              applying = false;
              return changedCount;
            },
            setScope: function (newScope) {
              if (config.scope === newScope) return false;
              config.scope = newScope;
              whole = true;
              touched = [];
              return true;
            },
            collect: function () {
              if (document.designMode === 'on') return [];
              hasMainRegion = !!document.querySelector('main, article, [role="main"]');
              out = [];
              watch(document);

              var title = window === window.top && document.querySelector('title');
              if (title && title.firstChild && title.firstChild.nodeType === 3 && LETTER.test(title.textContent)) {
                text(title.firstChild); close();
              }
              var roots = whole ? [document.body || document.documentElement] : touched;
              whole = false; touched = [];
              var seen = new Set();
              for (var i = 0; i < roots.length; i++) {
                var root = roots[i];
                if (!root || !root.isConnected) continue;
                var covered = false;
                for (var p = root; p; p = p.parentNode) {
                  if (seen.has(p)) { covered = true; break; }
                }
                if (covered) continue;
                if (root.nodeType === 1 && root !== document.body && !open(root)) continue;
                seen.add(root);
                if (root.nodeType === 1 && root !== document.body && root !== document.documentElement) {
                  if (element(root) !== NodeFilter.FILTER_SKIP) { close(); continue; }
                }
                walk(root);
              }
              if (texts.size > 20000) texts.forEach(function (rec, node) { if (!node.isConnected) texts.delete(node); });
              if (deferredEls.size > 2000) deferredEls.forEach(function (el) { if (!el.isConnected) deferredEls.delete(el); });

              var list = out; out = null;
              var topCache = new Map();
              var tops = list.map(function (u) {
                var el = u.at && u.at.nodeType === 1 ? u.at : u.at && u.at.parentElement;
                if (!el) return top(el);
                var cached = topCache.get(el);
                if (cached !== undefined) return cached;
                var val = top(el);
                topCache.set(el, val);
                return val;
              });
              var order = list.map(function (u, i) { return i; }).sort(function (a, b) { return tops[a] - tops[b] || a - b; });

              // Viewport-first lazy streaming: release sent locks on deferred units
              // and re-walk their elements fresh when they approach the viewport.
              var vh = window.innerHeight || 0;
              var useLazy = config.lazy && vh > 0 && order.length > 80;
              var immediate = [];
              if (useLazy) {
                ensureObserver();
                var hi = vh * 2.2;
                for (var idx = 0; idx < order.length; idx++) {
                  var k = order[idx], item = list[k], t = tops[k];
                  var targetEl = item.block && item.block.nodeType === 1 ? item.block : (item.at && item.at.nodeType === 1 ? item.at : null);
                  if (immediate.length < 48 || (t >= -vh && t <= hi) || !targetEl || !io) {
                    immediate.push(item);
                  } else {
                    var uDeferred = units[item.id];
                    if (uDeferred) {
                      for (var d = 0; d < uDeferred.targets.length; d++) {
                        if (uDeferred.targets[d].rec) uDeferred.targets[d].rec.sent = null;
                      }
                      units[item.id] = null;
                    }
                    if (!deferredEls.has(targetEl)) {
                      deferredEls.add(targetEl);
                      io.observe(targetEl);
                    }
                  }
                }
              } else {
                for (var idx2 = 0; idx2 < order.length; idx2++) immediate.push(list[order[idx2]]);
              }
              return immediate.map(function (u) { return [u.id, u.parts, u.gaps, u.fixed]; });
            },
            markLoading: function (ids) {
              if (config.mode !== 'bilingual' || !ids || !ids.length) return;
              applying = true;
              for (var i = 0; i < ids.length; i++) {
                var u = units[ids[i]];
                if (!u || u.superseded || u.done || u.isAttr || u.isTitle || u.inlineOnly || u.loading || !u.block || !u.block.isConnected) continue;
                var root = u.block.getRootNode ? u.block.getRootNode() : document;
                ensureStyle(root);
                var dot = document.createElement('font');
                dot.className = 'search-tr-loading';
                dot.setAttribute('data-search-tr', '1');
                dot.innerHTML = '<i></i><i></i><i></i>';
                insertBilingualWrap(u, dot);
                u.loading = dot;
              }
              observer.takeRecords();
              applying = false;
            },
            apply: function (pairs) {
              applying = true;
              var n = 0;
              for (var i = 0; i < pairs.length; i++) {
                var u = units[pairs[i][0]], parts = pairs[i][1];
                if (!u || u.superseded) continue;
                if (u.loading) { u.loading.remove(); u.loading = null; }
                // Atomic freshness check across ALL non-fixed targets: if any
                // node changed while in flight, abort this unit cleanly so
                // React's updated text is never overwritten or locked out.
                var stale = false;
                for (var j = 0; j < u.targets.length; j++) {
                  var t = u.targets[j];
                  if (t.fixed) continue;
                  var cur = t.node ? t.node.nodeValue : t.el.getAttribute(t.attr);
                  if (cur !== t.rec.sent) { stale = true; break; }
                }
                if (stale) {
                  for (var j0 = 0; j0 < u.targets.length; j0++) {
                    var t0 = u.targets[j0];
                    if (t0.fixed || !t0.rec) continue;
                    var cur0 = t0.node ? t0.node.nodeValue : t0.el.getAttribute(t0.attr);
                    if (cur0 === t0.rec.sent) t0.rec.sent = null;
                  }
                  continue;
                }
                for (var j1 = 0; j1 < u.targets.length; j1++) {
                  if (!u.targets[j1].fixed && u.targets[j1].rec) u.targets[j1].rec.sent = null;
                }
                if (parts == null) {
                  for (var j2 = 0; j2 < u.targets.length; j2++) {
                    var t2 = u.targets[j2];
                    if (t2.fixed || !t2.rec) continue;
                    t2.rec.kept = t2.node ? t2.node.nodeValue : t2.el.getAttribute(t2.attr);
                  }
                  continue;
                }
                u.translated = parts;
                u.done = true;
                if (config.mode === 'bilingual' && !u.isAttr && !u.isTitle) {
                  for (var j3 = 0; j3 < u.targets.length; j3++) {
                    var t3 = u.targets[j3];
                    if (t3.fixed || !t3.rec) continue;
                    t3.rec.kept = t3.node ? t3.node.nodeValue : t3.el.getAttribute(t3.attr);
                  }
                  n += renderBilingualUnit(u, parts);
                } else {
                  n += renderReplaceUnit(u, parts);
                }
              }
              observer.takeRecords();
              applying = false;
              return n;
            },
            restore: function () {
              observer.disconnect();
              if (io) { io.disconnect(); io = null; }
              deferredEls.clear();
              clearTimeout(timer);
              var n = 0;
              for (var i = 0; i < units.length; i++) {
                var u = units[i];
                if (!u) continue;
                if (u.wrap) { u.wrap.remove(); u.wrap = null; n++; }
                if (u.loading) { u.loading.remove(); u.loading = null; }
              }
              removeStyles();
              texts.forEach(function (rec, node) {
                if (rec.ours != null && node.nodeValue === rec.ours) { node.nodeValue = rec.orig; n++; }
              });
              attrs.forEach(function (map, el) {
                for (var a in map) {
                  var rec = map[a];
                  if (rec.ours != null && el.getAttribute(a) === rec.ours) { el.setAttribute(a, rec.orig); n++; }
                }
              });
              delete window.__searchTr;
              return n;
            }
          };
        })();
        """#.replacingOccurrences(of: "__CSS_JSON__", with: cssJSON)
    }()

    /// Lightweight always-injected script for frame announcement + passive
    /// Immersive Translate interactive features (Hover-to-Translate, Input Box
    /// Triple-Space Translation, Selection Popup, Video Bilingual Subtitles).
    /// Zero DOM nodes are created until the user explicitly triggers an action.
    static let announce: String = {
        let cssJSON = (try? JSONSerialization.data(withJSONObject: [bilingualCSS]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return #"""
        (function () {
          if (window !== window.top) {
            try { webkit.messageHandlers.officeTranslate.postMessage({ frame: 1 }); } catch (e) {}
          }
          if (window.__searchTrInteractive) return;
          var CSS_TEXT = (__CSS_JSON__)[0];
          // Per-document token prevents stale async responses from an earlier
          // navigation from colliding with reqSeq=1 on a new page.
          var DOC_TOKEN = Math.random().toString(36).slice(2) + '_' + Date.now().toString(36);
          var cfg = {
            hoverTrigger: 'option',
            style: 'border',
            inputEnabled: true,
            selectionButton: false,
            subtitlesEnabled: true
          };
          var reqSeq = 1;
          var latestSubSeq = 0;
          var pendingHover = new Map();
          var pendingInput = new Map();
          var pendingSub = new Map();
          var subCache = new Map();
          var lastHoverBlock = null;
          var hoverTimer = 0;
          var modDownOnly = false;
          var spaceTimes = [];
          var lastInputOrig = new WeakMap();
          var popupHost = null, popupShadow = null, popupReqId = 0, popupSelInfo = null;
          var selBtnHost = null;
          var subObserver = null, subObservedHost = null, subDebounce = 0, lastSubText = '';
          var mediaWatcher = null, mediaWatchTimer = 0;

          function post(m) {
            try {
              m.token = DOC_TOKEN;
              webkit.messageHandlers.officeTranslate.postMessage(m);
            } catch (e) {}
          }

          function isHTMLDoc() {
            return !!(document.body && document.documentElement && document.documentElement instanceof HTMLElement);
          }

          function ensureHoverStyle() {
            if (!isHTMLDoc()) return;
            if (!document.getElementById('__search_tr_style')) {
              var st = document.createElement('style');
              st.id = '__search_tr_style';
              st.setAttribute('data-search-tr', '1');
              st.textContent = CSS_TEXT;
              (document.head || document.documentElement).appendChild(st);
            }
            document.documentElement.setAttribute('data-search-tr-style', cfg.style);
          }

          function readableBlock(el) {
            var BLOCK = { P:1, H1:1, H2:1, H3:1, H4:1, H5:1, H6:1, LI:1, BLOCKQUOTE:1, DD:1, DT:1, FIGCAPTION:1, TD:1, TH:1, SUMMARY:1 };
            var SKIP = { SCRIPT:1, STYLE:1, TEXTAREA:1, INPUT:1, SELECT:1, CODE:1, PRE:1, SVG:1, CANVAS:1, VIDEO:1, AUDIO:1 };
            var cur = el && el.nodeType === 3 ? el.parentElement : el;
            while (cur && cur !== document.body && cur !== document.documentElement) {
              if (SKIP[cur.tagName]) return null;
              if (cur.getAttribute && (cur.getAttribute('data-search-tr') === '1' || cur.isContentEditable)) return null;
              if (BLOCK[cur.tagName]) return cur;
              if (cur.tagName === 'DIV' || cur.tagName === 'ARTICLE' || cur.tagName === 'SECTION') {
                var hasDirectText = false;
                for (var i = 0; i < cur.childNodes.length; i++) {
                  var c = cur.childNodes[i];
                  if (c.nodeType === 3 && /\p{L}/u.test(c.nodeValue || '')) { hasDirectText = true; break; }
                }
                if (hasDirectText) return cur;
              }
              cur = cur.parentElement;
            }
            return null;
          }

          function extractBlockText(block) {
            var clone = block.cloneNode(true);
            var injected = clone.querySelectorAll('[data-search-tr="1"]');
            for (var i = 0; i < injected.length; i++) injected[i].remove();
            return (clone.textContent || '').replace(/\s+/g, ' ').trim();
          }

          function triggerHoverBlock(block) {
            if (!isHTMLDoc() || !block || !block.isConnected) return;
            var existing = block.querySelector(':scope > font.search-tr-hover-wrap');
            if (existing) { existing.remove(); return; }
            var text = extractBlockText(block);
            if (!text || text.length < 3 || !/\p{L}/u.test(text)) return;
            ensureHoverStyle();
            var id = reqSeq++;
            var loading = document.createElement('font');
            loading.className = 'search-tr-loading search-tr-hover-wrap';
            loading.setAttribute('data-search-tr', '1');
            loading.innerHTML = '<i></i><i></i><i></i>';
            block.appendChild(loading);
            pendingHover.set(id, { block: block, loading: loading });
            post({ hover: 1, reqId: id, text: text.slice(0, 3000), langHint: document.documentElement.lang || '' });
          }

          function matchModifier(e, name) {
            if (name === 'option') return e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey;
            if (name === 'control') return e.ctrlKey && !e.altKey && !e.metaKey && !e.shiftKey;
            if (name === 'shift') return e.shiftKey && !e.altKey && !e.ctrlKey && !e.metaKey;
            if (name === 'command') return e.metaKey && !e.altKey && !e.ctrlKey && !e.shiftKey;
            return false;
          }
          function isModifierKey(key, name) {
            return (name === 'option' && key === 'Alt')
                || (name === 'control' && key === 'Control')
                || (name === 'shift' && key === 'Shift')
                || (name === 'command' && key === 'Meta');
          }

          document.addEventListener('mousemove', function (e) {
            var blk = readableBlock(e.target);
            lastHoverBlock = blk;
            if (cfg.hoverTrigger === 'off' || !blk) return;
            if (matchModifier(e, cfg.hoverTrigger)) {
              clearTimeout(hoverTimer);
              hoverTimer = setTimeout(function () {
                if (lastHoverBlock === blk) triggerHoverBlock(blk);
              }, 160);
            }
          }, { passive: true });

          // Prevent false Option/Shift/Command keyup triggers after click/scroll/window switch.
          function clearModifierTap() {
            modDownOnly = false;
            document.removeEventListener('wheel', clearModifierTap);
          }
          window.addEventListener('blur', clearModifierTap);
          document.addEventListener('visibilitychange', clearModifierTap);

          document.addEventListener('keydown', function (e) {
            if (cfg.hoverTrigger !== 'off') {
              if (isModifierKey(e.key, cfg.hoverTrigger) && !e.repeat) {
                modDownOnly = true;
                document.addEventListener('wheel', clearModifierTap, { passive: true });
              } else {
                clearModifierTap();
              }
            }
            if (e.key === 'Escape') {
              if (popupHost) { hidePopup(); return; }
              var act = document.activeElement;
              if (act && lastInputOrig.has(act)) {
                var saved = lastInputOrig.get(act);
                lastInputOrig.delete(act);
                setEditableValue(act, saved);
              }
              return;
            }
            // Input Box Triple-Space Translation (ignore held-key repeats & mid-text caret).
            if (!cfg.inputEnabled) return;
            if (e.repeat || e.key !== ' ' || e.metaKey || e.ctrlKey || e.altKey || e.isComposing) {
              if (e.key !== 'Shift') spaceTimes = [];
              return;
            }
            var el = document.activeElement;
            if (!isTranslatableInput(el)) { spaceTimes = []; return; }
            if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
              try {
                if (el.selectionStart !== el.selectionEnd || el.selectionEnd !== el.value.length) {
                  spaceTimes = [];
                  return;
                }
              } catch (err) {}
            }
            var now = Date.now();
            spaceTimes = spaceTimes.filter(function (ts) { return now - ts < 650; });
            spaceTimes.push(now);
            if (spaceTimes.length >= 3) {
              spaceTimes = [];
              var raw = readEditableValue(el);
              var cleaned = raw.replace(/ {1,2}$/, '');
              var sendText = cleaned.trim();
              if (sendText.length >= 2 && /\p{L}/u.test(sendText)) {
                e.preventDefault();
                lastInputOrig.set(el, cleaned);
                var id = reqSeq++;
                var prevOutline = el.style.outline || '';
                pendingInput.set(id, { el: el, rawAtSend: raw, prevOutline: prevOutline });
                el.style.outline = '1.5px dashed rgba(59, 130, 246, 0.55)';
                post({ input: 1, reqId: id, text: sendText.slice(0, 3000), pageLang: document.documentElement.lang || '' });
              }
            }
          }, true);

          document.addEventListener('keyup', function (e) {
            if (cfg.hoverTrigger !== 'off' && modDownOnly && isModifierKey(e.key, cfg.hoverTrigger)) {
              clearModifierTap();
              var act = document.activeElement;
              if (!isTranslatableInput(act) && lastHoverBlock) {
                triggerHoverBlock(lastHoverBlock);
              }
            } else {
              clearModifierTap();
            }
          }, true);

          function isTranslatableInput(el) {
            if (!el || el.nodeType !== 1) return false;
            if (el.tagName === 'TEXTAREA') return !el.readOnly && !el.disabled;
            if (el.tagName === 'INPUT') {
              var t = (el.type || 'text').toLowerCase();
              return (t === 'text' || t === 'search') && !el.readOnly && !el.disabled;
            }
            return !!el.isContentEditable;
          }

          function readEditableValue(el) {
            if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') return el.value || '';
            return el.innerText || el.textContent || '';
          }

          function setEditableValue(el, text) {
            if (!el || !el.isConnected) return;
            if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
              var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
              var desc = Object.getOwnPropertyDescriptor(proto, 'value');
              if (desc && desc.set) desc.set.call(el, text); else el.value = text;
              try { el.dispatchEvent(new InputEvent('input', { bubbles: true, data: text, inputType: 'insertReplacementText' })); }
              catch (e) { el.dispatchEvent(new Event('input', { bubbles: true })); }
              el.dispatchEvent(new Event('change', { bubbles: true }));
            } else if (el.isContentEditable) {
              el.focus();
              var sel = window.getSelection();
              var range = document.createRange();
              range.selectNodeContents(el);
              sel.removeAllRanges();
              sel.addRange(range);
              if (!document.execCommand('insertText', false, text)) {
                el.textContent = text;
              }
            }
          }

          // --- Selection Popup (Closed Shadow DOM) ---

          function readSelectionInfo() {
            var el = document.activeElement;
            if (el && el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') return null;
            if (el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {
              try {
                var s = el.selectionStart, e = el.selectionEnd;
                if (typeof s === 'number' && typeof e === 'number' && e > s) {
                  var txt = el.value.slice(s, e).trim();
                  if (txt) return { text: txt, rect: el.getBoundingClientRect(), editable: !el.readOnly && !el.disabled, el: el, start: s, end: e, range: null };
                }
              } catch (err) {}
            }
            var sel = window.getSelection();
            if (!sel || sel.rangeCount === 0) return null;
            var txt2 = sel.toString().trim();
            if (!txt2) return null;
            var origRange = sel.getRangeAt(0);
            var r = origRange.getBoundingClientRect();
            var anchorEl = sel.anchorNode && sel.anchorNode.nodeType === 1 ? sel.anchorNode : (sel.anchorNode && sel.anchorNode.parentElement);
            var editable = !!(anchorEl && anchorEl.isContentEditable);
            return { text: txt2, rect: r, editable: editable, el: anchorEl, range: editable ? origRange.cloneRange() : null };
          }

          function hideSelButton() {
            if (selBtnHost) { selBtnHost.remove(); selBtnHost = null; }
          }

          function showSelButton(info) {
            hideSelButton();
            if (!isHTMLDoc() || !cfg.selectionButton || !info || info.text.length < 2 || info.text.length > 1500) return;
            var host = document.createElement('div');
            host.setAttribute('data-search-tr', '1');
            host.style.cssText = 'position:fixed;z-index:2147483646;pointer-events:auto;';
            var left = Math.min(Math.max(8, info.rect.right + 6), window.innerWidth - 40);
            var top = Math.min(Math.max(8, info.rect.bottom + 6), window.innerHeight - 36);
            host.style.left = left + 'px';
            host.style.top = top + 'px';
            var sh = host.attachShadow({ mode: 'closed' });
            sh.innerHTML = '<style>button{all:unset;cursor:pointer;display:flex;align-items:center;justify-content:center;width:26px;height:26px;border-radius:8px;background:#ffffff;color:#171717;border:1px solid rgba(0,0,0,0.12);box-shadow:0 4px 12px rgba(0,0,0,0.12);font:600 12px -apple-system,BlinkMacSystemFont,sans-serif;transition:transform 0.12s;}button:hover{transform:scale(1.06);}@media(prefers-color-scheme:dark){button{background:#242424;color:#ededed;border-color:rgba(255,255,255,0.14);}}</style><button title="Translate">译</button>';
            sh.querySelector('button').addEventListener('mousedown', function (ev) {
              ev.preventDefault(); ev.stopPropagation();
              hideSelButton();
              openSelectionPopup(info);
            });
            document.documentElement.appendChild(host);
            selBtnHost = host;
          }

          function hidePopup() {
            if (popupHost) { popupHost.remove(); popupHost = null; popupShadow = null; popupSelInfo = null; }
          }

          function openSelectionPopup(info) {
            hideSelButton();
            hidePopup();
            if (!isHTMLDoc() || !info || !info.text) return;
            popupSelInfo = info;
            var id = reqSeq++;
            popupReqId = id;
            var host = document.createElement('div');
            host.id = '__search_tr_popup_host';
            host.setAttribute('data-search-tr', '1');
            var w = Math.min(360, Math.max(240, window.innerWidth - 24));
            var left = Math.min(Math.max(12, info.rect.left), window.innerWidth - w - 12);
            var top = info.rect.bottom + 10;
            if (top + 180 > window.innerHeight && info.rect.top > 180) top = Math.max(12, info.rect.top - 160);
            host.style.cssText = 'position:fixed;z-index:2147483647;left:' + left + 'px;top:' + top + 'px;width:' + w + 'px;pointer-events:auto;';
            var sh = host.attachShadow({ mode: 'closed' });
            sh.innerHTML = '<style>'
              + ':host{all:initial;}'
              + '.card{font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;background:#fff;color:#171717;border:1px solid rgba(0,0,0,0.11);border-radius:12px;box-shadow:0 12px 32px rgba(0,0,0,0.16);overflow:hidden;font-size:13px;line-height:1.55;}'
              + '.hd{display:flex;align-items:center;justify-content:space-between;padding:8px 12px;border-bottom:1px solid rgba(0,0,0,0.07);font-size:11px;color:#737373;}'
              + '.acts{display:flex;gap:6px;align-items:center;}'
              + 'button{all:unset;cursor:pointer;padding:2px 7px;border-radius:6px;font-size:11px;color:#525252;}'
              + 'button:hover{background:rgba(0,0,0,0.06);color:#171717;}'
              + '.bd{padding:11px 13px;max-height:260px;overflow:auto;white-space:pre-wrap;word-break:break-word;user-select:text;}'
              + '.orig{padding:8px 13px;border-top:1px solid rgba(0,0,0,0.06);font-size:11.5px;color:#737373;max-height:72px;overflow:auto;white-space:pre-wrap;}'
              + '.muted{color:#8a8a8a;}'
              + '@media(prefers-color-scheme:dark){.card{background:#1c1c1e;color:#ededed;border-color:rgba(255,255,255,0.13);box-shadow:0 12px 32px rgba(0,0,0,0.45);}.hd{border-color:rgba(255,255,255,0.09);color:#9a9a9e;}button{color:#b0b0b5;}button:hover{background:rgba(255,255,255,0.1);color:#fff;}.orig{border-color:rgba(255,255,255,0.08);color:#8e8e93;}}'
              + '</style>'
              + '<div class="card"><div class="hd"><span class="lang">Translating…</span><div class="acts">'
              + (info.editable ? '<button class="rep" style="display:none">Replace</button>' : '')
              + '<button class="cpy" style="display:none">Copy</button><button class="cls">✕</button></div></div>'
              + '<div class="bd"><span class="muted">…</span></div>'
              + '<div class="orig"></div></div>';
            sh.querySelector('.orig').textContent = info.text.length > 260 ? info.text.slice(0, 260) + '…' : info.text;
            sh.querySelector('.cls').addEventListener('click', hidePopup);
            document.documentElement.appendChild(host);
            popupHost = host;
            popupShadow = sh;
            post({ selection: 1, reqId: id, text: info.text.slice(0, 4000), langHint: document.documentElement.lang || '' });
          }

          document.addEventListener('mouseup', function (e) {
            if (popupHost && e.target === popupHost) return;
            if (selBtnHost && e.target === selBtnHost) return;
            setTimeout(function () {
              var info = readSelectionInfo();
              if (info && cfg.selectionButton) showSelButton(info);
              else hideSelButton();
            }, 20);
          }, { passive: true });

          document.addEventListener('mousedown', function (e) {
            clearModifierTap();
            if (popupHost && e.target !== popupHost) hidePopup();
            if (selBtnHost && e.target !== selBtnHost) hideSelButton();
          }, true);

          window.addEventListener('scroll', function () {
            if (selBtnHost) hideSelButton();
          }, { passive: true });

          // --- Video Bilingual Subtitles (YouTube SPA + HTML5 TextTrack) ---

          function renderYouTubeSubtitle(container, translated) {
            if (!container || !container.isConnected) return;
            var el = container.querySelector('.search-tr-sub');
            if (!translated) { if (el) el.remove(); return; }
            if (!el) {
              el = document.createElement('div');
              el.className = 'search-tr-sub';
              el.setAttribute('data-search-tr', '1');
              el.setAttribute('translate', 'no');
              el.style.cssText = 'display:block;margin-top:4px;padding:2px 8px;border-radius:4px;background:rgba(8,8,8,0.78);color:#fff;font-size:0.92em;line-height:1.35;text-align:center;font-family:-apple-system,BlinkMacSystemFont,sans-serif;pointer-events:none;';
              container.appendChild(el);
            }
            el.textContent = translated;
          }

          function scanYouTubeCaptions() {
            if (!cfg.subtitlesEnabled) return;
            var win = document.querySelector('.ytp-caption-window-container .caption-window');
            if (!win) {
              lastSubText = '';
              clearTimeout(subDebounce);
              return;
            }
            var segs = win.querySelectorAll('.ytp-caption-segment');
            if (!segs.length) {
              // Speech pause: clear previous translated line immediately.
              lastSubText = '';
              clearTimeout(subDebounce);
              renderYouTubeSubtitle(win, '');
              return;
            }
            var parts = [];
            for (var i = 0; i < segs.length; i++) {
              var t = (segs[i].textContent || '').trim();
              if (t) parts.push(t);
            }
            var joined = parts.join(' ').trim();
            if (!joined) {
              lastSubText = '';
              clearTimeout(subDebounce);
              renderYouTubeSubtitle(win, '');
              return;
            }
            if (joined === lastSubText) return;
            lastSubText = joined;
            if (subCache.has(joined)) {
              latestSubSeq = ++reqSeq;
              renderYouTubeSubtitle(win, subCache.get(joined));
              return;
            }
            clearTimeout(subDebounce);
            subDebounce = setTimeout(function () {
              var id = ++reqSeq;
              latestSubSeq = id;
              pendingSub.set(id, { type: 'yt', container: win, orig: joined });
              post({ subtitle: 1, reqId: id, text: joined.slice(0, 600), langHint: document.documentElement.lang || '' });
            }, 110);
          }

          function attachTrackListener(track, videoEl) {
            if (!track || track.__searchTrHooked) return;
            track.__searchTrHooked = true;
            track.addEventListener('cuechange', function () {
              if (!cfg.subtitlesEnabled || track.mode !== 'showing') return;
              var cues = track.activeCues;
              if (!cues || !cues.length) {
                var ov = videoEl.parentElement && videoEl.parentElement.querySelector(':scope > .search-tr-sub');
                if (ov) ov.remove();
                return;
              }
              var lines = [];
              for (var c = 0; c < cues.length; c++) if (cues[c].text) lines.push(cues[c].text.replace(/<[^>]+>/g, '').trim());
              var joined = lines.join(' ').trim();
              if (!joined) {
                renderHTML5Subtitle(videoEl, '');
                return;
              }
              if (subCache.has(joined)) {
                latestSubSeq = ++reqSeq;
                renderHTML5Subtitle(videoEl, subCache.get(joined));
                return;
              }
              var id = ++reqSeq;
              latestSubSeq = id;
              pendingSub.set(id, { type: 'html5', video: videoEl, orig: joined });
              post({ subtitle: 1, reqId: id, text: joined.slice(0, 600), langHint: track.language || document.documentElement.lang || '' });
            });
          }

          function hookVideoSubtitles() {
            if (!cfg.subtitlesEnabled) {
              if (subObserver) { subObserver.disconnect(); subObserver = null; subObservedHost = null; }
              if (mediaWatcher) { mediaWatcher.disconnect(); mediaWatcher = null; }
              clearTimeout(subDebounce);
              lastSubText = '';
              var old = document.querySelectorAll('.search-tr-sub');
              for (var i = 0; i < old.length; i++) old[i].remove();
              return;
            }
            var ytHost = document.querySelector('.ytp-caption-window-container');
            if (subObserver && (!subObservedHost || !subObservedHost.isConnected || subObservedHost !== ytHost)) {
              subObserver.disconnect();
              subObserver = null;
              subObservedHost = null;
              lastSubText = '';
            }
            if (ytHost && !subObserver) {
              subObservedHost = ytHost;
              subObserver = new MutationObserver(scanYouTubeCaptions);
              subObserver.observe(ytHost, { childList: true, subtree: true, characterData: true });
              scanYouTubeCaptions();
            }
            var videos = document.querySelectorAll('video');
            for (var v = 0; v < videos.length; v++) {
              var vid = videos[v];
              var tracks = vid.textTracks;
              if (!tracks) continue;
              for (var ti = 0; ti < tracks.length; ti++) attachTrackListener(tracks[ti], vid);
              if (!vid.__searchTrSubHooked) {
                vid.__searchTrSubHooked = true;
                tracks.addEventListener('addtrack', function (ev) {
                  if (ev && ev.track) attachTrackListener(ev.track, vid);
                });
              }
            }
            // Watch for lazily mounted players / YouTube SPA navigation.
            if (!mediaWatcher && document.body && typeof MutationObserver !== 'undefined') {
              mediaWatcher = new MutationObserver(function () {
                if (mediaWatchTimer) return;
                mediaWatchTimer = setTimeout(function () {
                  mediaWatchTimer = 0;
                  if (cfg.subtitlesEnabled) hookVideoSubtitles();
                }, 600);
              });
              mediaWatcher.observe(document.body, { childList: true, subtree: true });
            }
          }

          function renderHTML5Subtitle(videoEl, translated) {
            var parent = videoEl && videoEl.parentElement;
            if (!parent) return;
            var ov = parent.querySelector(':scope > .search-tr-sub');
            if (!translated) { if (ov) ov.remove(); return; }
            if (!ov) {
              if (getComputedStyle(parent).position === 'static') parent.style.position = 'relative';
              ov = document.createElement('div');
              ov.className = 'search-tr-sub';
              ov.setAttribute('data-search-tr', '1');
              ov.setAttribute('translate', 'no');
              ov.style.cssText = 'position:absolute;left:50%;bottom:12%;transform:translateX(-50%);max-width:86%;padding:4px 10px;border-radius:6px;background:rgba(10,10,10,0.8);color:#fff;font:500 15px/1.4 -apple-system,BlinkMacSystemFont,sans-serif;text-align:center;pointer-events:none;z-index:2147483640;';
              parent.appendChild(ov);
            }
            ov.textContent = translated;
          }

          if (window === window.top) {
            window.addEventListener('yt-navigate-finish', function () { setTimeout(hookVideoSubtitles, 400); });
            window.addEventListener('yt-page-data-updated', function () { setTimeout(hookVideoSubtitles, 400); });
            window.addEventListener('popstate', function () { setTimeout(hookVideoSubtitles, 400); });
            setTimeout(hookVideoSubtitles, 1200);
          }

          window.__searchTrInteractive = {
            token: DOC_TOKEN,
            configure: function (opts) {
              if (!opts) return;
              if (opts.hoverTrigger) cfg.hoverTrigger = opts.hoverTrigger;
              if (opts.style) {
                cfg.style = opts.style;
                if (document.getElementById('__search_tr_style')) {
                  document.documentElement.setAttribute('data-search-tr-style', cfg.style);
                }
              }
              if (opts.inputEnabled != null) cfg.inputEnabled = !!opts.inputEnabled;
              if (opts.selectionButton != null) {
                cfg.selectionButton = !!opts.selectionButton;
                if (!cfg.selectionButton) hideSelButton();
              }
              if (opts.subtitlesEnabled != null) {
                cfg.subtitlesEnabled = !!opts.subtitlesEnabled;
                hookVideoSubtitles();
              }
            },
            translateSelection: function () {
              var info = readSelectionInfo();
              if (!info) return false;
              openSelectionPopup(info);
              return true;
            },
            applyHover: function (reqId, translated, errorMsg, token) {
              if (token && token !== DOC_TOKEN) return;
              var rec = pendingHover.get(reqId);
              if (!rec) return;
              pendingHover.delete(reqId);
              if (rec.loading) rec.loading.remove();
              if (!rec.block || !rec.block.isConnected || !translated || errorMsg) return;
              ensureHoverStyle();
              var wrap = document.createElement('font');
              wrap.className = 'search-tr-wrap search-tr-block search-tr-hover-wrap';
              wrap.setAttribute('data-search-tr', '1');
              wrap.setAttribute('translate', 'no');
              wrap.setAttribute('dir', 'auto');
              var inner = document.createElement('font');
              inner.className = 'search-tr-inner';
              inner.textContent = translated;
              wrap.appendChild(inner);
              rec.block.appendChild(wrap);
            },
            applyInput: function (reqId, translated, errorMsg, token) {
              if (token && token !== DOC_TOKEN) return;
              var rec = pendingInput.get(reqId);
              if (!rec) return;
              pendingInput.delete(reqId);
              if (rec.el) rec.el.style.outline = rec.prevOutline || '';
              if (!rec.el || !rec.el.isConnected || !translated || errorMsg) return;
              // Abort if the user kept typing while the translation was in flight.
              if (readEditableValue(rec.el) !== rec.rawAtSend) return;
              setEditableValue(rec.el, translated);
            },
            applySelection: function (reqId, translated, label, errorMsg, token) {
              if (token && token !== DOC_TOKEN) return;
              if (!popupShadow || popupReqId !== reqId) return;
              var langEl = popupShadow.querySelector('.lang');
              var bodyEl = popupShadow.querySelector('.bd');
              var cpyBtn = popupShadow.querySelector('.cpy');
              var repBtn = popupShadow.querySelector('.rep');
              if (langEl && label) langEl.textContent = label;
              if (errorMsg) {
                bodyEl.textContent = errorMsg;
                return;
              }
              bodyEl.textContent = translated || '';
              if (cpyBtn && translated) {
                cpyBtn.style.display = 'inline-block';
                cpyBtn.onclick = function () {
                  // Route copy through native Swift NSPasteboard so it works on HTTP/HTTPS/iframes.
                  post({ copy: 1, text: translated });
                  cpyBtn.textContent = '✓';
                  setTimeout(function () { cpyBtn.textContent = 'Copy'; }, 1200);
                };
              }
              if (repBtn && translated && popupSelInfo && popupSelInfo.editable && popupSelInfo.el) {
                repBtn.style.display = 'inline-block';
                repBtn.onclick = function () {
                  var info = popupSelInfo;
                  if (info.el.tagName === 'INPUT' || info.el.tagName === 'TEXTAREA') {
                    var before = info.el.value.slice(0, info.start);
                    var after = info.el.value.slice(info.end);
                    setEditableValue(info.el, before + translated + after);
                  } else if (info.el.isContentEditable) {
                    info.el.focus();
                    if (info.range) {
                      var sel = window.getSelection();
                      sel.removeAllRanges();
                      sel.addRange(info.range);
                    }
                    document.execCommand('insertText', false, translated);
                  }
                  hidePopup();
                };
              }
            },
            applySubtitle: function (reqId, translated, token) {
              if (token && token !== DOC_TOKEN) return;
              var rec = pendingSub.get(reqId);
              if (!rec) return;
              pendingSub.delete(reqId);
              if (!translated) return;
              if (subCache.size > 400) subCache.clear();
              subCache.set(rec.orig, translated);
              // Drop out-of-order late replies from superseded cues.
              if (reqId < latestSubSeq) return;
              if (rec.type === 'yt') renderYouTubeSubtitle(rec.container, translated);
              else if (rec.type === 'html5') renderHTML5Subtitle(rec.video, translated);
            },
            triggerHoverForTest: function (selector) {
              var el = document.querySelector(selector);
              if (!el) return false;
              triggerHoverBlock(el);
              return true;
            },
            triggerInputForTest: function (selector) {
              var el = document.querySelector(selector);
              if (!el || !isTranslatableInput(el)) return false;
              var raw = readEditableValue(el);
              var cleaned = raw.trim();
              if (!cleaned) return false;
              lastInputOrig.set(el, cleaned);
              var id = reqSeq++;
              pendingInput.set(id, { el: el, rawAtSend: raw, prevOutline: el.style.outline || '' });
              post({ input: 1, reqId: id, text: cleaned, pageLang: document.documentElement.lang || '' });
              return true;
            }
          };
        })();
        """#.replacingOccurrences(of: "__CSS_JSON__", with: cssJSON)
    }()
}
