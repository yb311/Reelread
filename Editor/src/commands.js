import { Fragment, Slice } from "prosemirror-model"
import { Selection, TextSelection, NodeSelection } from "prosemirror-state"
import { splitBlock } from "prosemirror-commands"
import { addRow, addColumn, removeRow, removeColumn, selectedRect, goToNextCell, isInTable, TableMap, deleteTable } from "prosemirror-tables"
import { schema, N } from "./schema.js"

export const uuid = () => crypto.randomUUID().toUpperCase()
const text = s => s ? schema.text(s) : null
const isEmpty = node => node.content.size === 0

/// The innermost of the given nodes around the cursor.
export function around($pos, ...types) {
  for (let d = $pos.depth; d > 0; d--) if (types.includes($pos.node(d).type)) return { node: $pos.node(d), pos: $pos.before(d), depth: d }
  return null
}

const cursorIn = (tr, pos, end = false) => tr.setSelection(Selection.near(tr.doc.resolve(pos), end ? -1 : 1))
export const go = (view, tr) => { view.dispatch(tr.scrollIntoView()); view.focus() }

// MARK: Blocks

export const newTable = () => N.table.create(null, [0, 1].map(r => N.table_row.create(null, [0, 1].map(() => N.table_cell.create(null, N.paragraph.create())))))
export const newBlock = {
  paragraph: () => N.paragraph.create(),
  heading: () => N.heading.create({ level: 3 }),
  bullet: () => N.item.create(),
  number: () => N.item.create({ numbered: true, n: 1 }),
  quote: () => N.quote.create(null, N.paragraph.create()),
  box: () => N.callout.create(null, [N.ctitle.create(), N.paragraph.create()]),
  code: () => N.code.create(),
  table: newTable,
}

/// Puts a block at `pos` with the cursor in it. An empty paragraph there gives way to it.
export function insertBlock(view, pos, node, replaces = 0) {
  const tr = view.state.tr.replaceWith(pos, pos + replaces, node)
  go(view, cursorIn(tr, pos + 1))
}

export function styleOf(node) {
  if (node.type === N.item) return node.attrs.numbered ? "number" : "bullet"
  return { paragraph: "paragraph", heading: "heading", quote: "quote", callout: "box" }[node.type.name] ?? null
}

/// The words of a block, whatever holds them.
function words(node) {
  if (node.isTextblock) return node.content
  let out = Fragment.empty
  node.forEach(child => { if (child.type === N.paragraph) out = (out.size ? out.addToEnd(N.br.create()) : out).append(child.content) })
  return out
}

export function turnInto(view, pos, style, offset) {
  const node = view.state.doc.nodeAt(pos)
  if (!node || styleOf(node) === style) return
  const content = words(node), p = N.paragraph.create(null, content)
  // Only paragraphs have lines. In a list each becomes an item.
  const lines = [Fragment.empty]
  content.forEach(child => { if (child.type === N.br) lines.push(Fragment.empty); else lines[lines.length - 1] = lines.at(-1).addToEnd(child) })
  const made = { paragraph: () => p, heading: () => N.heading.create({ level: 3 }, lines.reduce((a, b) => a.addToEnd(schema.text(" ")).append(b))), bullet: () => lines.map(l => N.item.create(null, l)),
    number: () => lines.map((l, i) => N.item.create({ numbered: true, n: i + 1 }, l)), quote: () => N.quote.create(null, p), box: () => N.callout.create(null, [N.ctitle.create(), p]) }[style]()
  const tr = view.state.tr.replaceWith(pos, pos + node.nodeSize, made)
  const start = pos + (style === "quote" ? 2 : style === "box" ? 4 : 1)
  tr.setSelection(Selection.near(tr.doc.resolve(Math.min(start + (offset ?? content.size), start + content.size)), -1))
  go(view, tr)
}

/// The blocks a piece can stand between: those of its section, and on into the next one.
export function moveBlock(view, pos, down) {
  const { doc } = view.state, $pos = doc.resolve(pos), node = $pos.nodeAfter, parent = $pos.parent, i = $pos.index()
  const target = moveTarget(doc, pos, down)
  if (target === null) return
  const tr = view.state.tr
  // Something has to stay in a section.
  const isLast = parent.childCount === (parent.type === N.section ? 2 : 1) && ![N.highlights, N.tasks, N.diagrams].includes(parent.type)
  if (isLast) tr.replaceWith(pos, pos + node.nodeSize, N.paragraph.create()); else tr.delete(pos, pos + node.nodeSize)
  const at = tr.mapping.map(target)
  tr.insert(at, node)
  if (node.isTextblock || node.type === N.quote || node.type === N.callout) cursorIn(tr, at + 1); else tr.setSelection(NodeSelection.create(tr.doc, at))
  go(view, tr)
}

/// Selects the block at `pos`, without a step to undo. Undoing what is done next comes back to it.
export function pick(view, pos) {
  const { tr } = view.state
  if (view.state.doc.nodeAt(pos).type.isInGroup("object")) tr.setSelection(NodeSelection.create(tr.doc, pos)); else cursorIn(tr, pos + 1)
  view.dispatch(tr); view.focus()
}

/// Puts a block where it was dropped: `line` between blocks, `side` to the right of the text at `pos`, `next` before or after the picture at `pos`.
export function land(view, from, { kind, pos, after }) {
  pick(view, from)
  const { doc, tr } = view.state, $from = doc.resolve(from), old = $from.nodeAfter, parent = $from.parent
  const node = old.type === N.still ? old.type.create({ ...old.attrs, side: kind === "side" }, old.content) : old
  // Something has to stay in a section.
  if (!parent.canReplace($from.index(), $from.index() + 1) || parent.type === N.section && parent.childCount === 2) tr.replaceWith(from, from + old.nodeSize, parent.type === N.row ? [] : N.paragraph.create())
  else tr.delete(from, from + old.nodeSize)
  let at = tr.mapping.map(pos, 1)
  if (kind === "next") {
    const other = tr.doc.nodeAt(at)
    if (tr.doc.resolve(at).parent.type === N.row) tr.insert(at += after ? other.nodeSize : 0, node)
    else {
      const still = other.type.create({ ...other.attrs, side: false }, other.content)
      tr.replaceWith(at, at + other.nodeSize, N.row.create(null, after ? [still, node] : [node, still]))
      at += after ? 1 + still.nodeSize : 1
    }
  } else tr.insert(at, node)
  if (node.type.isInGroup("object")) tr.setSelection(NodeSelection.create(tr.doc, at)); else cursorIn(tr, at + 1)
  go(view, tr)
}

export function moveTarget(doc, pos, down) {
  const $pos = doc.resolve(pos), node = $pos.nodeAfter, parent = $pos.parent, i = $pos.index()
  if (!node) return null
  const first = parent.type === N.section ? 1 : 0
  if (down && i + 1 < parent.childCount) return pos + node.nodeSize + parent.child(i + 1).nodeSize
  if (!down && i > first) return pos - parent.child(i - 1).nodeSize
  if (parent.type === N.row) return down ? $pos.after() : $pos.before()
  if (parent.type === N.highlights || parent.type === N.tasks) return null
  // Out of this part, into the next that takes it.
  let found = null
  doc.forEach((part, start) => {
    if (part === parent && $pos.before() === start) return
    const after = start > pos
    if (after !== down) return
    const at = down ? (part.type === N.section ? 1 : 0) : part.childCount, takes = part.canReplaceWith(at, at, node.type)
    if (!takes || (down && found !== null)) return
    let p = start + 1
    for (let n = 0; n < at; n++) p += part.child(n).nodeSize
    found = p
  })
  return found
}

export function removeBlock(view, pos) {
  const $pos = view.state.doc.resolve(pos), node = $pos.nodeAfter, tr = view.state.tr, parent = $pos.parent
  if (!node) return
  if ($pos.depth && parent.canReplace($pos.index(), $pos.index() + 1)) tr.delete(pos, pos + node.nodeSize)
  else if (parent.type === N.row) tr.delete($pos.before(), $pos.after())
  else tr.replaceWith(pos, pos + node.nodeSize, N.paragraph.create())
  view.dispatch(tr); view.focus()
}

// MARK: What is pointed out in a picture

/// Adds a mark to the still at `pos`, or puts `marks` in the place of all.
export function addMark(view, pos, kind) {
  const still = view.state.doc.nodeAt(pos), at = pos + still.nodeSize - 1, n = (still.childCount - 2) % 4 * .06
  const shape = kind === "box" ? { x: .3 + n, y: .3 + n, w: .4, h: .4 } : { x: .25 + n, y: .75 - n, w: .22, h: -.22 }
  const tr = view.state.tr.insert(at, N.pmark.create({ kind, ...shape }))
  go(view, tr.setSelection(TextSelection.create(tr.doc, at + 1)))
}
export function setMarks(view, pos, marks) {
  const still = view.state.doc.nodeAt(pos), from = pos + 1 + still.child(0).nodeSize + still.child(1).nodeSize
  view.dispatch(view.state.tr.replaceWith(from, pos + still.nodeSize - 1, marks))
}
export const markAt = (doc, pos, i) => { let at = pos + 1; for (let n = 0; n < i + 2; n++) at += doc.nodeAt(pos).child(n).nodeSize; return at }

// MARK: Diagrams

const newItem = (label = "", mark = "", children) =>
  N.ditem.create({ id: null, time: null }, [N.dmark.create(null, text(mark)), N.dbox.create(null, [N.dlabel.create(null, text(label)), N.ddetail.create()]), ...(children ? [N.dchildren.create(null, children)] : [])])

export function newDiagram(kind, s) {
  const item = n => s.item.replace("%d", n)
  const cell = t => N.table_cell.create(null, N.paragraph.create(null, text(t)))
  const row = cells => N.table_row.create(null, cells.map(cell))
  const body = {
    timeline: () => [newItem(item(1)), newItem(item(2))],
    bars: () => [newItem(item(1), "1"), newItem(item(2), "2")],
    mindmap: () => [newItem(s.topic, "", [newItem(item(1)), newItem(item(2))])],
    flow: () => [newItem(item(1), "", [newItem(item(2))])],
    comparison: () => [N.table.create(null, [row([s.name, s.column.replace("%d", 1), s.column.replace("%d", 2)]), row([item(1), "", ""]), row([item(2), "", ""])])],
  }[kind]()
  return N.diagram.create({ id: uuid(), kind }, [N.dtitle.create(), ...body])
}

const isTree = kind => kind === "mindmap" || kind === "flow"
/// Position of the label of the item that begins at `pos`.
const labelAt = (doc, pos) => pos + 1 + doc.nodeAt(pos).child(0).nodeSize + 2

export function current(state) {
  const diagram = around(state.selection.$head, N.diagram)
  return diagram && { diagram, item: around(state.selection.$head, N.ditem) }
}

export function addItem(view, pos, below) {
  const { doc, tr } = view.state, node = doc.nodeAt(pos), diagram = around(doc.resolve(pos + 1), N.diagram), made = newItem("", diagram.node.attrs.kind === "bars" ? "0" : "")
  let at
  if (!below) { at = pos + node.nodeSize; tr.insert(at, made) }
  else if (node.childCount > 2) { at = pos + node.nodeSize - 2; tr.insert(at, made) }
  else { at = pos + node.nodeSize; tr.insert(at - 1, N.dchildren.create(null, made)) }
  go(view, tr.setSelection(TextSelection.create(tr.doc, labelAt(tr.doc, at))))
}

/// A root cannot have one beside it.
export const isRoot = (doc, pos) => { const $pos = doc.resolve(pos); return $pos.parent.type === N.diagram && isTree($pos.parent.attrs.kind) }

function takeOut(tr, pos) {
  const $pos = tr.doc.resolve(pos), node = $pos.nodeAfter
  // The last one below another takes the list with it.
  if ($pos.parent.type === N.dchildren && $pos.parent.childCount === 1) tr.delete($pos.before(), $pos.after())
  else tr.delete(pos, pos + node.nodeSize)
  return node
}

export function canRemoveItem(doc, pos) {
  const $pos = doc.resolve(pos)
  return !isRoot(doc, pos) && !($pos.parent.type === N.diagram && $pos.parent.childCount <= 2)
}

export function removeItem(view, pos) {
  const { doc, tr } = view.state
  if (!canRemoveItem(doc, pos)) return false
  takeOut(tr, pos)
  // To the name of the one before.
  let label = null
  tr.doc.nodesBetween(0, Math.min(pos, tr.doc.content.size), (node, at) => { if (node.type === N.dlabel && at < pos) label = at + 1 + node.content.size })
  go(view, tr.setSelection(TextSelection.create(tr.doc, label)))
  return true
}

export function itemMove(doc, pos, way) {
  const $pos = doc.resolve(pos), i = $pos.index(), parent = $pos.parent, first = parent.type === N.diagram ? 1 : 0
  if (isRoot(doc, pos)) return null
  if (way === "up") return i > first ? pos - parent.child(i - 1).nodeSize : null
  if (way === "down") return i + 1 < parent.childCount ? pos + $pos.nodeAfter.nodeSize + parent.child(i + 1).nodeSize : null
  if (way === "out") { const outer = $pos.parent.type === N.dchildren ? $pos.before($pos.depth - 1) : null; return outer !== null && !isRoot(doc, outer) ? outer + doc.nodeAt(outer).nodeSize : null }
  return null
}

export function moveItem(view, pos, way) {
  const target = itemMove(view.state.doc, pos, way)
  if (target === null) return false
  const tr = view.state.tr, offset = view.state.selection.head - pos, node = takeOut(tr, pos), at = tr.mapping.map(target)
  tr.insert(at, node)
  const head = at + offset
  tr.setSelection(offset > 0 && offset < node.nodeSize ? Selection.near(tr.doc.resolve(head)) : TextSelection.create(tr.doc, labelAt(tr.doc, at)))
  go(view, tr)
  return true
}

/// Puts an item below the one before it.
function nest(view, pos) {
  const above = view.state.doc.resolve(pos).nodeBefore
  if (above?.type !== N.ditem) return
  const tr = view.state.tr, node = takeOut(tr, pos)
  const at = above.childCount > 2 ? pos - 2 : pos
  tr.insert(at === pos ? pos - 1 : at, at === pos ? N.dchildren.create(null, node) : node)
  go(view, tr.setSelection(TextSelection.create(tr.doc, labelAt(tr.doc, at))))
}

/// The texts of a diagram in the order they are read.
function fields(diagram) {
  const { kind } = diagram.node.attrs, out = []
  diagram.node.descendants((node, pos, parent) => {
    const at = diagram.pos + 1 + pos
    if (node.type === N.dtitle || node.type === N.dlabel) out.push(at)
    if (node.type === N.dmark && (kind === "timeline" || kind === "bars")) out.push(at)
    if (node.type === N.ddetail && kind === "timeline") out.push(at)
  })
  if (kind === "bars") for (let i = 1; i + 1 < out.length; i += 2) [out[i], out[i + 1]] = [out[i + 1], out[i]]
  return out
}

function step(view, by) {
  const here = current(view.state), list = fields(here.diagram), at = view.state.selection.$head.before(), i = list.indexOf(at) + by
  if (!list[i]) return false
  const node = view.state.doc.nodeAt(list[i])
  go(view, view.state.tr.setSelection(TextSelection.create(view.state.doc, list[i] + 1, list[i] + 1 + node.content.size)))
  return true
}

// MARK: Pasting

const PARTS = [N.section, N.overview, N.highlights, N.tasks, N.diagrams, N.row, N.ditem, N.dbox, N.dchildren, N.table_row, N.table_cell, N.table_header]
const isTablePart = node => [N.table, N.table_row, N.table_cell, N.table_header].includes(node.type)

/// Only whole pictures, diagrams and tables are pasted as such. Of one that was cut through by the selection the words are left, because
/// a part of it cannot stand alone; and a section is not put inside another.
export function wholeOnly(slice) {
  const { content, openStart, openEnd } = slice, only = content.childCount === 1 && content.firstChild
  if (!content.childCount || only && isTablePart(only) && only.type !== N.table) return slice
  // Cells of one table and items of one list are for the table and the list.
  if (only && only.type === N.table && openStart && openEnd) return slice
  if (content.content.every(n => n.type === N.highlight) || content.content.every(n => n.type === N.task) || only && (only.type === N.highlights || only.type === N.tasks)) return slice
  const out = []
  const add = (node, start, end) => {
    if (node.isTextblock) {
      const asIs = [N.paragraph, N.heading, N.item, N.code].includes(node.type), cut = (start > 0 || end > 0) && node.type === N.snippet
      if (asIs || node.type === N.snippet && !cut) out.push(node)
      else if (node.content.size) out.push(node.type === N.stitle ? N.heading.create({ level: 2 }, node.content) : node.type === N.highlight || node.type === N.task ? N.item.create(null, node.content) : N.paragraph.create(null, node.content))
    } else if (node.isInline) out.push(node)
    else if (start > 0 || end > 0 || PARTS.includes(node.type)) node.forEach((child, _, i) => add(child, i === 0 ? start - 1 : 0, i === node.childCount - 1 ? end - 1 : 0))
    else out.push(node)
  }
  content.forEach((node, _, i) => add(node, i === 0 ? openStart : 0, i === content.childCount - 1 ? openEnd : 0))
  if (!out.length) return Slice.empty
  return new Slice(Fragment.from(out), openStart && out[0].isTextblock ? 1 : 0, openEnd && out.at(-1).isTextblock ? 1 : 0)
}

// MARK: Keys

const plain = command => (state, dispatch, view) => command(state, dispatch, view)

/// The closed part a place is in: a diagram's item, a caption, a cell or the whole section.
const frame = $pos => { for (let d = $pos.depth; d > 0; d--) if ($pos.node(d).type.spec.isolating) return $pos.before(d); return -1 }

/// Whether a selection goes from one closed part into another. Sections and the overview hold running text, which can be joined.
export const isAcross = selection => {
  const { $from, $to } = selection, a = frame($from), b = frame($to), doc = $from.doc
  return selection instanceof TextSelection && a !== b && ![a, b].every(at => at >= 0 && [N.section, N.overview].includes(doc.nodeAt(at).type))
}

/// Takes away what is selected across closed parts: whole things go, of the others only the words, so that each part stays what it is.
export function erase(tr, { from, to }) {
  const pieces = []
  tr.doc.nodesBetween(from, to, (node, pos) => {
    const isWhole = pos >= from && pos + node.nodeSize <= to
    if (isWhole || node.isTextblock) pieces.push([pos, isWhole])
    return !isWhole && !node.isTextblock
  })
  const empty = (pos, whole) => {
    const node = tr.doc.nodeAt(pos), $pos = tr.doc.resolve(pos), i = $pos.index()
    if (whole && ![N.table_cell, N.table_header].includes(node.type) && $pos.parent.canReplace(i, i + 1)) tr.delete(pos, pos + node.nodeSize)
    else if (node.isTextblock) { const a = Math.max(from, pos + 1), b = Math.min(to, pos + 1 + node.content.size); if (b > a) tr.delete(a, b) }
    else { const inner = []; node.forEach((_, offset) => inner.push(pos + 1 + offset)); inner.reverse().forEach(at => empty(at, whole)) }
  }
  // From the end, so that the places before stay where they are.
  pieces.reverse().forEach(([pos, whole]) => empty(pos, whole))
  tr.setSelection(Selection.near(tr.doc.resolve(Math.min(from, tr.doc.content.size)), -1))
}

export const enter = plain((state, dispatch, view) => {
  const { $head, $from, $to, empty } = state.selection, node = $head.parent, type = node.type
  if (!view || !$head.parent.isTextblock) return false
  // Across closed parts there is no line to break; what is selected goes, as with any other key.
  if (state.selection instanceof TextSelection && frame($from) !== frame($to)) { dispatch(state.tr.deleteSelection().scrollIntoView()); return true }
  if (type === N.code || type === N.snippet) { dispatch(state.tr.insertText("\n").scrollIntoView()); return true }
  if (isInTable(state)) {
    const rect = selectedRect(state)
    if (rect.bottom < rect.map.height) { const pos = rect.tableStart + rect.map.map[rect.bottom * rect.map.width + rect.left]; go(view, cursorIn(state.tr, pos + 1, false)); return true }
    if (around($head, N.diagram)) { addLine(view, rect, true); return true }
    return exit(view, rect.tableStart - 1)
  }
  const diagram = around($head, N.diagram)
  if (diagram) {
    if (type === N.dtitle) return step(view, 1)
    const item = around($head, N.ditem), kind = diagram.node.attrs.kind
    if (type === N.dlabel && isEmpty(node)) return removeItem(view, item.pos) || true
    if (kind === "bars" && type === N.dlabel) return step(view, 1)
    addItem(view, item.pos, isRoot(state.doc, item.pos))
    return true
  }
  if (type === N.stitle) { const at = $head.after(); go(view, state.doc.nodeAt(at)?.type === N.paragraph && isEmpty(state.doc.nodeAt(at)) ? cursorIn(state.tr, at + 1) : cursorIn(state.tr.insert(at, N.paragraph.create()), at + 1)); return true }
  if (type === N.ctitle) { go(view, cursorIn(state.tr, $head.after() + 1)); return true }
  if (type === N.ptitle) { go(view, cursorIn(state.tr, $head.after() + 1)); return true }
  if (type === N.ptext || type === N.pmark) return exit(view, around($head, N.still).pos)
  if (type === N.highlight || type === N.task) {
    if (isEmpty(node)) { removeBlock(view, $head.before()); return true }
    const tr = state.tr.deleteSelection(), at = tr.selection.from
    tr.split(at, 1, [{ type, attrs: { id: uuid() } }])
    dispatch(tr.scrollIntoView())
    return true
  }
  if (type === N.item) {
    if (isEmpty(node)) { turnInto(view, $head.before(), "paragraph"); return true }
    const tr = state.tr.deleteSelection()
    tr.split(tr.selection.from, 1, [{ type, attrs: { numbered: node.attrs.numbered } }])
    dispatch(tr.scrollIntoView())
    return true
  }
  // An empty line ends a quote or a box.
  const box = around($head, N.quote, N.callout)
  if (box && isEmpty(node) && $head.index(box.depth) === box.node.childCount - 1 && box.node.childCount > (box.node.type === N.callout ? 2 : 1)) {
    const tr = state.tr.delete($head.before(), $head.after()), at = tr.mapping.map(box.pos + box.node.nodeSize)
    go(view, cursorIn(tr.insert(at, N.paragraph.create()), at + 1))
    return true
  }
  return splitBlock(state, dispatch)
})

/// Goes on below a block, in a new paragraph if there is none.
function exit(view, pos) {
  const { doc, tr } = view.state, $pos = doc.resolve(pos)
  const outer = $pos.parent.type === N.row ? $pos.after() : pos + doc.nodeAt(pos).nodeSize, next = doc.nodeAt(outer)
  go(view, next?.type === N.paragraph && isEmpty(next) ? cursorIn(tr, outer + 1) : cursorIn(tr.insert(outer, N.paragraph.create()), outer + 1))
  return true
}

export const backspace = plain((state, dispatch, view) => {
  const { $head, empty } = state.selection, node = $head.parent
  if (!empty || !view || $head.parentOffset > 0 || !node.isTextblock) return false
  const at = $head.before()
  if (node.type === N.item || node.type === N.heading) { turnInto(view, at, "paragraph", 0); return true }
  if ((node.type === N.highlight || node.type === N.task)) {
    if (!isEmpty(node)) return true
    const tr = state.tr.delete(at, at + node.nodeSize)
    go(view, cursorIn(tr, at, true)); return true
  }
  if (node.type === N.dlabel && isEmpty(node)) return removeItem(view, around($head, N.ditem).pos) || true
  const box = around($head, N.quote, N.callout)
  if (box && node.type === N.paragraph && $head.index(box.depth) === (box.node.type === N.callout ? 1 : 0)) { turnInto(view, box.pos, "paragraph", 0); return true }
  if (node.type === N.code) { if (isEmpty(node)) { const tr = state.tr.replaceWith(at, at + node.nodeSize, N.paragraph.create()); go(view, cursorIn(tr, at + 1)) } return true }
  if (node.type === N.snippet) return true
  if (node.type === N.pmark) { if (isEmpty(node)) go(view, cursorIn(state.tr.delete(at, at + node.nodeSize), at, true)); return true }
  if (isInTable(state)) return true
  // An empty paragraph below a picture just goes away.
  if (node.type === N.paragraph && $head.depth === 2) {
    const before = state.doc.resolve(at).nodeBefore
    if (before && !before.isTextblock && ![N.quote, N.callout].includes(before.type)) {
      const tr = state.tr
      if (isEmpty(node)) tr.delete(at, at + node.nodeSize)
      dispatch(tr.setSelection(NodeSelection.create(tr.doc, at - before.nodeSize)).scrollIntoView())
      return true
    }
  }
  return false
})

export const tab = back => plain((state, dispatch, view) => {
  if (!view) return true
  if (isInTable(state)) {
    if (goToNextCell(back ? -1 : 1)(state, dispatch)) return true
    if (!back) addLine(view, selectedRect(state), true)
    return true
  }
  const here = current(state)
  if (here?.item && isTree(here.diagram.node.attrs.kind)) {
    if (back) { moveItem(view, here.item.pos, "out"); return true }
    if (state.selection.$head.parent.type === N.dlabel) isEmpty(state.selection.$head.parent) ? nest(view, here.item.pos) : addItem(view, here.item.pos, true)
    return true
  }
  if (here) { step(view, back ? -1 : 1); return true }
  if (state.selection.$head.parent.type.spec.code && !back) dispatch(state.tr.insertText("  "))
  return true
})

/// First the words, then the part, then everything.
export const selectAll = plain((state, dispatch) => {
  const { from, to, $from } = state.selection
  for (let d = $from.depth; d > 0; d--) {
    const [a, b] = [$from.start(d), $from.end(d)], node = $from.node(d)
    if (b < to || (a >= from && b <= to) || !(node.isTextblock || d === 1) || a === b) continue
    const sel = TextSelection.between(state.doc.resolve(a), state.doc.resolve(b))
    if (sel.from >= from && sel.to <= to) continue
    dispatch(state.tr.setSelection(sel))
    return true
  }
  return false
})

// MARK: Tables

/// A new row or column at the end of the table that is being edited, or the one given.
export function addLine(view, rect, isRow) {
  const tr = view.state.tr
  if (isRow) addRow(tr, rect, rect.map.height); else addColumn(tr, rect, rect.map.width)
  const table = tr.doc.nodeAt(rect.tableStart - 1), map = TableMap.get(table), n = isRow ? (map.height - 1) * map.width : map.width - 1
  go(view, cursorIn(tr, rect.tableStart + map.map[n] + 1))
}

export function tableRect(doc, pos) {
  const table = doc.nodeAt(pos), map = TableMap.get(table)
  return { table, map, tableStart: pos + 1, left: 0, top: 0, right: map.width, bottom: map.height }
}

export function insertLine(view, isRow, at) {
  const tr = view.state.tr, rect = selectedRect(view.state)
  if (isRow) addRow(tr, rect, at); else addColumn(tr, rect, at)
  const map = TableMap.get(tr.doc.nodeAt(rect.tableStart - 1))
  go(view, cursorIn(tr, rect.tableStart + map.map[isRow ? at * map.width + rect.left : rect.top * map.width + at] + 1))
}

export function dropLine(view, isRow) {
  const tr = view.state.tr, rect = selectedRect(view.state), at = isRow ? rect.top : rect.left
  if (isRow) removeRow(tr, rect, at); else removeColumn(tr, rect, at)
  const map = TableMap.get(tr.doc.nodeAt(rect.tableStart - 1)), r = isRow ? Math.min(at, map.height - 1) : rect.top, c = isRow ? rect.left : Math.min(at, map.width - 1)
  go(view, cursorIn(tr, rect.tableStart + map.map[r * map.width + c] + 1))
}

export const cellRect = state => selectedRect(state)

/// The cursor goes into the text that begins at `pos`, with all of it selected.
export function selectText(view, pos) {
  const node = view.state.doc.nodeAt(pos)
  go(view, view.state.tr.setSelection(TextSelection.create(view.state.doc, pos + 1, pos + 1 + node.content.size)))
}
