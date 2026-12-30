// Renders the text sent by markdown-sidecar.el and keeps scrolling in sync
import alerts from "/lib/markdown-it-github-alerts/dist/index.mjs";

// Picks the right Han glyphs for the reader's language
document.documentElement.lang = navigator.language;
const body = document.getElementById("body");
if (location.search === "?pane") document.documentElement.classList.add("pane");
const post = (path, args) => fetch(`${path}?${new URLSearchParams(args)}`, { method: "POST" });

// ---- Rendering ----

const md = markdownit({
  html: true,
  linkify: true,
  breaks: true, // as in GitHub issues, pull requests and comments
  highlight: (code, lang) =>
    hljs.getLanguage(lang) ? hljs.highlight(code, { language: lang }).value : "",
})
  .use(markdownitFootnote)
  .use(markdownitEmoji)
  .use(markdownitTaskLists)
  .use(alerts)
  .use(texmath, { engine: katex, delimiters: "dollars", katexOptions: { throwOnError: false } });

// Add line numbers for scroll sync, and the same heading ids as GitHub
md.core.ruler.push("lines", ({ tokens }) => {
  const seen = {};
  tokens.forEach((token, i) => {
    if (token.map && token.nesting >= 0 && token.type !== "inline")
      token.attrSet("data-line", token.map[0] + 1);
    if (token.type === "heading_open") {
      const slug = tokens[i + 1].content.toLowerCase()
        .replace(/[^\p{L}\p{M}\p{N}\p{Pc}\- ]/gu, "").replaceAll(" ", "-");
      const n = seen[slug] ?? 0;
      seen[slug] = n + 1;
      token.attrSet("id", n ? `${slug}-${n}` : slug);
    }
  });
});

const fence = md.renderer.rules.fence;
md.renderer.rules.fence = (tokens, i, ...rest) =>
  tokens[i].info.trim() === "math"
    ? `<p>${katex.renderToString(tokens[i].content, { displayMode: true, throwOnError: false })}</p>`
    : fence(tokens, i, ...rest);

// Show front matter as yaml code without changing the number of lines
const frontMatter = (text) =>
  text.replace(/^---\n([\s\S]*?\n)---(?=\n|$)/, "```yaml\n$1```");

function build(text) {
  const root = document.createElement("div");
  root.innerHTML = DOMPurify.sanitize(md.render(frontMatter(text)), {
    FORBID_TAGS: ["style", "form", "button", "select", "textarea"],
  });
  for (const el of root.querySelectorAll("img[src], video[src], source[src]")) {
    const src = el.getAttribute("src");
    if (!/^([a-z][a-z0-9+.-]*:|\/\/)/i.test(src))
      el.setAttribute("src", `/file?${new URLSearchParams({ doc, p: decode(src) })}`);
  }
  return root;
}
const decode = (s) => { try { return decodeURI(s); } catch { return s; } };

const svgs = new Map();
let serial = 0;
async function drawMermaid(code) {
  const source = code.textContent;
  const box = document.createElement("div");
  box.className = "mermaid-svg";
  box.dataset.line = code.dataset.line ?? "";
  if (!svgs.has(source)) {
    try {
      svgs.set(source, (await mermaid.render(`mermaid-${serial++}`, source)).svg);
    } catch {
      return; // leave an unfinished diagram as code
    }
  }
  box.innerHTML = svgs.get(source);
  code.closest("pre")?.replaceWith(box);
}
mermaid.initialize({ startOnLoad: false, securityLevel: "strict", suppressErrorRendering: true });

// Replace only the changed blocks. Rebuilding everything makes images and diagrams flicker
let keys = [];
function render(text) {
  const next = [...build(text).childNodes].filter((n) => n.nodeType !== 3 || n.data.trim());
  const nextKeys = next.map((n) => (n.outerHTML ?? n.data).replace(/ data-line="\d+"/g, ""));
  const old = [...body.childNodes];
  let head = 0;
  while (head < next.length && head < old.length && keys[head] === nextKeys[head]) head++;
  let tail = 0;
  while (tail < next.length - head && tail < old.length - head &&
         keys[old.length - 1 - tail] === nextKeys[next.length - 1 - tail]) tail++;
  const lines = (n) => n.querySelectorAll
    ? [n, ...n.querySelectorAll("[data-line]")].filter((e) => e.dataset.line) : [];
  for (let i = 1; i <= tail; i++) {
    const from = lines(next[next.length - i]);
    lines(old[old.length - i]).forEach((e, k) => { if (from[k]) e.dataset.line = from[k].dataset.line; });
  }
  old.slice(head, old.length - tail).forEach((n) => n.remove());
  const fresh = next.slice(head, next.length - tail);
  const before = old[old.length - tail] ?? null;
  fresh.forEach((n) => body.insertBefore(n, before));
  keys = nextKeys;
  return Promise.all(fresh.flatMap((n) =>
    n.querySelectorAll ? [...n.querySelectorAll("code.language-mermaid")] : []).map(drawMermaid));
}

// ---- Scroll sync ----

// List of [line, y]. Footnotes are skipped, as they are out of order
function anchors() {
  const list = [[1, 0]];
  for (const el of body.querySelectorAll("[data-line]")) {
    if (el.closest(".footnotes")) continue;
    const line = +el.dataset.line;
    const y = el.getBoundingClientRect().top + scrollY;
    const last = list.at(-1);
    if (line > last[0] && y >= last[1]) list.push([line, y]);
  }
  list.push([Math.max(total, list.at(-1)[0]) + 1, document.documentElement.scrollHeight]);
  return list;
}
function interpolate(list, from, to, value) {
  const i = Math.max(1, list.findIndex((a) => a[from] > value));
  const [a, b] = [list[i - 1], list[i]];
  const span = b[from] - a[from];
  return a[to] + (span ? ((value - a[from]) / span) * (b[to] - a[to]) : 0);
}

let doc = "", total = 1, touched = 0, wait = 0;
function scrollToLine({ line, bottom }) {
  if (performance.now() - touched < 300) return; // do not fight the user's own scrolling
  scrollTo({
    top: bottom && line > 1 ? document.documentElement.scrollHeight
      : line <= 1 ? 0 : interpolate(anchors(), 0, 1, line),
    behavior: "instant",
  });
}
for (const type of ["wheel", "pointerdown", "keydown", "touchmove"])
  addEventListener(type, () => { touched = performance.now(); }, { passive: true });
addEventListener("scroll", () => {
  if (wait || performance.now() - touched > 1000) return;
  touched = performance.now();
  wait = setTimeout(() => {
    wait = 0;
    post("/scroll", { doc, line: Math.floor(interpolate(anchors(), 1, 0, scrollY)) });
  }, 40);
});

addEventListener("dblclick", (event) => {
  const el = event.target.closest("[data-line]");
  if (el) post("/jump", { doc, line: el.dataset.line });
});
addEventListener("click", (event) => {
  const href = event.target.closest("a")?.getAttribute("href");
  if (!href || href.startsWith("#")) return;
  event.preventDefault();
  if (/^([a-z][a-z0-9+.-]*:|\/\/)/i.test(href)) open(href, "_blank", "noopener");
  else post("/open", { doc, p: decode(href.replace(/[?#].*$/, "")) });
});

// ---- Receiving ----

async function receive(message) {
  if (message.text !== undefined) {
    const moved = doc !== message.doc;
    if (moved) { touched = 0; doc = message.doc; keys = []; body.replaceChildren(); }
    document.title = message.name;
    if (message.font) body.style.setProperty("--code-font", JSON.stringify(message.font));
    else body.style.removeProperty("--code-font");
    total = message.text.split("\n").length;
    const drawn = render(message.text);
    if (moved) { scrollToLine(message); await drawn; }
  }
  scrollToLine(message);
}

const source = new EventSource("/events");
source.onmessage = (event) => receive(JSON.parse(event.data));
source.onopen = () => { document.getElementById("off").style.display = "none"; };
source.onerror = () => { document.getElementById("off").style.display = "block"; };
