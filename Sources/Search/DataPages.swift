import Foundation

/// A feed, a sitemap or any other XML file opened on its own was a blob of
/// run-together text: WebKit drew the document's words and nothing else.
/// Safari and Chrome draw it as a tree instead, with the same line about it
/// having no style of its own, and so does Search now: tags, attributes and
/// text, each element with children folded open or shut by its triangle.
/// Only a document that is XML and nothing else: XHTML, SVG and MathML are
/// pages and pictures, and a file that names a stylesheet for itself
/// (`<?xml-stylesheet?>`, as a styled feed does) is drawn the way it asked.
///
/// JSON opened on its own, which WebKit shows as one long line in a `<pre>`,
/// still opens as that text, as sent, but with a "Pretty-print" box at the
/// top, as in Chrome: ticked, it is set out the same way as XML, indented,
/// coloured, each object and array folding, and its web addresses links.
/// Text that doesn't parse, or is too large to be worth parsing, is left as
/// WebKit drew it.
///
/// No setting, as in the browsers it follows. Run in Search's world at the
/// end of the main frame's document: by then the whole file has been read.
/// Nothing from the file reaches the page as markup: every name and value is
/// set as text, and only web addresses become links.
enum DataPages {
    static let script = #"""
    (() => {
      try {
        const d = document;
        const type = (d.contentType || "").toLowerCase();
        const XHTML = "http://www.w3.org/1999/xhtml";
        const el = (tag, cls, text) => {
          const e = d.createElementNS(XHTML, tag);
          if (cls) e.className = cls;
          if (text != null) e.textContent = text;
          return e;
        };
        const style = (css) => {
          const sheet = new CSSStyleSheet();
          sheet.replaceSync(css);
          d.adoptedStyleSheets = [...d.adoptedStyleSheets, sheet];
        };
        const web = (s) => /^https?:\/\/[^\s]+$/i.test(s);
        // The triangle, and what folding hides: shared by both views.
        const common = `
          :root { color-scheme: light dark; }
          html, body { margin: 0; background: Canvas; color: CanvasText; }
          .dp { font: 13px/1.5 ui-monospace, SFMono-Regular, Menlo, monospace; padding: 8px 16px 24px; }
          .dp .kids { margin-left: 1.4em; }
          .dp .line { white-space: pre-wrap; overflow-wrap: anywhere; }
          .dp .fold { cursor: default; display: inline-block; width: 1.1em; margin-left: -1.1em;
                      color: #888; user-select: none; text-align: center; }
          .dp .fold::before { content: "\\25BC"; font-size: 0.7em; }
          .dp .shut > .line > .fold::before { content: "\\25B6"; }
          .dp .shut > .kids, .dp .shut > .end { display: none; }
          .dp .more { display: none; color: #888; }
          .dp .shut > .line .more { display: inline; }
          .dp a { color: inherit; }
          .dp .truncated { margin-top: 8px; color: #888; font-style: italic; }
        `;
        const esc = (s) => String(s)
          .replace(/&/g, "&amp;")
          .replace(/</g, "&lt;")
          .replace(/>/g, "&gt;")
          .replace(/"/g, "&quot;")
          .replace(/'/g, "&#39;");
        const wireFold = (container) => {
          container.addEventListener("click", (e) => {
            const f = e.target && e.target.closest ? e.target.closest(".fold") : null;
            if (!f) return;
            const box = f.closest(".box");
            if (!box) return;
            // ⌥-click folds or opens everything inside, as in Safari's.
            const shut = !box.classList.contains("shut");
            box.classList.toggle("shut", shut);
            if (e.altKey) box.querySelectorAll(".box").forEach((b) => b.classList.toggle("shut", shut));
          });
        };

        // A tree this large would hang the page: drawing stops there, and
        // says so at the end, as Safari's does.
        const LIMIT = 200000;
        const truncatedHTML = () => '<div class="line truncated">Truncated: only the first ' + LIMIT.toLocaleString("en-US") + ' nodes are shown.</div>';

        const root = d.documentElement;
        const xml = root && root.namespaceURI !== XHTML
          && root.namespaceURI !== "http://www.w3.org/2000/svg"
          && root.namespaceURI !== "http://www.w3.org/1998/Math/MathML"
          && /(^|[\/+])xml$/.test(type);
        if (xml) {
          for (const n of d.childNodes) {
            if (n.nodeType === Node.PROCESSING_INSTRUCTION_NODE && n.target === "xml-stylesheet") return;
          }
          let count = 0;
          const out = [];
          const pushOpen = (e, closed) => {
            out.push('<span class="punct">&lt;</span><span class="tag">', esc(e.nodeName), '</span>');
            const attrs = e.attributes;
            for (let i = 0; i < attrs.length; i++) {
              const a = attrs[i];
              out.push(' <span class="attr">', esc(a.name), '</span><span class="punct">=&quot;</span><span class="value">',
                       esc(a.value), '</span><span class="punct">&quot;</span>');
            }
            out.push('<span class="punct">', closed ? '/&gt;' : '&gt;', '</span>');
          };
          const pushClose = (e) => {
            out.push('<span class="punct">&lt;/</span><span class="tag">', esc(e.nodeName), '</span><span class="punct">&gt;</span>');
          };
          const draw = (n) => {
            if (++count > LIMIT) return;
            switch (n.nodeType) {
              case Node.ELEMENT_NODE: {
                const rawKids = n.childNodes;
                const kids = [];
                for (let i = 0; i < rawKids.length; i++) {
                  const c = rawKids[i];
                  if (!(c.nodeType === Node.TEXT_NODE && !c.data.trim())) kids.push(c);
                }
                out.push('<div class="box"><div class="line">');
                if (!kids.length) {
                  pushOpen(n, true);
                  out.push('</div></div>');
                  return;
                }
                if (kids.length === 1 && kids[0].nodeType === Node.TEXT_NODE && !kids[0].data.trim().includes("\n")) {
                  pushOpen(n, false);
                  out.push('<span class="text">', esc(kids[0].data.trim()), '</span>');
                  pushClose(n);
                  out.push('</div></div>');
                  return;
                }
                out.push('<span class="fold"></span>');
                pushOpen(n, false);
                out.push('<span class="more">…</span><span class="more">');
                pushClose(n);
                out.push('</span></div><div class="kids">');
                for (let i = 0; i < kids.length; i++) {
                  draw(kids[i]);
                  if (count > LIMIT) break;
                }
                out.push('</div><div class="line end">');
                pushClose(n);
                out.push('</div></div>');
                return;
              }
              case Node.TEXT_NODE:
                out.push('<div class="line text">', esc(n.data.trim()), '</div>');
                return;
              case Node.CDATA_SECTION_NODE:
                out.push('<div class="line cdata">&lt;![CDATA[ ', esc(n.data.trim()), ' ]]&gt;</div>');
                return;
              case Node.COMMENT_NODE:
                out.push('<div class="line comment">&lt;!-- ', esc(n.data.trim()), ' --&gt;</div>');
                return;
              case Node.PROCESSING_INSTRUCTION_NODE:
                out.push('<div class="line pi">&lt;?', esc(n.target), ' ', esc(n.data), '?&gt;</div>');
                return;
              default:
                return;
            }
          };
          for (const n of d.childNodes) {
            if (n.nodeType === Node.DOCUMENT_TYPE_NODE) continue;
            draw(n);
            if (count > LIMIT) break;
          }
          if (count > LIMIT) out.push(truncatedHTML());
          const html = el("html");
          const body = el("body");
          const note = el("div", "note", "This XML file does not appear to have any style information associated with it. The document tree is shown below.");
          const tree = el("div", "dp");
          tree.innerHTML = out.join("");
          wireFold(tree);
          body.append(note, tree);
          html.append(el("head"), body);
          d.replaceChild(html, root);
          style(common + `
            .note { font: 13px -apple-system, system-ui, sans-serif; padding: 10px 16px;
                    border-bottom: 1px solid color-mix(in srgb, CanvasText 20%, transparent); }
            .tag { color: #881280; } .attr { color: #994500; } .value { color: #1a1aa6; }
            .comment { color: #236e25; } .pi, .punct { color: #881280; } .cdata { color: #555; }
            @media (prefers-color-scheme: dark) {
              .tag, .pi, .punct { color: #5db0d7; } .attr { color: #9bbbdc; } .value { color: #f29766; }
              .comment { color: #6a9955; } .cdata { color: #aaa; }
            }
          `);
          return;
        }

        if (!/^(application\/([\w.+-]+\+)?json|text\/json)$/.test(type)) return;
        const pre = d.body && d.body.children.length === 1 && d.body.firstElementChild;
        if (!pre || pre.localName !== "pre") return;
        const text = pre.textContent;
        if (!text || text.length > 20 * 1024 * 1024) return;
        // On load only a plain parse, to know the box is worth showing; the
        // tree is drawn the first time the box is ticked.
        let value;
        try { value = JSON.parse(text); } catch (_) { return; }
        if (value === null || typeof value !== "object") return;
        // A number too long for a double keeps the digits it was sent with,
        // where WebKit can say what they were. Only when the text has such a
        // number, so a plain file isn't parsed through a function per value.
        const NUM = Symbol();
        const exact = () => {
          if (!/\d{16}/.test(text)) return value;
          try {
            return JSON.parse(text, function (k, v, context) {
              if (typeof v === "number" && context && typeof context.source === "string" && String(v) !== context.source) {
                return { [NUM]: context.source };
              }
              return v;
            });
          } catch (_) { return value; }
        };
        let count = 0;

        const draw = (v, key, last, out) => {
          if (++count > LIMIT) return;
          const comma = last ? "" : ",";
          if (v !== null && typeof v === "object" && !(NUM in v)) {
            const list = Array.isArray(v);
            const keys = list ? null : Object.keys(v);
            const n = list ? v.length : keys.length;
            const a = list ? "[" : "{", b = list ? "]" : "}";
            if (!n) {
              out.push('<div class="box"><div class="line">');
              if (key != null) out.push('<span class="key">', esc(JSON.stringify(key)), '</span><span class="punct">: </span>');
              out.push('<span class="punct">', a, b, comma, '</span></div></div>');
              return;
            }
            out.push('<div class="box"><div class="line"><span class="fold"></span>');
            if (key != null) out.push('<span class="key">', esc(JSON.stringify(key)), '</span><span class="punct">: </span>');
            out.push('<span class="punct">', a, '</span><span class="more">…', b, comma, '  // ', String(n),
                     list ? (n === 1 ? ' item' : ' items') : (n === 1 ? ' key' : ' keys'),
                     '</span></div><div class="kids">');
            for (let i = 0; i < n && count <= LIMIT; i++) {
              if (list) draw(v[i], null, i === n - 1, out);
              else draw(v[keys[i]], keys[i], i === n - 1, out);
            }
            out.push('</div><div class="line end punct">', b, comma, '</div></div>');
            return;
          }
          out.push('<div class="box"><div class="line">');
          if (key != null) out.push('<span class="key">', esc(JSON.stringify(key)), '</span><span class="punct">: </span>');
          if (typeof v === "string") {
            if (web(v)) {
              const ev = esc(v);
              out.push('<span class="string">&quot;<a href="', ev, '">', ev, '</a>&quot;</span>');
            } else {
              out.push('<span class="string">', esc(JSON.stringify(v)), '</span>');
            }
          } else if (v !== null && typeof v === "object") {
            out.push('<span class="number">', esc(v[NUM]), '</span>');
          } else {
            out.push('<span class="', v === null ? 'null' : typeof v, '">', esc(String(v)), '</span>');
          }
          if (comma) out.push('<span class="punct">', comma, '</span>');
          out.push('</div></div>');
        };

        // Huge single-line JSON in a wrapped <pre> makes WebKit spend seconds
        // line-breaking one text node; keep raw view unwrapped above 64 KiB.
        if (text.length > 65536) {
          pre.style.whiteSpace = "pre";
          pre.style.wordWrap = "normal";
          pre.style.overflowWrap = "normal";
          pre.style.overflowX = "auto";
        }
        let tree = null;
        const bar = el("label", "bar");
        const box = el("input");
        box.type = "checkbox";
        box.checked = false;
        bar.append(box, " Pretty-print");
        const show = () => {
          if (box.checked && !tree) {
            tree = el("div", "dp");
            const out = [];
            draw(exact(), null, true, out);
            if (count > LIMIT) out.push(truncatedHTML());
            tree.innerHTML = out.join("");
            wireFold(tree);
            value = null;
            d.body.append(tree);
          }
          if (tree) tree.hidden = !box.checked;
          pre.hidden = box.checked;
        };
        box.addEventListener("change", show);
        d.body.prepend(bar);
        show();
        style(common + `
          .bar { display: block; font: 13px -apple-system, system-ui, sans-serif; padding: 8px 16px;
                 border-bottom: 1px solid color-mix(in srgb, CanvasText 20%, transparent); user-select: none; }
          pre { margin: 8px 16px; white-space: pre-wrap; overflow-wrap: break-word; }
          .key { color: #881280; } .string { color: #1a1aa6; } .number { color: #1c00cf; }
          .boolean, .null { color: #994500; } .punct, .more { color: #888; }
          @media (prefers-color-scheme: dark) {
            .key { color: #9bbbdc; } .string { color: #f29766; } .number { color: #b5cea8; }
            .boolean, .null { color: #5db0d7; }
          }
        `);
      } catch (_) {}
    })();
    """#
}
