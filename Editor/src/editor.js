import { EditorState, Plugin, Selection, TextSelection } from "prosemirror-state"
import { EditorView } from "prosemirror-view"
import { DOMSerializer, Node, Fragment } from "prosemirror-model"
import { keymap } from "prosemirror-keymap"
import { baseKeymap, toggleMark, chainCommands } from "prosemirror-commands"
import { history, undo, redo, undoDepth, redoDepth } from "prosemirror-history"
import { inputRules, InputRule } from "prosemirror-inputrules"
import { dropCursor } from "prosemirror-dropcursor"
import { gapCursor, GapCursor } from "prosemirror-gapcursor"
import { tableEditing, isInTable } from "prosemirror-tables"
import { schema, N, M } from "./schema.js"
import * as C from "./commands.js"
import { app, h, button, icon, nodeViews, looks, names, ai, setStates, handle, edges, bubble, diagramTools, markTools, setMarking, keepNote, chose, menu, insertions, placeOf, contextMenu, dropPlace } from "./parts.js"

let view = null, timer = null, generation = 0
app.can = {}
app.post = (type, data = {}) => window.webkit?.messageHandlers.omni.postMessage({ type, ...data })

// MARK: Keys and shortcuts while typing

const enter = chainCommands(C.enter)
const brk = (state, dispatch) => {
  if (isInTable(state)) return true
  if (!state.selection.$from.parent.type.contentMatch.matchType(N.br)) return false
  dispatch(state.tr.deleteSelection().replaceSelectionWith(N.br.create()).scrollIntoView()); return true
}
// Between blocks there is a place to write only where a paragraph can stand; anywhere else typing would tear a diagram or a part in two.
const canStand = GapCursor.valid
GapCursor.valid = $pos => canStand($pos) && $pos.parent.contentMatchAt($pos.index()).defaultType === N.paragraph

// Every way of replacing a selection, by key, paste, cut or drag, comes through here.
const replace = TextSelection.prototype.replace
TextSelection.prototype.replace = function (tr, content) {
  if (!C.isAcross(this)) return replace.call(this, tr, content)
  C.erase(tr, this)
  if (content?.size) tr.selection.replace(tr, content)
}
/// Typed text would replace the places themselves, so the selection goes first.
const clear = v => { if (C.isAcross(v.state.selection)) v.dispatch(v.state.tr.deleteSelection()) }

/// An arrow leaves a selection at its own end first.
const leave = end => (state, dispatch) => {
  const { selection } = state
  if (!(selection instanceof TextSelection) || selection.empty) return false
  dispatch?.(state.tr.setSelection(TextSelection.create(state.doc, selection[end])).scrollIntoView())
  return true
}
const keys = keymap({
  ArrowLeft: leave("from"), ArrowRight: leave("to"),
  Enter: enter, "Shift-Enter": chainCommands(brk, enter), Backspace: C.backspace, Tab: C.tab(false), "Shift-Tab": C.tab(true), "Mod-a": C.selectAll,
  "Mod-b": toggleMark(M.bold), "Mod-i": toggleMark(M.italic), "Mod-e": toggleMark(M.mono), "Shift-Mod-h": toggleMark(M.marker), "Mod-z": undo, "Shift-Mod-z": redo, "Mod-y": redo,
  Escape: (_, __, v) => { const large = document.querySelector(".diagram.large"); if (large) { large.querySelector(".bar .tool:last-child").click(); return true } v.dom.blur(); return true },
})
const becomes = (pattern, style) => new InputRule(pattern, (state, match, from, to) => {
  const $from = state.doc.resolve(from), node = $from.parent
  if (node.type !== N.paragraph || ![N.section, N.overview].includes($from.node(-1)?.type)) return null
  const pos = $from.before(), content = node.content.cut(to - $from.start()), p = N.paragraph.create(null, content)
  const made = { heading: () => N.heading.create({ level: match[1]?.length === 1 ? 2 : 3 }, content), bullet: () => N.item.create(null, content), number: () => N.item.create({ numbered: true, n: +match[1] }, content), quote: () => N.quote.create(null, p), code: () => N.code.create() }[style]()
  const tr = state.tr.replaceWith(pos, pos + node.nodeSize, made)
  return tr.setSelection(Selection.near(tr.doc.resolve(pos + 1)))
})
const wraps = (pattern, mark) => new InputRule(pattern, (state, match, from, to) => {
  if (!state.selection.$from.parent.type.allowsMarkType(mark)) return null
  const lead = match[0].length - match[0].trimStart().length
  return state.tr.replaceWith(from + lead, to, schema.text(match[1], [mark.create()])).removeStoredMark(mark)
})
const rules = inputRules({ rules: [becomes(/^\s*[-*•]\s$/, "bullet"), becomes(/^(\d{1,3})[.)、]\s$/, "number"), becomes(/^(#{1,4})\s$/, "heading"), becomes(/^[>》]\s$/, "quote"), becomes(/^```$/, "code"),
  wraps(/(?:^|\s)\*\*([^*\s](?:[^*]*[^*\s])?)\*\*$/, M.bold), wraps(/(?:^|\s)`([^`]+)`$/, M.mono)] })

/// "/" in an empty paragraph opens what can be put there.
const slash = new Plugin({ props: { handleTextInput(v, from, to, text) {
  const { $from } = v.state.selection, node = $from.parent
  if ((text !== "/" && text !== "、") || node.type !== N.paragraph || node.content.size || ![N.section, N.overview].includes($from.node(-1)?.type)) return false
  const { left, bottom } = v.coordsAtPos($from.pos)
  menu([...insertions(v, $from.before(), node.nodeSize), "-", { title: app.s.typeSlash, run: () => { v.dispatch(v.state.tr.insertText(text)); v.focus() } }], { x: left, y: bottom + 4 })
  return true
} } })

// MARK: To and from the app

function send() {
  if (timer === null) return
  clearTimeout(timer); timer = null
  app.post("change", { doc: JSON.stringify(view.state.doc.toJSON()), generation })
}
app.flush = send

function dispatch(tr) {
  view.updateState(view.state.apply(tr))
  if (!tr.docChanged) return
  clearTimeout(timer); timer = setTimeout(send, 150)
  app.post("undo", { can: undoDepth(view.state) > 0 })
}

const create = doc => EditorState.create({ doc, plugins: [slash, rules, keys, keymap({ ...baseKeymap, Enter: enter }), history({ newGroupDelay: 600 }), names, looks, ai, tableEditing(), dropCursor({ color: "var(--ink)", width: 3 }), gapCursor(), diagramTools, markTools, handle, edges, bubble] })

/// The notes of the video, also when they were made again.
function setDoc(json, number) {
  const state = create(Node.fromJSON(schema, json))
  clearTimeout(timer); timer = null
  generation = number
  if (view) view.updateState(state)
  else view = new EditorView(document.getElementById("page"), { state, nodeViews, dispatchTransaction: dispatch, handleClick, handleDOMEvents: { blur: () => { send() }, compositionstart: v => { clear(v) } },
    handleTextInput: (v, from, to, text) => { if (!C.isAcross(v.state.selection)) return false; clear(v); v.dispatch(v.state.tr.insertText(text).scrollIntoView()); return true },
    attributes: { spellcheck: "false", role: "textbox", "aria-multiline": "true" }, transformPasted: (slice, v) => v.dragging ? slice : C.wholeOnly(slice), transformPastedHTML: html => html.replace(/<img[^>]*>/gi, "") })
  app.post("undo", { can: false })
}

/// A still or diagram from the app: where it was asked for, or at the end of the part.
function insert(json, id, isCapture) {
  const node = Node.fromJSON(schema, json)
  let end = null
  view.state.doc.forEach((part, pos) => { if (id ? part.type === N.section && part.attrs.id === id : part.type === N.diagrams) end = pos + part.nodeSize - 1 })
  if (end === null) return
  let at = isCapture ? null : placeOf(view, id ?? "")
  const $at = at != null && at <= view.state.doc.content.size ? view.state.doc.resolve(at) : null
  if (!$at?.parent.canReplaceWith($at.index(), $at.index(), node.type)) at = end
  const next = view.state.doc.nodeAt(at), last = view.state.doc.resolve(at).nodeBefore, isBlank = n => n?.type === N.paragraph && !n.content.size
  const tr = view.state.tr
  if (isBlank(next)) tr.replaceWith(at, at + next.nodeSize, node); else if (at === end && isBlank(last)) tr.replaceWith(at - last.nodeSize, at, node); else tr.insert(at, node)
  view.dispatch(dropPlace(tr, id ?? ""))
  // A picture taken beside the video lands wherever its moment is described; show where, unless one is writing.
  if (isCapture && !view.hasFocus()) document.querySelector(`.still img[src$="${CSS.escape(encodeURIComponent(node.attrs.id))}"]`)?.closest(".still").scrollIntoView({ block: "center", behavior: "smooth" })
}

function handleClick(v, pos, event) {
  const link = event.target.closest?.("a[href]")
  if (link && event.metaKey) { app.post("link", { url: link.getAttribute("href") }); return true }
  // Beside the caption of a picture there is nothing to write.
  return false
}

// MARK: Suggestions of the AI and what it is doing

app.stateView = (v, state) => {
  const s = app.s, key = state.section
  if (state.kind === "drawing" || state.kind === "writing") return h("div", { class: "widget busy" }, h("span", { class: "spinner" }), state.kind === "drawing" ? s.drawing : s.writing)
  if (state.kind === "error") return h("div", { class: "widget error" }, h("span", {}, state.text), button("tool", s.dismiss, () => app.post("dismiss", { section: key }), icon("close", 11)))
  const nodes = state.nodes.map(n => Node.fromJSON(schema, n)), box = h("div", { class: "suggestion" })
  box.append(DOMSerializer.fromSchema(schema).serializeFragment(Fragment.from(nodes.filter(n => n.type.isInGroup("words")))))
  box.querySelectorAll(".item.numbered").forEach(item => { item.dataset.n = JSON.parse(item.dataset.attrs).n + "." })
  return h("div", { class: "widget suggest" }, h("div", { class: "head" }, s.suggestion), box, h("div", { class: "actions" },
    button("main", s.accept, () => { accept(key, nodes); app.post("dismiss", { section: key }) }, s.accept), button("plain", s.discard, () => app.post("dismiss", { section: key }), s.discard)))
}

/// What the AI pointed out in a still, in place of what was there.
function annotate(id, marks) {
  let at = null
  view.state.doc.descendants((n, pos) => { if (n.type === N.still && n.attrs.id === id) at ??= pos; return at === null && !n.isTextblock })
  if (at !== null) C.setMarks(view, at, marks.map(m => Node.fromJSON(schema, m)))
}

/// Pictures and diagrams a suggestion leaves out stay, below the text.
function accept(key, nodes) {
  let tr = null
  const ref = n => n.type.name + n.attrs.id
  view.state.doc.forEach((part, pos) => {
    if (part.type === N.section ? part.attrs.id !== key : part.type !== N.overview || key !== "overview") return
    const kept = [], named = new Set()
    nodes.forEach(n => { if (n.type.isInGroup("object")) named.add(ref(n)); n.descendants?.(c => { if (c.type.isInGroup("object")) named.add(ref(c)) }) })
    part.descendants(n => { if (n.type.isInGroup("object") && !named.has(ref(n))) kept.push(n) })
    const start = pos + 1 + (part.type === N.section ? part.child(0).nodeSize : 0)
    tr = view.state.tr.replaceWith(start, pos + part.nodeSize - 1, [...nodes, ...kept])
  })
  if (tr) view.dispatch(tr)
}

// MARK: The head, which is not part of the text

function setHeader({ title, kind, length, tags }) {
  const s = app.s, row = h("div", { class: "tags" }, h("span", { class: "fact" }, kind), h("span", { class: "fact" }, length))
  tags.forEach(tag => row.append(h("span", { class: "tag" }, tag, button("x", s.removeTag, () => app.post("removeTag", { tag }), icon("close", 9)))))
  row.append(button("add", s.addTag, () => {
    const input = h("input", { class: "newtag", placeholder: s.tag, onkeydown: e => { if (e.isComposing) return; if (e.key === "Enter") input.blur(); if (e.key === "Escape") { input.value = ""; input.blur() } }, onblur: () => { const tag = input.value.trim(); if (tag) app.post("addTag", { tag }); input.replaceWith(add) } })
    const add = row.lastChild; add.replaceWith(input); input.focus()
  }, icon("plus", 11)))
  document.getElementById("header").replaceChildren(h("h1", {}, title), row)
}

/// What depends on the kind of video, which is known only when the notes are written.
function setLook(numbered, highlights) {
  document.body.classList.toggle("numbered", numbered)
  document.documentElement.style.setProperty("--highlights", JSON.stringify(highlights))
}

let active = null
function setActive(id, scrolls, animated = true) {
  if (id !== active) { active = id; document.querySelectorAll(".section.active").forEach(e => e.classList.remove("active")) }
  const dom = id && document.querySelector(`.section[data-id="${CSS.escape(id)}"]`)
  if (!dom) return
  dom.classList.add("active")
  // What is being written or dragged stays where it is.
  if (scrolls && !(view?.hasFocus()) && !document.body.matches(".dragging, .covered")) scrollTo({ top: dom.getBoundingClientRect().top + scrollY - innerHeight * 0.08, behavior: animated ? "smooth" : "instant" })
}

window.omni = {
  start({ strings, numbered, header, doc, can, generation }) {
    app.s = strings; app.can = can; setLook(numbered, strings.highlights)
    document.documentElement.style.setProperty("--tasks", JSON.stringify(strings.tasks))
    if (header) setHeader(header)
    setDoc(doc, generation)
  },
  setDoc, setHeader, setLook, setActive, chose, insert, setCan: can => { app.can = can }, states: states => setStates(view, states), marking: setMarking, annotate,
  undo: () => undo(view.state, view.dispatch, view), flush: () => { keepNote(); send() },
  get view() { return view },
}
// Anything that takes the keyboard, also the fields for tags and links.
let writing = false
const focused = () => { const on = document.hasFocus() && document.activeElement !== document.body && document.activeElement?.tagName !== "BUTTON"; if (on !== writing) app.post("focus", { on: writing = on }) }
for (const type of ["focusin", "focusout", "focus", "blur"]) addEventListener(type, () => setTimeout(focused), true)
addEventListener("contextmenu", e => { if (view) contextMenu(view, e) })
addEventListener("dragover", e => e.preventDefault())
addEventListener("drop", e => { if (!view?.dom.contains(e.target)) e.preventDefault() })
app.post("ready")
