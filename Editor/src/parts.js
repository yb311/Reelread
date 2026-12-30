import { Plugin, PluginKey, NodeSelection, TextSelection } from "prosemirror-state"
import { Decoration, DecorationSet } from "prosemirror-view"
import { N } from "./schema.js"
import * as C from "./commands.js"

export const app = { s: {}, post: () => {} }
export const h = (tag, attrs = {}, ...children) => {
  const dom = document.createElement(tag)
  for (const [k, v] of Object.entries(attrs)) { if (k.startsWith("on")) dom.addEventListener(k.slice(2), v); else if (v != null && v !== false) dom.setAttribute(k, v === true ? "" : v) }
  dom.append(...children.filter(c => c != null))
  return dom
}
const svg = (path, size = 14, fill = false) => {
  const el = document.createElementNS("http://www.w3.org/2000/svg", "svg")
  el.setAttribute("viewBox", "0 0 16 16"); el.setAttribute("width", size); el.setAttribute("height", size); el.setAttribute("class", fill ? "icon fill" : "icon")
  el.innerHTML = path
  return el
}
const icons = {
  plus: '<path d="M8 3v10M3 8h10"/>', more: '<circle cx="3.5" cy="8" r="1.2"/><circle cx="8" cy="8" r="1.2"/><circle cx="12.5" cy="8" r="1.2"/>',
  grip: '<circle cx="6" cy="3.5" r="1.2"/><circle cx="10" cy="3.5" r="1.2"/><circle cx="6" cy="8" r="1.2"/><circle cx="10" cy="8" r="1.2"/><circle cx="6" cy="12.5" r="1.2"/><circle cx="10" cy="12.5" r="1.2"/>',
  play: '<path d="M5 3.5v9l7-4.5z"/>', large: '<path d="M9.5 6.5L13 3M9.7 3H13v3.300M6.500 9.500L3 13M3 9.700V13h3.300"/>', close: '<path d="M4 4l8 8M12 4l-8 8"/>',
  up: '<path d="M8 13V3.500M4 7.500l4-4 4 4"/>', down: '<path d="M8 3v9.500M4 8.500l4 4 4-4"/>', trash: '<path d="M3 4.500h10M6.500 4.500V3h3v1.500M4.500 4.500l.6 8.500h5.800l.6-8.500"/>',
  side: '<path d="M3 5h10M3 8h10M3 11h6"/>', child: '<path d="M4 3v6.500h8M9.500 7l2.500 2.500L9.500 12"/>', link: '<path d="M6.800 9.200a2.300 2.300 0 003.300 0l2-2a2.300 2.300 0 00-3.300-3.300l-.7.7M9.200 6.800a2.300 2.300 0 00-3.300 0l-2 2a2.300 2.300 0 003.300 3.300l.7-.7"/>',
}
Object.assign(icons, {
  marker: '<path d="M9.800 2.800l3.400 3.400L7.500 12H4V8.500zM8 4.600L11.400 8M2.500 14.200h11"/>', comment: '<path d="M3 3.500h10v7.500H8L5 13.500V11H3z"/>',
})
export const icon = (name, size) => svg(icons[name], size, ["more", "grip", "play"].includes(name))

export function clock(t) {
  const n = Math.max(0, Math.floor(t)), two = x => String(x).padStart(2, "0"), hours = Math.floor(n / 3600)
  return hours ? `${hours}:${two(Math.floor(n / 60) % 60)}:${two(n % 60)}` : `${Math.floor(n / 60)}:${two(n % 60)}`
}
/// Everything that is not text: a click must not take the cursor away from where it is.
export const button = (cls, title, action, ...children) =>
  h("button", { class: cls, title, "aria-label": title, type: "button", contenteditable: "false", tabindex: "-1", onmousedown: e => e.preventDefault(), onclick: e => { e.preventDefault(); e.stopPropagation(); action(e) } }, ...children)
const timeButton = t => button("time", app.s.jump, () => app.post("seek", { time: t }), clock(t))

// MARK: Menus, which the system draws

let waiting = null
/// Where the pointer is, or at a place in the window for what was typed.
export function menu(entries, at = null) {
  waiting = []
  const plain = list => list.filter(Boolean).map(e => {
    if (e === "-") return { title: "" }
    const id = e.run ? waiting.push(e.run) - 1 : -1
    return { title: e.title, symbol: e.symbol, on: !!e.on, off: !!e.off, id, children: e.children ? plain(e.children) : [] }
  })
  app.post("menu", { entries: plain(entries), at })
}
export const chose = id => { waiting?.[id]?.(); waiting = null }

export const kinds = () => [["mindmap", "point.3.connected.trianglepath.dotted"], ["timeline", "calendar.day.timeline.left"], ["flow", "arrow.triangle.branch"], ["comparison", "tablecells"], ["bars", "chart.bar.xaxis"]]
  .map(([kind, symbol]) => ({ kind, symbol, title: app.s[kind] }))

/// What can be put at `pos`, taking the place of `replaces` characters of an empty paragraph.
export function insertions(view, pos, replaces = 0) {
  const s = app.s, $pos = view.state.doc.resolve(pos), parent = $pos.parent
  const block = (title, symbol, name) => ({ title, symbol, run: () => C.insertBlock(view, pos, C.newBlock[name](), replaces) })
  const entries = parent.type === N.diagrams ? [] : [block(s.text, "text.alignleft", "paragraph"), block(s.heading, "textformat.size", "heading"), block(s.bullet, "list.bullet", "bullet"), block(s.number, "list.number", "number"),
    block(s.quote, "text.quote", "quote"), block(s.box, "exclamationmark.square", "box"), block(s.table, "tablecells", "table")]
  if (parent.type === N.overview) return entries
  const draw = kind => {
    const section = parent.type === N.section ? parent.attrs.id : null
    drawAt(view, section, pos)
    // Empty paragraphs are not written down, so the app does not know of them.
    let index = 0
    parent.forEach((node, _, i) => { if (i > 0 && i < $pos.index() && !(node.type === N.paragraph && !node.content.size)) index++ })
    app.flush(); app.post("draw", { section, index, kind })
  }
  return [...entries, entries.length ? "-" : null,
    { title: s.drawAI, symbol: "sparkles", run: () => draw(null) },
    { title: s.drawKind, children: kinds().map(k => ({ ...k, run: () => draw(k.kind) })) },
    { title: s.drawSelf, symbol: "pencil", children: kinds().map(k => ({ ...k, run: () => {
      const node = C.newDiagram(k.kind, s), tr = view.state.tr.replaceWith(pos, pos + replaces, node)
      view.dispatch(tr); C.selectText(view, pos + 1)
    } })) }]
}

/// A right click on what is not text.
export function contextMenu(view, event) {
  const dom = event.target.closest?.(".picture, .diagram > .bar, .snippet > .head")?.closest(".still, .diagram, .snippet")
  if (!dom) return false
  const inner = view.posAtDOM(dom, 0, -1)
  for (let p = inner; p >= Math.max(0, inner - 3); p--) if (view.nodeDOM(p) === dom) { event.preventDefault(); menu(blockMenu(view, p)); return true }
  return false
}

export const symbols = { up: "arrow.up", down: "arrow.down", trash: "trash" }

/// Everything else that can be done with the block at `pos`.
export function blockMenu(view, pos) {
  const { doc } = view.state, node = doc.nodeAt(pos), s = app.s, style = C.styleOf(node), parent = doc.resolve(pos).parent
  const inside = view.state.selection.from > pos && view.state.selection.to < pos + node.nodeSize
  const isList = parent.type === N.highlights || parent.type === N.tasks, entries = []
  if (style) entries.push({ title: s.turnInto, symbol: "textformat", children: ["paragraph", "heading", "bullet", "number", "quote", "box"].map(name => ({ title: s[name === "paragraph" ? "text" : name], on: name === style, run: () => C.turnInto(view, pos, name) })) }, "-")
  if (node.type === N.table) entries.push(...tableMenu(view, inside, pos), "-")
  if (node.type === N.still) {
    entries.push({ title: s.jump, symbol: "play", run: () => app.post("seek", { time: node.attrs.time }) },
      { title: s.caption, symbol: "text.below.photo", run: () => C.selectText(view, pos + 1 + node.child(0).nodeSize) },
      parent.type === N.row ? null : { title: node.attrs.side ? s.alone : s.beside, symbol: node.attrs.side ? "rectangle" : "rectangle.righthalf.inset.filled", run: () => view.dispatch(view.state.tr.setNodeAttribute(pos, "side", !node.attrs.side)) },
      { title: s.copyPicture, symbol: "doc.on.doc", run: () => app.post("copyStill", { id: node.attrs.id }) },
      node.attrs.label ? { title: s.copyWords, run: () => app.post("copyText", { text: node.attrs.label }) } : null, "-",
      app.can.annotate && { title: s.markAI, symbol: "sparkles", off: !!app.marking?.[node.attrs.id]?.busy, run: () => annotate(node.attrs.id, parent.type === N.section ? parent.attrs.id : doc.resolve(pos).node(1).attrs.id) },
      { title: s.markSelf, symbol: "pencil.and.outline", children: [{ title: s.markBox, symbol: "rectangle", run: () => C.addMark(view, pos, "box") }, { title: s.markArrow, symbol: "arrow.up.right", run: () => C.addMark(view, pos, "arrow") }] },
      node.childCount > 2 ? { title: s.markNone, run: () => C.setMarks(view, pos, []) } : null, "-")
  }
  if (node.type === N.diagram) entries.push({ title: s.copyPicture, symbol: "doc.on.doc", run: () => app.post("copyDiagram", { id: node.attrs.id }) }, "-")
  if (node.type === N.snippet) entries.push({ title: node.attrs.kind === "formula" && node.attrs.detail ? s.copyLatex : s.copy, symbol: "doc.on.doc", run: () => app.post("copyText", { text: node.attrs.kind === "formula" && node.attrs.detail ? node.attrs.detail : node.textContent }) }, "-")
  entries.push({ title: s.up, symbol: symbols.up, off: C.moveTarget(doc, pos, false) === null, run: () => C.moveBlock(view, pos, false) },
    { title: s.down, symbol: symbols.down, off: C.moveTarget(doc, pos, true) === null, run: () => C.moveBlock(view, pos, true) })
  if (isList) entries.push({ title: s.below, symbol: "plus", run: () => addToList(view, pos) })
  else if (parent.type === N.section || parent.type === N.overview) entries.push({ title: s.above, children: insertions(view, pos) })
  entries.push("-", { title: s.remove, symbol: symbols.trash, run: () => C.removeBlock(view, pos) })
  return entries
}

function tableMenu(view, inside, pos) {
  const s = app.s
  if (!inside) return [{ title: s.addRow, run: () => C.addLine(view, C.tableRect(view.state.doc, pos), true) }, { title: s.addColumn, run: () => C.addLine(view, C.tableRect(view.state.doc, pos), false) }]
  const rect = C.cellRect(view.state)
  return [
    { title: s.row, children: [{ title: s.above, off: rect.top === 0, run: () => C.insertLine(view, true, rect.top) }, { title: s.belowRow, run: () => C.insertLine(view, true, rect.bottom) }, "-", { title: s.removeRow, off: rect.map.height <= 2, run: () => C.dropLine(view, true) }] },
    { title: s.columnMenu, children: [{ title: s.left, run: () => C.insertLine(view, false, rect.left) }, { title: s.right, run: () => C.insertLine(view, false, rect.right) }, "-", { title: s.removeColumn, off: rect.map.width <= 2, run: () => C.dropLine(view, false) }] }]
}

export function addToList(view, pos) {
  const node = view.state.doc.nodeAt(pos)
  C.insertBlock(view, pos + node.nodeSize, node.type.create({ id: C.uuid() }))
}

// MARK: How the parts look that are more than text

const outside = dom => mutation => mutation.type !== "selection" && !dom.contains(mutation.target) || (mutation.target === dom && mutation.type === "attributes")

class Part {
  constructor(node, view, getPos) { Object.assign(this, { node, view, getPos }); this.build(); this.ignoreMutation = outside(this.contentDOM) }
  /// The class is also set by decorations, which come after this.
  update(node) { if (node.type !== this.node.type || !this.same(node)) return false; this.node = node; this.refresh?.(); return true }
  same(node) { return Object.keys(node.attrs).every(k => node.attrs[k] === this.node.attrs[k]) }
}

class SectionPart extends Part {
  build() {
    const id = this.node.attrs.id
    this.contentDOM = h("div", { class: "body" })
    this.dom = h("div", { class: "section", "data-id": id }, h("div", { class: "rail", contenteditable: "false" }, timeButton(this.node.attrs.start), h("i")), this.contentDOM,
      button("tools more", app.s.more, () => this.menu(), icon("more")))
  }
  menu() {
    const s = app.s, id = this.node.attrs.id, pos = this.getPos(), end = pos + this.node.nodeSize - 1
    menu([
      app.can.capture && { title: s.capture, symbol: "camera", run: () => app.post("capture", { section: id }) },
      app.can.watch && { title: s.watch, symbol: "eye", run: () => app.post("watch", { section: id }) },
      { title: s.improve, symbol: "wand.and.stars", run: () => app.flush() ?? app.post("rewrite", { section: id, mode: "improve" }) },
      { title: s.expand, symbol: "text.append", run: () => app.flush() ?? app.post("rewrite", { section: id, mode: "expand" }) }, "-",
      { title: s.insertEnd, symbol: "plus", children: insertions(this.view, end) }, "-",
      { title: s.removeSection, symbol: "trash", run: () => this.view.dispatch(this.view.state.tr.delete(pos, pos + this.node.nodeSize)) }])
  }
}

class OverviewPart extends Part {
  build() {
    this.contentDOM = h("div", { class: "body" })
    this.dom = h("div", { class: "overview" }, this.contentDOM, button("tools more", app.s.more, () => menu([
      { title: app.s.improve, symbol: "wand.and.stars", run: () => app.flush() ?? app.post("rewrite", { section: null, mode: "improve" }) },
      { title: app.s.expand, symbol: "text.append", run: () => app.flush() ?? app.post("rewrite", { section: null, mode: "expand" }) }, "-",
      { title: app.s.addHighlight, symbol: "list.star", run: () => this.add(N.highlights) }, { title: app.s.addTask, symbol: "checklist", run: () => this.add(N.tasks) }]), icon("more")))
  }
}

OverviewPart.prototype.add = function (type) {
  this.view.state.doc.forEach((part, pos) => { if (part.type === type) C.insertBlock(this.view, pos + part.nodeSize - 1, (type === N.tasks ? N.task : N.highlight).create({ id: C.uuid() })) })
}

const annotate = (id, section) => { app.flush(); app.post("annotate", { id, section }) }
/// By still, what the AI is doing with it: { busy } or { error }.
export function setMarking(states) {
  app.marking = states
  document.querySelectorAll(".still").forEach(dom => shown.get(dom)?.tell?.())
}

class StillPart extends Part {
  build() {
    const { id, time } = this.node.attrs
    this.contentDOM = h("div", { class: "caption" })
    this.stage = h("div", { class: "stage" })
    this.told = h("div", { class: "told" })
    const img = h("img", { src: "omni://frame/" + encodeURIComponent(id), draggable: "false", alt: clock(time), loading: "lazy", onload: () => { this.ratio = img.naturalWidth / img.naturalHeight || 16 / 9; this.draw() } })
    this.dom = h("div", { class: "still" }, h("div", { class: "picture", contenteditable: "false", onclick: e => { if (!e.target.closest(".pin, .told")) app.post("zoom", { id }) } }, img, this.stage, this.told, button("time on", app.s.jump, () => app.post("seek", { time }), icon("play", 9), clock(time))), this.contentDOM)
    this.tell()
    this.refresh()
  }
  same(node) { return node.attrs.id === this.node.attrs.id }
  refresh() { this.dom.toggleAttribute("data-side", this.node.attrs.side); this.draw() }
  tell() {
    const state = app.marking?.[this.node.attrs.id], s = app.s
    this.told.className = state ? "told on" : "told"
    this.told.replaceChildren(...(!state ? [] : state.busy ? [h("span", { class: "spinner" }), s.marking] : [state.error, button("tool", s.dismiss, () => app.post("dismissMarks", { id: this.node.attrs.id }), icon("close", 10))]))
  }
  /// The mark with the cursor in its words shows its handles.
  choose(i) { if (this.chosen !== i) { this.chosen = i; this.draw() } }
  draw() {
    if (this.held) return
    const marks = this.node.content.content.slice(2), ratio = this.ratio ?? 16 / 9
    Object.assign(this.stage.style, ratio >= 16 / 9 ? { width: "100%", height: 16 / 9 / ratio * 100 + "%" } : { height: "100%", width: ratio / (16 / 9) * 100 + "%" })
    this.stage.replaceChildren(...marks.map((mark, i) => this.pin(mark, i, ratio)))
  }
  pin(mark, i, ratio) {
    const { kind, x, y, w, h: height } = mark.attrs, on = this.chosen === i, pc = v => v * 100 + "%", shape = { x, y, w, h: height }
    const pin = h("div", { class: `pin ${kind}${on ? " on" : ""}`, title: mark.textContent }), badge = h("span", { class: "badge" }, String(i + 1))
    const place = a => {
      if (kind === "box") Object.assign(pin.style, { left: pc(Math.min(a.x, a.x + a.w)), top: pc(Math.min(a.y, a.y + a.h)), width: pc(Math.abs(a.w)), height: pc(Math.abs(a.h)) })
      else {
        // The picture is wider than high, which changes the angle.
        const angle = Math.atan2(a.h, a.w * ratio), svg = (cls, part) => `<${part} class="${cls}" vector-effect="non-scaling-stroke"`
        const line = `x1="${a.x * 100}" y1="${a.y * 100}" x2="${(a.x + a.w) * 100}" y2="${(a.y + a.h) * 100}"/>`
        const head = [-.55, .55].map(side => `x1="${(a.x + a.w) * 100}" y1="${(a.y + a.h) * 100}" x2="${(a.x + a.w - .055 * Math.cos(angle + side) / ratio) * 100}" y2="${(a.y + a.h - .055 * Math.sin(angle + side)) * 100}"/>`)
        lines.innerHTML = [line, ...head].map(l => svg("under", "line") + l).join("") + [line, ...head].map(l => svg("over", "line") + l).join("") + svg("wide", "line") + line
        Object.assign(badge.style, { left: pc(a.x), top: pc(a.y) })
      }
      handles.forEach(([end, dom]) => Object.assign(dom.style, kind === "box" ? {} : { left: pc(a.x + (end === "tip" ? a.w : 0)), top: pc(a.y + (end === "tip" ? a.h : 0)) }))
    }
    const lines = document.createElementNS("http://www.w3.org/2000/svg", "svg")
    lines.setAttribute("viewBox", "0 0 100 100"); lines.setAttribute("preserveAspectRatio", "none")
    const handles = on ? (kind === "box" ? ["nw", "ne", "sw", "se"] : ["start", "tip"]).map(end => [end, h("i", { class: "end " + end })]) : []
    if (kind === "arrow") pin.append(lines)
    pin.append(badge, ...handles.map(([, dom]) => dom))
    if (on) pin.append(button("gone", app.s.remove, () => this.edit(i, null), icon("close", 9)))
    if (on && kind === "arrow") Object.assign(pin.lastChild.style, { left: `calc(${pc(x)} + 14px)`, top: `calc(${pc(y)} - 8px)`, right: "auto" })
    place(shape)
    const press = e => {
      if (e.button || e.ctrlKey || e.target.closest("button")) return
      e.preventDefault(); e.stopPropagation()
      const box = this.stage.getBoundingClientRect(), end = handles.find(([, dom]) => dom === e.target)?.[0], from = { x: e.clientX, y: e.clientY }, inside = v => Math.min(1, Math.max(0, v))
      let now = shape, moved = false
      this.held = true
      const drag = e => {
        const dx = (e.clientX - from.x) / box.width, dy = (e.clientY - from.y) / box.height
        if (!moved && Math.hypot(e.clientX - from.x, e.clientY - from.y) < 3) return
        moved = true
        let [x1, y1, x2, y2] = [shape.x, shape.y, shape.x + shape.w, shape.y + shape.h]
        if (!end) {
          const sx = Math.min(Math.max(dx, -Math.min(x1, x2)), 1 - Math.max(x1, x2)), sy = Math.min(Math.max(dy, -Math.min(y1, y2)), 1 - Math.max(y1, y2));
          [x1, y1, x2, y2] = [x1 + sx, y1 + sy, x2 + sx, y2 + sy]
        } else {
          if (["nw", "sw", "start"].includes(end)) x1 = inside(x1 + dx); else x2 = inside(x2 + dx)
          if (["nw", "ne", "start"].includes(end)) y1 = inside(y1 + dy); else y2 = inside(y2 + dy)
        }
        now = { x: x1, y: y1, w: x2 - x1, h: y2 - y1 }
        if (kind === "box") { if (now.w < 0) now = { ...now, x: now.x + now.w, w: -now.w }; if (now.h < 0) now = { ...now, y: now.y + now.h, h: -now.h } }
        place(now)
      }
      const release = () => {
        removeEventListener("mousemove", drag); removeEventListener("mouseup", release); this.held = false
        addEventListener("click", e => { if (this.dom.contains(e.target)) { e.stopPropagation(); e.preventDefault() } }, { capture: true, once: true })
        if (moved && (kind === "box" ? now.w > .01 && now.h > .01 : Math.hypot(now.w, now.h) > .02)) this.edit(i, now); else this.write(i)
      }
      addEventListener("mousemove", drag); addEventListener("mouseup", release)
    }
    pin.addEventListener("mousedown", press)
    return pin
  }
  /// Moved, or taken away.
  edit(i, shape) {
    const { view } = this, at = C.markAt(view.state.doc, this.getPos(), i), mark = view.state.doc.nodeAt(at), tr = view.state.tr
    if (!shape) { view.dispatch(tr.delete(at, at + mark.nodeSize)); return }
    const round = v => Math.round(v * 1e4) / 1e4
    tr.setNodeMarkup(at, null, { ...mark.attrs, ...Object.fromEntries(Object.entries(shape).map(([k, v]) => [k, round(v)])) })
    view.dispatch(tr.setSelection(TextSelection.create(tr.doc, at + 1 + mark.content.size))); view.focus(); this.draw()
  }
  /// The cursor goes to the words of a mark.
  write(i) {
    const { view } = this, at = C.markAt(view.state.doc, this.getPos(), i)
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, at + 1 + view.state.doc.nodeAt(at).content.size))); view.focus()
    this.draw()
  }
}

/// Shows the handles of the mark whose words have the cursor.
export const markTools = new Plugin({
  view: () => {
    let last = null
    return { update(view) {
      const { $head } = view.state.selection, still = $head.parent.type === N.pmark ? C.around($head, N.still) : null, part = still && shown.get(view.nodeDOM(still.pos))
      if (last && last !== part) last.choose(null)
      part?.choose($head.index(still.depth) - 2)
      last = part ?? null
    } }
  },
})

class SnippetPart extends Part {
  build() {
    const { kind, detail } = this.node.attrs, s = app.s, isFormula = kind === "formula"
    this.contentDOM = h("div", { class: "source", spellcheck: "false" })
    this.dom = h("div", { class: isFormula ? "snippet formula" : "snippet" }, h("div", { class: "head", contenteditable: "false" }, isFormula ? s.formula : detail || s.code), this.contentDOM)
  }
}

class DiagramPart extends Part {
  build() {
    const { kind, id } = this.node.attrs
    this.contentDOM = h("div", { class: "drawing" })
    this.bar = h("div", { class: "bar", contenteditable: "false" })
    this.dom = h("div", { class: "diagram " + kind, "data-id": id, "data-kind": app.s[kind] }, this.bar, h("div", { class: "scroller" }, this.contentDOM))
    this.fill()
  }
  /// With an item in it, what can be done to that; always the size.
  fill(item = null) {
    const { view } = this, { doc } = view.state, s = app.s, tree = ["mindmap", "flow"].includes(this.node.attrs.kind), tools = []
    if (item !== null && doc.nodeAt(item)?.type === N.ditem) {
      // In a tree there is no room for it beside the item.
      const { time } = doc.nodeAt(item).attrs
      if (tree && time != null) tools.push(timeButton(time))
      const root = C.isRoot(doc, item), add = (title, name, run, off) => tools.push(Object.assign(button("tool", title, run, icon(name)), { disabled: !!off }))
      add(s.sameLevel, "plus", () => C.addItem(view, item, false), root)
      if (tree) add(s.nextLevel, "child", () => C.addItem(view, item, true))
      add(s.up, "up", () => C.moveItem(view, item, "up"), C.itemMove(doc, item, "up") === null)
      add(s.down, "down", () => C.moveItem(view, item, "down"), C.itemMove(doc, item, "down") === null)
      add(s.remove, "trash", () => C.removeItem(view, item), !C.canRemoveItem(doc, item))
      tools.push(h("span", { class: "gap" }))
    }
    const large = this.dom.classList.contains("large")
    this.bar.replaceChildren(...tools, button("tool", large ? s.done : s.enlarge, () => this.enlarge(!large), icon(large ? "close" : "large")))
  }
  enlarge(on) { document.querySelectorAll(".diagram.large").forEach(d => d.classList.remove("large")); this.dom.classList.toggle("large", on); document.body.classList.toggle("covered", on); this.fill() }
  destroy() { if (this.dom.classList.contains("large")) document.body.classList.remove("covered") }
}

class ItemPart extends Part {
  build() {
    const { time } = this.node.attrs
    this.contentDOM = h("div", { class: "dbody" })
    this.dom = h("div", { class: "ditem" }, this.contentDOM, time == null ? null : timeButton(time))
  }
  same(node) { return node.attrs.time === this.node.attrs.time }
}

class HighlightPart extends Part {
  build() {
    const { time } = this.node.attrs
    this.contentDOM = h("div", { class: "words" })
    this.dom = h("div", { class: "highlight" }, h("div", { class: "when", contenteditable: "false" }, time == null ? "•" : timeButton(time)), this.contentDOM)
  }
  same(node) { return node.attrs.time === this.node.attrs.time }
}

class TaskPart extends Part {
  build() {
    const { time, owner } = this.node.attrs
    this.contentDOM = h("div", { class: "words" })
    this.box = h("input", { type: "checkbox", contenteditable: "false", tabindex: "-1", onchange: () => this.view.dispatch(this.view.state.tr.setNodeAttribute(this.getPos(), "done", this.box.checked)) })
    this.dom = h("div", { class: "task" }, this.box, this.contentDOM, owner ? h("span", { class: "tag", contenteditable: "false" }, owner) : null, time == null ? null : timeButton(time))
    this.refresh()
  }
  same(node) { return node.attrs.time === this.node.attrs.time && node.attrs.owner === this.node.attrs.owner }
  refresh() { this.box.checked = this.node.attrs.done; this.dom.toggleAttribute("data-done", this.node.attrs.done) }
}

const views = { section: SectionPart, overview: OverviewPart, still: StillPart, snippet: SnippetPart, diagram: DiagramPart, ditem: ItemPart, highlight: HighlightPart, task: TaskPart }
const shown = new WeakMap()
export const nodeViews = Object.fromEntries(Object.entries(views).map(([name, Part]) => [name, (node, view, getPos) => {
  const part = new Part(node, view, getPos)
  part.stopEvent = e => !part.contentDOM.contains(e.target) && !["dragover", "drop", "dragenter"].includes(e.type)
  shown.set(part.dom, part)
  return part
}]))

/// Keeps the buttons in the head of a diagram on the item with the cursor.
export const diagramTools = new Plugin({
  view: () => {
    let last = null
    return { update(view) {
      const here = C.current(view.state), part = here && shown.get(view.nodeDOM(here.diagram.pos))
      if (last && last !== part) last.fill()
      part?.fill(here.item?.pos ?? null)
      last = part ?? null
    } }
  },
})

// MARK: What depends on the whole document

/// Same as Diagram.number in Swift.
const units = { thousand: 1e3, k: 1e3, million: 1e6, m: 1e6, mn: 1e6, billion: 1e9, bn: 1e9, b: 1e9, trillion: 1e12, mil: 1e3, millones: 1e6, "millón": 1e6, 十: 10, 百: 100, 千: 1e3, 万: 1e4, 萬: 1e4, 十万: 1e5, 百万: 1e6, 百萬: 1e6, 千万: 1e7, 亿: 1e8, 億: 1e8, 万亿: 1e12 }
export function number(text) {
  const m = text.replace(/(?<=\d)[,，](?=\d{3})/g, "").toLowerCase().match(/([0-9]+(?:\.[0-9]+)?)\s*([a-zó]+|[十百千万亿萬億]+)?/)
  return m ? parseFloat(m[1]) * (units[m[2]] ?? 1) : null
}

function decorate(state) {
  const { doc, selection: { $head } } = state, out = [], s = app.s
  doc.forEach((part, pos) => {
    if (part.type !== N.diagrams) return
    const end = pos + part.nodeSize - 1
    out.push(Decoration.widget(end, view => button("widget adddiagram", s.addDiagram, () => menu(insertions(view, view.posAtDOM(view.dom.querySelector(".diagrams"), view.dom.querySelector(".diagrams").childNodes.length))), icon("plus", 12), s.addDiagram), { side: 2, key: "add", ignoreSelection: true, stopEvent: () => true }))
  })
  const mark = (node, pos, attrs) => out.push(Decoration.node(pos, pos + node.nodeSize, attrs))
  // Written out, because WebKit does not count anew when sections come in or move.
  let step = 0
  doc.forEach((part, start) => { if (part.type === N.section) mark(part.child(0), start + 1, { "data-step": ++step }) })
  // Lists count on from the lowest number, wherever that one went.
  doc.forEach((part, start) => {
    if (part.type !== N.section && part.type !== N.overview) return
    let run = []
    const finish = () => { const first = Math.min(...run.map(r => r.node.attrs.n ?? Infinity)); run.forEach((r, i) => mark(r.node, r.pos, { "data-n": (isFinite(first) ? first : 1) + i + "." })); run = [] }
    part.forEach((node, offset) => {
      if (node.type !== N.item || !node.attrs.numbered) return finish()
      if (node.attrs.restart) finish()
      run.push({ node, pos: start + 1 + offset })
    })
    finish()
  })
  const kindAt = pos => C.around(doc.resolve(pos), N.diagram)?.node.attrs.kind
  doc.descendants((node, pos, parent) => {
    if (node.type === N.diagram && node.attrs.kind === "bars") {
      const values = []
      node.forEach((item, offset) => { if (item.type === N.ditem) values.push({ item, pos: pos + 1 + offset, v: number(item.child(0).textContent) }) })
      const top = Math.max(...values.map(x => x.v ?? 0), 1e-6)
      values.forEach(x => mark(x.item, x.pos, x.v === null ? { class: "bad", title: s.needsNumber } : { style: `--v:${x.v / top}` }))
    }
    if (node.isTextblock && node.content.size === 0) {
      const hint = { stitle: s.title, ctitle: s.title, ptitle: s.title, ptext: s.caption, pmark: s.markWords, dtitle: s[parent.attrs?.kind], dmark: () => s[{ flow: "arrow", bars: "value" }[kindAt(pos)] ?? "time"], dlabel: s.name, ddetail: s.detail, highlight: s.write, task: s.write }[node.type.name]
      if (hint) mark(node, pos, { class: "empty", "data-hint": typeof hint === "function" ? hint() : hint })
      else if (node.type === N.paragraph && parent.type !== N.table_cell && ($head.parent === node || parent.childCount === (parent.type === N.section ? 2 : 1)))
        mark(node, pos, { class: "empty", "data-hint": $head.parent === node && (parent.type === N.section || parent.type === N.overview) ? s.slash : s.write })
    }
  })
  let inItem = false
  for (let d = $head.depth; d > 0; d--) {
    const node = $head.node(d)
    if (node.type === N.ditem) { if (inItem) continue; inItem = true }
    if ([N.still, N.pmark, N.callout, N.ditem, N.diagram, N.snippet, N.table].includes(node.type)) mark(node, $head.before(d), { class: "here" })
  }
  return DecorationSet.create(doc, out)
}

export const looks = new Plugin({
  state: { init: (_, state) => decorate(state), apply: (tr, old, _, state) => tr.docChanged || tr.selectionSet || tr.getMeta(looks) ? decorate(state) : old },
  props: { decorations(state) { return this.getState(state) } },
})

/// Copies must not have the name of what they were copied from.
export const names = new Plugin({
  appendTransaction(transactions, _, state) {
    if (!transactions.some(t => t.docChanged)) return null
    const seen = new Set(), tr = state.tr
    state.doc.descendants((node, pos) => {
      if (![N.diagram, N.snippet, N.highlight, N.task, N.section].includes(node.type)) return
      if (!node.attrs.id || seen.has(node.attrs.id)) tr.setNodeAttribute(pos, "id", C.uuid()); else seen.add(node.attrs.id)
    })
    // A picture alone in its row stands by itself.
    const rows = []
    state.doc.descendants((node, pos) => { if (node.type === N.row && node.childCount === 1) rows.push([pos, node]); return node.type === N.section || node.type === N.row })
    rows.reverse().forEach(([pos, node]) => tr.replaceWith(pos, pos + node.nodeSize, node.firstChild))
    return tr.docChanged ? tr : null
  },
})

// MARK: What the AI is doing

const aiKey = new PluginKey("ai")
/// By section, "" for the overview and the diagrams of the video: { kind: "drawing" | "writing" | "error" | "suggestion", text, nodes }
export const ai = new Plugin({
  key: aiKey,
  state: {
    init: () => ({ states: [], places: {} }),
    apply(tr, old) {
      const set = tr.getMeta(aiKey)
      let { states, places } = old
      if (tr.docChanged) places = Object.fromEntries(Object.entries(places).map(([k, p]) => [k, p == null ? null : tr.mapping.map(p, -1)]))
      if (set?.states) states = set.states
      if (set?.place) places = { ...places, ...set.place }
      return { states, places }
    },
  },
  props: {
    decorations(state) {
      const { states, places } = aiKey.getState(state), out = []
      if (!states.length) return null
      state.doc.forEach((part, start) => {
        const key = part.type === N.section ? part.attrs.id : part.type === N.overview ? "overview" : part.type === N.diagrams ? "" : null
        for (const s of states) {
          if (key === null || s.section !== key) continue
          const end = start + part.nodeSize - 1, at = places[key] ?? -1
          out.push(Decoration.widget(s.kind !== "suggestion" && at > start && at <= end && state.doc.resolve(at).parent === part ? at : end, view => s.dom ??= app.stateView(view, s), { side: 1, key: s.kind + key + s.text, ignoreSelection: true, stopEvent: () => true }))
        }
      })
      return DecorationSet.create(state.doc, out)
    },
  },
})
/// Where the diagram goes that was asked for in a part.
export const placeOf = (view, key) => aiKey.getState(view.state).places[key]
export const setStates = (view, states) => view.dispatch(view.state.tr.setMeta(aiKey, { states }))
export const dropPlace = (tr, key) => tr.setMeta(aiKey, { place: { [key]: null } })
const drawAt = (view, section, pos) => view.dispatch(view.state.tr.setMeta(aiKey, { place: { [section ?? ""]: pos } }))

// MARK: Where a dragged block would land

/// The place at a point for the block at `from`, and the shape to show there. Null where it cannot go or already is.
export function landing(view, from, x, y) {
  const { doc } = view.state, moved = doc.nodeAt(from), isStill = moved.type === N.still, rect = pos => view.nodeDOM(pos)?.getBoundingClientRect?.()
  let part = null, start = 0
  doc.forEach((node, pos) => { const r = rect(pos); if (r?.height && y >= r.top - 12 && y < r.bottom + 12 && (!part || y >= r.top)) (part = node, start = pos) })
  if (!part) return null
  const blocks = []
  part.forEach((node, offset, i) => { const pos = start + 1 + offset, r = rect(pos); if (r?.height && node.type !== N.stitle) blocks.push({ node, pos, r, i, floats: node.type === N.still && node.attrs.side && getComputedStyle(view.nodeDOM(pos)).float === "right" }) })
  const flow = blocks.filter(b => !b.floats)
  const box = view.nodeDOM(start).querySelector(":scope > .body")?.getBoundingClientRect() ?? view.nodeDOM(start).getBoundingClientRect()
  const takes = i => part.canReplaceWith(i, i, moved.type)
  const inside = (r, slack = 0) => x >= r.left - slack && x <= r.right + slack && y >= r.top && y <= r.bottom
  const end = moved.nodeSize + from

  /// Before the pictures that hang beside the block, which stay with it.
  const above = b => { let k = blocks.indexOf(b); while (k > 0 && blocks[k - 1].floats) k--; return blocks[k] }
  const line = (b, below) => {
    const k = flow.indexOf(b) + (below ? 1 : 0), next = flow[k], last = flow[k - 1], to = next ? above(next) : null
    const pos = to ? to.pos : start + part.nodeSize - 1, i = to ? to.i : part.childCount
    if (!takes(i)) return null
    // Where it is already. A picture beside text or in a row can become one of its own at the same place.
    const isSame = pos === from || pos === end || flow.some(f => f.pos === from && (pos === f.pos + f.node.nodeSize || next === f || last === f))
    if (isSame && !(isStill && moved.attrs.side)) return null
    const at = !next ? last.r.bottom + 4 : !last ? next.r.top - 5 : (last.r.bottom + next.r.top) / 2
    const beside = blocks.find(f => f.floats && f.pos !== from && at > f.r.top && at < f.r.bottom)
    return { kind: "line", pos, x: box.left, y: at - 1, w: (beside ? beside.r.left - 16 : box.right) - box.left, height: 2 }
  }

  if (isStill && part.type === N.section) {
    // On another picture: its upper and lower edge are above and below, the rest is beside it.
    for (const b of flow) for (const c of b.node.type === N.row ? pictures(b) : b.node.type === N.still ? [b] : []) {
      if (!inside(c.r, 8)) continue
      if (y < c.r.top + c.r.height * .2) return line(b, false)
      if (y > c.r.bottom - c.r.height * .2) return line(b, true)
      const after = x > (c.r.left + c.r.right) / 2
      if (c.pos === from || (after ? c.pos + c.node.nodeSize === from : c.pos === end) && doc.resolve(from).parent === b.node) return null
      const p = view.nodeDOM(c.pos).querySelector(".picture")?.getBoundingClientRect() ?? c.r
      return { kind: "next", pos: c.pos, after, x: after ? p.right + 5 : p.left - 8, y: p.top, w: 3, height: p.height }
    }
    // On the right half of text: beside it. A list counts as one.
    if (box.width > 430 && x > box.left + box.width * .55 && x < box.right + 30) {
      let b = flow.find(b => y >= b.r.top - 4 && y <= b.r.bottom + 4 && [N.paragraph, N.heading, N.item].includes(b.node.type))
      const hanging = blocks.find(f => f.floats && inside(f.r))
      if (hanging?.pos === from) return null
      if (hanging) b = flow.find(f => f.pos > hanging.pos) ?? b
      if (b) {
        while (b.node.type === N.item && flow[flow.indexOf(b) - 1]?.node.type === N.item) b = flow[flow.indexOf(b) - 1]
        if (b.pos === end && moved.attrs.side || b.pos === from) return null
        const w = box.width * .47, others = blocks.slice(blocks.indexOf(above(b)), blocks.indexOf(b)).filter(f => f.pos !== from)
        return { kind: "side", pos: b.pos, x: box.right - w, y: others.length ? others.at(-1).r.bottom + 8 : b.r.top + 3, w, height: w * 9 / 16 }
      }
    }
  }
  if (!flow.length) return null
  const near = flow.reduce((a, b) => { const d = r => Math.max(r.top - y, y - r.bottom, 0); return d(b.r) < d(a.r) ? b : a })
  return line(near, y > (near.r.top + near.r.bottom) / 2)

  function pictures(row) { const out = []; row.node.forEach((node, offset) => { const pos = row.pos + 1 + offset; out.push({ node, pos, r: rect(pos) }) }); return out }
}

// MARK: The handle beside a block

export const handle = new Plugin({
  view(view) {
    let target = null, held = null, dragging = false, place = null
    const plus = button("plus", "", () => {
      const pos = target?.pos, node = pos != null && view.state.doc.nodeAt(pos)
      if (!node) return
      if (isList(node)) return addToList(view, pos)
      const empty = node.type === N.paragraph && node.content.size === 0
      menu(empty ? insertions(view, pos, node.nodeSize) : insertions(view, pos + node.nodeSize))
    }, icon("plus", 14))
    const grip = h("div", { class: "grip", role: "button", tabindex: "-1" }, icon("grip", 14))
    const dom = h("div", { class: "handle", contenteditable: "false" }, plus, grip)
    view.dom.parentNode.append(dom)
    const isList = node => node.type === N.highlight || node.type === N.task
    const hide = () => { dom.classList.remove("on"); target = null }

    /// The block at that height, also when the pointer is in the margin.
    function find(x, y, element) {
      let block = element?.closest?.(".picture") ? element.closest(".still") : null
      if (!block) {
        const box = view.dom.getBoundingClientRect()
        const probe = element && element !== view.dom && view.dom.contains(element) && !element.closest(".rail") ? element : document.elementFromPoint(Math.max(x, box.left + 122), y)
        const body = probe?.closest?.(".overview > .body, .section > .body, .highlights, .tasks, .diagrams")
        if (!body || !view.dom.contains(body)) return null
        for (const child of body.children) {
          if (child.classList.contains("stitle") || child.classList.contains("widget") || child.matches(".still[data-side]")) continue
          const r = child.getBoundingClientRect()
          if (y >= r.top - 5 && y < r.bottom + 5) { block = child; break }
        }
      }
      if (!block) return null
      const row = block.closest(".row")
      if (row && !block.classList.contains("still")) block = row
      const pos = view.posAtDOM(block, 0, -1), $pos = view.state.doc.resolve(Math.min(pos, view.state.doc.content.size))
      for (let p = pos, i = 0; i < 4 && p >= 0; i++, p--) if (view.nodeDOM(p) === block) return { pos: p, dom: block }
      return $pos && null
    }

    function show(found) {
      if (!found) return hide()
      target = found
      const node = view.state.doc.nodeAt(found.pos), outer = dom.parentNode.getBoundingClientRect(), r = found.dom.getBoundingClientRect()
      const inside = found.dom.matches(".still[data-side], .row .still"), list = isList(node)
      dom.classList.toggle("inside", inside); dom.classList.toggle("only", inside || node.type === N.diagram && view.state.doc.resolve(found.pos).parent.type === N.diagrams)
      const first = parseFloat(getComputedStyle(found.dom).lineHeight) || 20, pad = parseFloat(getComputedStyle(found.dom).paddingTop) || 0
      const line = node.type === N.still || node.type === N.row ? 26 : Math.min(first, 40)
      dom.style.top = r.top - outer.top + (inside ? 6 : pad + (line - 22) / 2) + "px"
      dom.style.left = (inside ? r.left - outer.left + 6 : r.left - outer.left - (dom.classList.contains("only") ? 24 : 44)) + "px"
      plus.title = list ? app.s.below : app.s.insertBelow; grip.title = app.s.gripHint
      plus.setAttribute("aria-label", plus.title); grip.setAttribute("aria-label", grip.title)
      dom.classList.add("on")
    }

    const move = e => {
      if (dragging || e.buttons || dom.contains(e.target)) return
      show(find(e.clientX, e.clientY, e.target))
    }
    const area = view.dom.parentNode
    area.addEventListener("mousemove", move)
    area.addEventListener("mouseleave", hide)
    grip.addEventListener("click", () => { if (target) menu(blockMenu(view, target.pos)) })
    // The mouse is followed here and not by the system's drag and drop, whose events reach a page in this app late or all at once.
    // Where the block would land is shown in the shape it would have there.
    const mark = h("div", { class: "landing" }, h("span"))
    area.append(mark)
    let ghost = null, scroll = null

    const press = e => {
      if (e.button || e.ctrlKey || e.target.closest?.("button, .pin, .told")) return
      const still = e.target.closest?.(".picture")?.closest(".still"), found = grip.contains(e.target) ? target : still && view.dom.contains(still) ? find(e.clientX, e.clientY, still.querySelector(".picture")) : null
      if (!found) return
      e.preventDefault()
      held = { ...found, x: e.clientX, y: e.clientY }
      if (still) C.pick(view, held.pos)
    }
    // The editor would take a changed class for something written, and draw the block anew.
    const look = (block, on) => { view.domObserver.stop(); block.classList.toggle("lifted", on); view.domObserver.start() }
    const lift = () => {
      dragging = true
      const picture = held.dom.querySelector(":scope > .picture"), r = (picture ?? held.dom).getBoundingClientRect()
      const copy = picture ? h("div", { class: "picture" }, picture.querySelector("img").cloneNode()) : held.dom.cloneNode(true)
      copy.classList.remove("ProseMirror-selectednode", "here")
      ghost = view.dom.cloneNode(false)
      ghost.removeAttribute("contenteditable"); ghost.removeAttribute("id"); ghost.classList.add("ghost"); ghost.style.width = (picture ? Math.min(r.width, 170) : r.width) + "px"
      ghost.append(copy); document.body.append(ghost)
      look(held.dom, true); document.body.classList.add("dragging")
      hide()
      scroll = setInterval(() => { const by = held.y < 60 ? -12 : held.y > innerHeight - 60 ? 12 : 0; if (by) { scrollBy(0, by); aim() } }, 16)
    }
    const aim = () => {
      ghost.style.left = held.x + 12 + "px"; ghost.style.top = held.y + 12 + "px"
      place = landing(view, held.pos, held.x, held.y)
      mark.className = place ? "landing on " + place.kind : "landing"
      if (!place) return
      const outer = area.getBoundingClientRect(), { x, y, w, height } = place
      Object.assign(mark.style, { left: x - outer.left + "px", top: y - outer.top + "px", width: w + "px", height: height + "px" })
      mark.firstChild.textContent = view.state.doc.nodeAt(held.pos).type === N.still ? app.s[{ line: "alone", side: "beside", next: "together" }[place.kind]] : ""
    }
    const drag = e => {
      if (!held) return
      // Let go where the page could not see it.
      if (!e.buttons) return finish()
      if (!dragging && Math.hypot(e.clientX - held.x, e.clientY - held.y) < 5) return
      if (!dragging) lift()
      held.x = e.clientX; held.y = e.clientY
      e.preventDefault(); aim()
    }
    const finish = () => {
      clearInterval(scroll); ghost?.remove(); if (dragging) look(held.dom, false); document.body.classList.remove("dragging")
      mark.className = "landing"; held = ghost = place = null; dragging = false
    }
    const release = e => {
      if (!held) return
      const [from, to, moved] = [held.pos, place, dragging]
      finish()
      if (!moved) return
      e.preventDefault()
      // A click follows that is not meant as one.
      const swallow = e => { e.stopPropagation(); e.preventDefault() }
      addEventListener("click", swallow, { capture: true, once: true }); setTimeout(() => removeEventListener("click", swallow, true))
      if (to) C.land(view, from, to)
    }
    const escape = e => { if (e.key === "Escape" && dragging) { e.preventDefault(); e.stopPropagation(); finish() } }
    area.addEventListener("mousedown", press, true)
    addEventListener("mousemove", drag); addEventListener("mouseup", release); addEventListener("blur", finish); addEventListener("keydown", escape, true)
    return {
      // What is held may be somewhere else now.
      update: (v, old) => { if (!v.state.doc.eq(old.doc)) { hide(); if (held) finish() } },
      destroy: () => { finish(); dom.remove(); area.removeEventListener("mousemove", move); area.removeEventListener("mouseleave", hide); mark.remove(); area.removeEventListener("mousedown", press, true); removeEventListener("mousemove", drag); removeEventListener("mouseup", release); removeEventListener("blur", finish); removeEventListener("keydown", escape, true) },
    }
  },
})

// MARK: The edges of tables and diagrams, where they grow

export const edges = new Plugin({
  view(view) {
    const area = view.dom.parentNode
    let target = null
    const grow = isRow => () => {
      if (!target?.isConnected) return
      if (target.matches("table")) {
        const pos = view.posAtDOM(target.querySelector("tr"), 0) - 2
        if (view.state.doc.nodeAt(pos)?.type === N.table) C.addLine(view, C.tableRect(view.state.doc, pos), isRow)
      } else {
        const pos = view.posAtDOM(target.querySelector(".drawing"), 0) - 1, node = view.state.doc.nodeAt(pos)
        if (node?.type === N.diagram) C.addItem(view, pos + node.nodeSize - 1 - node.lastChild.nodeSize, false)
      }
      hide()
    }
    const row = button("edge below", app.s.addRow, grow(true), icon("plus", 11)), column = button("edge beside", app.s.addColumn, grow(false), icon("plus", 11))
    area.append(row, column)
    const hide = () => { target = null; row.classList.remove("on"); column.classList.remove("on") }
    const place = (dom, x, y, w, hgt) => { Object.assign(dom.style, { left: x + "px", top: y + "px", width: w + "px", height: hgt + "px" }); dom.classList.add("on") }
    const move = e => {
      if (e.buttons) return hide()
      if (row.contains(e.target) || column.contains(e.target)) return
      const found = e.target.closest?.("table") ?? e.target.closest?.(".diagram.timeline .scroller, .diagram.bars .scroller")
      if (!found || found.closest(".suggestion")) {
        const r = target?.getBoundingClientRect()
        // On the way to them.
        if (!r || e.clientX < r.left || e.clientX > r.right + 20 || e.clientY < r.top || e.clientY > r.bottom + 18) hide()
        return
      }
      target = found
      const outer = area.getBoundingClientRect(), r = found.getBoundingClientRect(), isTable = found.matches("table")
      place(row, r.left - outer.left, r.bottom - outer.top + 1, r.width, isTable ? 14 : 12)
      if (isTable) place(column, r.right - outer.left + 2, r.top - outer.top, 14, r.height); else column.classList.remove("on")
    }
    area.addEventListener("mousemove", move); area.addEventListener("mouseleave", hide)
    return { update: (v, old) => { if (!v.state.doc.eq(old.doc)) hide() }, destroy: () => { row.remove(); column.remove(); area.removeEventListener("mousemove", move); area.removeEventListener("mouseleave", hide) } }
  },
})

// MARK: The bar above selected words

/// A comment that is being written: the words it is about, and what it says.
let noting = null
/// Takes it over as it is, before the notes are saved or left.
export let keepNote = () => {}
export const bubble = new Plugin({
  // The words may move meanwhile, for instance when the AI has marked a picture above them.
  state: { init: () => null, apply(tr) {
    if (!noting || !tr.docChanged) return null
    const from = tr.mapping.map(noting.from, 1), to = tr.mapping.map(noting.to, -1)
    Object.assign(noting, { from, to: Math.max(from, to) })
    return null
  } },
  view(view) {
    noting = null
    const dom = h("div", { class: "bubble", contenteditable: "false" })
    view.dom.parentNode.append(dom)
    /// `linking` while an address is written.
    let linking = false, pressed = false
    const { bold, italic, mono: code, link, marker } = view.state.schema.marks
    const has = mark => { const { from, to } = view.state.selection; return view.state.doc.rangeHasMark(from, to, mark) }
    const toggle = mark => () => { const { from, to } = view.state.selection; view.dispatch(has(mark) ? view.state.tr.removeMark(from, to, mark) : view.state.tr.addMark(from, to, mark.create())); view.focus() }
    const address = () => { let found = ""; const { from, to } = view.state.selection; view.state.doc.nodesBetween(from, to, n => { found ||= link.isInSet(n.marks)?.attrs.href ?? "" }); return found }
    function setLink(value) {
      const { from, to } = view.state.selection, tr = view.state.tr.removeMark(from, to, link)
      let href = value.trim()
      if (href && !/^[a-z]+:/i.test(href)) href = "https://" + href
      linking = false
      if (/^(https?|mailto):/i.test(href)) tr.addMark(from, to, link.create({ href }))
      view.dispatch(tr); view.focus()
    }
    /// The marked words around the cursor.
    function passage() {
      const { $head } = view.state.selection, parent = $head.parent
      if (!parent.isTextblock) return null
      const parts = [], start = $head.start()
      parent.forEach((n, offset) => {
        const mark = marker.isInSet(n.marks), last = parts.at(-1), from = start + offset, to = from + n.nodeSize
        if (mark && last?.to === from && last.mark.eq(mark)) last.to = to; else if (mark) parts.push({ mark, from, to })
      })
      const found = parts.find(p => p.from < $head.pos && $head.pos < p.to)
      return found ? { from: found.from, to: found.to, note: found.mark.attrs.note } : null
    }
    function comment(at) { noting = at; fill(); place(at.from, at.to); dom.classList.add("on") }
    function setNote(value) {
      const { from, to } = noting, tr = view.state.tr
      noting = null
      if (from === to) { view.focus(); return update() }
      tr.removeMark(from, to, marker).addMark(from, to, marker.create({ note: value.trim() }))
      view.dispatch(tr); view.focus(); update()
    }
    keepNote = () => { const input = noting && dom.querySelector("textarea"); if (input && input.value.trim() !== noting.note) setNote(input.value) }
    const noteIn = () => { let note = ""; const { from, to } = view.state.selection; view.state.doc.nodesBetween(from, to, n => { note ||= marker.isInSet(n.marks)?.attrs.note ?? "" }); return note }
    function fill() {
      dom.classList.toggle("wide", !!noting)
      if (noting) {
        const s = app.s, grow = () => { input.style.height = "auto"; input.style.height = Math.min(input.scrollHeight, 160) + "px"; place(noting.from, noting.to) }
        const input = h("textarea", { placeholder: s.commentHint, rows: "1", oninput: () => grow(), onkeydown: e => { e.stopPropagation(); if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); setNote(input.value) } else if (e.key === "Escape") { noting = null; view.focus(); update() } } })
        input.value = noting.note
        dom.replaceChildren(input, button("tool", s.done, () => setNote(input.value), "✓"))
        setTimeout(() => { input.focus(); if (noting) grow() })
        return
      }
      const here = view.state.selection.empty && passage()
      if (here) {
        const s = app.s, clear = () => { view.dispatch(view.state.tr.removeMark(here.from, here.to, marker)); view.focus() }
        dom.replaceChildren(...(here.note ? [h("span", { class: "note" }, here.note)] : []), button("tool", here.note ? s.commentEdit : s.comment, () => comment(here), icon("comment")), button("tool", s.unmark, clear, icon("trash")))
        return
      }
      const s = app.s, on = mark => has(mark) ? "tool on" : "tool"
      if (linking) {
        const input = h("input", { placeholder: s.address, value: address(), onkeydown: e => { e.stopPropagation(); if (e.key === "Enter" && !e.isComposing) { e.preventDefault(); setLink(input.value) } else if (e.key === "Escape") { linking = false; view.focus(); update() } } })
        dom.replaceChildren(input, button("tool", s.done, () => setLink(input.value), "✓"))
        setTimeout(() => input.focus())
      } else {
        dom.replaceChildren(button(on(bold), s.bold, toggle(bold), h("b", {}, "B")), button(on(italic), s.italic, toggle(italic), h("i", {}, "I")), button(on(code), s.codeMark, toggle(code), h("code", {}, "</>")),
          h("span", { class: "gap" }), button(on(marker), s.marker, toggle(marker), icon("marker")), button("tool", s.comment, () => { const { from, to } = view.state.selection; comment({ from, to, note: noteIn() }) }, icon("comment")), h("span", { class: "gap" }),
          button(on(link), s.link, () => { linking = true; fill() }, icon("link")), ...(address() ? [button("tool", s.openLink, () => app.post("link", { url: address() }), "↗")] : []))
      }
    }
    function update() {
      const { selection, doc } = view.state, { from, to, $from, empty } = selection
      if (noting) return place(noting.from, noting.to)
      const here = !pressed && !linking && view.hasFocus() && empty && passage()
      if (here) { fill(); place(here.from, here.to); dom.classList.add("on"); return }
      const allowed = !empty && selection.$from && !(selection instanceof NodeSelection) && $from.parent.isTextblock && $from.parent.type.allowsMarkType(bold) && doc.textBetween(from, to, " ").trim()
      if (!allowed || pressed || (!view.hasFocus() && !linking)) { linking = false; dom.classList.remove("on"); return }
      if (!linking) fill()
      dom.classList.add("on")
      place(from, to)
    }
    function place(from, to) {
      const outer = dom.parentNode.getBoundingClientRect(), a = view.coordsAtPos(from), b = view.coordsAtPos(to, -1), same = Math.abs(a.top - b.top) < 4
      const top = a.top - outer.top - dom.offsetHeight - 6, below = a.top < 44
      dom.style.top = (below ? b.bottom - outer.top + 6 : top) + "px"
      dom.style.left = Math.max(4, Math.min((same ? (a.left + b.left) / 2 : a.left + 60) - outer.left - dom.offsetWidth / 2, outer.width - dom.offsetWidth - 4)) + "px"
    }
    const down = e => { if (!dom.contains(e.target)) { pressed = view.dom.contains(e.target); if (linking) { linking = false } if (noting) setNote(dom.querySelector("textarea").value); update() } }, up = () => { if (pressed) { pressed = false; setTimeout(update) } }
    document.addEventListener("mousedown", down); document.addEventListener("mouseup", up)
    view.dom.addEventListener("blur", () => setTimeout(update)); view.dom.addEventListener("focus", () => setTimeout(update))
    return { update: () => { if (!linking) update() }, destroy: () => { dom.remove(); document.removeEventListener("mousedown", down); document.removeEventListener("mouseup", up) } }
  },
})
