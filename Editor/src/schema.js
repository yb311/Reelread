import { Schema } from "prosemirror-model"
import { tableNodes } from "prosemirror-tables"

// The notes of a video as one document. Swift writes and reads the same tree, see NoteTree.swift.
const field = (cls, more = {}) => ({ content: "text*", marks: "", isolating: true, defining: true, parseDOM: [{ tag: "div." + cls }], toDOM: () => ["div", { class: cls }, 0], ...more })
const ids = (...names) => Object.fromEntries(names.map(n => [n, { default: null }]))
const read = (...names) => dom => { try { return JSON.parse(dom.getAttribute("data-attrs")) ?? {} } catch { return Object.fromEntries(names.map(n => [n, null])) } }
const kept = node => ({ "data-attrs": JSON.stringify(node.attrs) })
const holder = (cls, content, attrs = {}, more = {}) => ({
  content, attrs, isolating: true, defining: true, selectable: false,
  parseDOM: [{ tag: "div." + cls, getAttrs: read() }], toDOM: n => ["div", { class: cls, ...kept(n) }, 0], ...more,
})

const tables = tableNodes({ tableGroup: "words", cellContent: "paragraph", cellAttributes: {} })

export const schema = new Schema({
  nodes: {
    doc: { content: "overview highlights tasks diagrams section*" },
    overview: holder("overview", "words+"),
    highlights: holder("highlights", "highlight*"),
    tasks: holder("tasks", "task*"),
    diagrams: holder("diagrams", "diagram*"),
    section: holder("section", "stitle (words | object | row)+", ids("id", "start")),
    stitle: field("stitle"),

    paragraph: { content: "inline*", group: "words", parseDOM: [{ tag: "p" }], toDOM: () => ["p", 0] },
    heading: {
      content: "text*", group: "words", defining: true, attrs: { level: { default: 3 } },
      parseDOM: [1, 2, 3, 4, 5, 6].map(level => ({ tag: "h" + level, attrs: { level } })), toDOM: n => ["h" + Math.min(6, n.attrs.level), 0],
    },
    // Lists are flat, like in the text they are saved as. `n` is null for bullets; what counts is the lowest of a list.
    item: {
      content: "text*", group: "words", defining: true, attrs: { numbered: { default: false }, n: { default: null }, restart: { default: false } },
      parseDOM: [{ tag: "div.item", getAttrs: read() }, { tag: "li", getAttrs: dom => ({ numbered: dom.parentNode?.nodeName === "OL" }) }],
      toDOM: n => ["div", { class: n.attrs.numbered ? "item numbered" : "item", ...kept(n) }, 0],
    },
    quote: { content: "paragraph+", group: "words", defining: true, parseDOM: [{ tag: "blockquote" }], toDOM: () => ["blockquote", 0] },
    callout: { content: "ctitle paragraph+", group: "words", defining: true, parseDOM: [{ tag: "div.callout" }], toDOM: () => ["div", { class: "callout" }, 0] },
    ctitle: field("ctitle"),
    code: { content: "text*", marks: "", group: "words", code: true, defining: true, parseDOM: [{ tag: "pre", preserveWhitespace: "full" }], toDOM: () => ["pre", { spellcheck: "false" }, ["code", 0]] },
    ...tables,

    row: { content: "object+", parseDOM: [{ tag: "div.row" }], toDOM: () => ["div", { class: "row" }, 0] },
    still: {
      content: "ptitle ptext pmark*", group: "object", isolating: true, defining: true, draggable: false,
      attrs: { ...ids("id", "time", "label"), side: { default: false } },
      parseDOM: [{ tag: "div.still", getAttrs: read(), contentElement: ".caption" }], toDOM: n => ["div", { class: "still", ...kept(n) }, ["div", { class: "caption" }, 0]],
    },
    ptitle: field("ptitle"), ptext: field("ptext"),
    // Something pointed out in the picture, and what it is. The numbers are shares of the picture: from a corner to the one opposite, or from the end of an arrow to its tip.
    pmark: field("pmark", { attrs: { kind: { default: "box" }, x: { default: .3 }, y: { default: .3 }, w: { default: .4 }, h: { default: .4 } }, parseDOM: [{ tag: "div.pmark", getAttrs: read() }], toDOM: n => ["div", { class: "pmark", ...kept(n) }, 0] }),
    snippet: {
      content: "text*", marks: "", group: "object", code: true, isolating: true, defining: true, attrs: { ...ids("id"), kind: { default: "code" }, detail: { default: "" } },
      parseDOM: [{ tag: "div.snippet", getAttrs: read(), contentElement: ".source", preserveWhitespace: "full" }], toDOM: n => ["div", { class: "snippet", ...kept(n) }, ["div", { class: "source" }, 0]],
    },

    diagram: {
      content: "dtitle (ditem+ | table)", group: "object", isolating: true, defining: true, attrs: { ...ids("id"), kind: { default: "timeline" } },
      parseDOM: [{ tag: "div.diagram", getAttrs: read(), contentElement: ".drawing" }], toDOM: n => ["div", { class: "diagram", ...kept(n) }, ["div", { class: "drawing" }, 0]],
    },
    dtitle: field("dtitle"),
    ditem: {
      content: "dmark dbox dchildren?", isolating: true, defining: true, selectable: false, attrs: ids("id", "time"),
      parseDOM: [{ tag: "div.ditem", getAttrs: read(), contentElement: ".dbody" }], toDOM: n => ["div", { class: "ditem", ...kept(n) }, ["div", { class: "dbody" }, 0]],
    },
    dbox: { content: "dlabel ddetail", isolating: true, selectable: false, parseDOM: [{ tag: "div.dbox" }], toDOM: () => ["div", { class: "dbox" }, 0] },
    dmark: field("dmark"), dlabel: field("dlabel"), ddetail: field("ddetail"),
    dchildren: { content: "ditem+", selectable: false, parseDOM: [{ tag: "div.dchildren" }], toDOM: () => ["div", { class: "dchildren" }, 0] },

    highlight: { content: "text*", isolating: true, attrs: ids("id", "time"), parseDOM: [{ tag: "div.highlight", getAttrs: read(), contentElement: ".words" }], toDOM: n => ["div", { class: "highlight", ...kept(n) }, ["div", { class: "words" }, 0]] },
    task: {
      content: "text*", marks: "", isolating: true, attrs: { ...ids("id", "time"), owner: { default: "" }, done: { default: false } },
      parseDOM: [{ tag: "div.task", getAttrs: read(), contentElement: ".words" }], toDOM: n => ["div", { class: "task", ...kept(n) }, ["div", { class: "words" }, 0]],
    },

    text: { group: "inline" },
    br: { group: "inline", inline: true, selectable: false, parseDOM: [{ tag: "br" }], toDOM: () => ["br"] },
  },
  marks: {
    // Outermost, as in the text it is saved as.
    marker: { attrs: { note: { default: "" } }, inclusive: false, parseDOM: [{ tag: "mark", getAttrs: m => ({ note: m.getAttribute("title") ?? "" }) }], toDOM: m => ["mark", m.attrs.note ? { title: m.attrs.note, class: "noted" } : {}, 0] },
    link: { attrs: { href: {} }, inclusive: false, parseDOM: [{ tag: "a[href]", getAttrs: a => /^(https?|mailto):/i.test(a.getAttribute("href")) && { href: a.getAttribute("href") } }], toDOM: m => ["a", { href: m.attrs.href, title: m.attrs.href }, 0] },
    bold: { parseDOM: [{ tag: "strong" }, { tag: "b", getAttrs: b => b.style.fontWeight !== "normal" && null }, { style: "font-weight", getAttrs: v => /^(bold|[6-9]\d\d)/.test(v) && null }], toDOM: () => ["strong", 0] },
    italic: { parseDOM: [{ tag: "em" }, { tag: "i" }, { style: "font-style=italic" }], toDOM: () => ["em", 0] },
    mono: { parseDOM: [{ tag: "code" }], toDOM: () => ["code", 0] },
  },
})

export const N = schema.nodes, M = schema.marks
