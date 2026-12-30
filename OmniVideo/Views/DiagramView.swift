import SwiftUI

/// Colours and size of a diagram on paper and as a picture. In the notes the editor draws it.
struct DiagramStyle {
    var ink: Color, muted: Color, line: Color, fill: Color, surface: Color
    var branches: [Color]
    var size: CGFloat

    static let print = DiagramStyle(
        ink: .black, muted: Color(white: 0.4), line: Color(white: 0.8), fill: Color(white: 0.94), surface: .white,
        branches: [0x2F6FB0, 0x1B7F6C, 0x8A6414, 0x7A4FA3, 0xA04468, 0x4D7A24, 0x5B6B75, 0x9C5530].map {
            Color(red: Double($0 >> 16 & 255) / 255, green: Double($0 >> 8 & 255) / 255, blue: Double($0 & 255) / 255)
        }, size: 10.5)
}

/// The drawing itself, also used for PDF and for copying as a picture.
struct DiagramDrawing: View {
    let diagram: Diagram
    let style: DiagramStyle

    /// Trees are as wide as they need to be; everything else fills the width it is given.
    static func isTree(_ kind: Diagram.Kind) -> Bool { kind == .mindmap || kind == .flow }

    var body: some View {
        switch diagram.kind {
        case .mindmap, .flow: TreeDiagram(diagram: diagram, style: style)
        case .timeline: timeline
        case .comparison: comparison
        case .bars: bars
        }
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(diagram.items.enumerated()), id: \.element.id) { n, item in
                HStack(alignment: .top, spacing: 12) {
                    Text(item.mark).font(.system(size: style.size, weight: .semibold)).foregroundStyle(style.branches[0]).multilineTextAlignment(.trailing).monospacedDigit()
                        .frame(width: style.size * 7.5, alignment: .trailing)
                    Circle().strokeBorder(style.branches[0], lineWidth: 2).frame(width: 9, height: 9).padding(.top, style.size * 0.25)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(alignment: .top) {
                            if n < diagram.items.count - 1 { Rectangle().fill(style.line).frame(width: 1.5).padding(.top, style.size * 0.25 + 11).padding(.bottom, -style.size * 0.25 + 2) }
                        }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.label).font(.system(size: style.size, weight: .medium)).foregroundStyle(style.ink)
                        if !item.detail.isEmpty { Text(item.detail).font(.system(size: style.size - 1)).lineSpacing(2).foregroundStyle(style.muted) }
                    }
                    .padding(.bottom, n < diagram.items.count - 1 ? style.size * 0.8 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var comparison: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(diagram.columns.enumerated()), id: \.offset) { _, title in cell(title, .semibold).background(style.fill) }
            }
            ForEach(Array(diagram.rows.enumerated()), id: \.offset) { _, row in
                Rectangle().fill(style.line).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { n, text in cell(text, n == 0 ? .medium : .regular) }
                }
            }
        }
        .clipShape(.rect(cornerRadius: 6)).overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(style.line) }
    }

    private func cell(_ text: String, _ weight: Font.Weight) -> some View {
        Text(text).font(.system(size: style.size - 0.5, weight: weight)).lineSpacing(2).foregroundStyle(style.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var bars: some View {
        let values = diagram.items.map { Diagram.number($0.mark) ?? 0 }
        let top = max(values.max() ?? 1, 0.000001)
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
            ForEach(Array(diagram.items.enumerated()), id: \.element.id) { n, item in
                GridRow {
                    WrapText(maxWidth: style.size * 13) { Text(item.label).font(.system(size: style.size)).foregroundStyle(style.ink) }.gridColumnAlignment(.trailing)
                    GeometryReader { area in
                        UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3).fill(style.branches[0])
                            .frame(width: max(2, area.size.width * values[n] / top))
                    }
                    .frame(height: style.size * 1.3)
                    Text(item.mark).font(.system(size: style.size, weight: .medium)).foregroundStyle(style.ink).monospacedDigit().fixedSize()
                }
            }
        }
    }
}

/// Mind maps grow to the right, flows grow downwards.
private struct TreeDiagram: View {
    let diagram: Diagram
    let style: DiagramStyle

    var body: some View {
        Group {
            if diagram.kind == .mindmap {
                VStack(alignment: .leading, spacing: 18) { ForEach(diagram.roots) { TreeNode(item: $0, depth: 0, color: style.ink, diagram: diagram, style: style) } }
            } else {
                HStack(alignment: .top, spacing: 26) { ForEach(diagram.roots) { TreeNode(item: $0, depth: 0, color: style.muted, diagram: diagram, style: style) } }
            }
        }
        .fixedSize()
        .backgroundPreferenceValue(NodeBounds.self) { nodes in
            GeometryReader { area in
                ForEach(diagram.items) { item in
                    if let parent = nodes[item.parent], let child = nodes[item.id] {
                        connector(area[parent.anchor], area[child.anchor]).stroke(child.color.opacity(diagram.kind == .mindmap ? 0.55 : 1), lineWidth: 1.5)
                        if diagram.kind == .flow { arrow(area[child.anchor]).fill(child.color) }
                    }
                }
            }
        }
    }

    private func connector(_ from: CGRect, _ to: CGRect) -> Path {
        Path { path in
            if diagram.kind == .mindmap {
                let a = CGPoint(x: from.maxX, y: from.midY), b = CGPoint(x: to.minX, y: to.midY), middle = (a.x + b.x) / 2
                path.move(to: a)
                path.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
            } else {
                let a = CGPoint(x: from.midX, y: from.maxY), b = CGPoint(x: to.midX, y: to.minY - 5), bend = a.y + 9
                path.move(to: a)
                path.addLine(to: CGPoint(x: a.x, y: bend))
                path.addLine(to: CGPoint(x: b.x, y: bend))
                path.addLine(to: b)
            }
        }
    }

    private func arrow(_ to: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: to.midX, y: to.minY - 1))
            path.addLine(to: CGPoint(x: to.midX - 4, y: to.minY - 7))
            path.addLine(to: CGPoint(x: to.midX + 4, y: to.minY - 7))
            path.closeSubpath()
        }
    }
}

private struct NodeBounds: PreferenceKey {
    struct Node { var anchor: Anchor<CGRect>, color: Color }
    static let defaultValue: [String: Node] = [:]
    static func reduce(value: inout [String: Node], nextValue: () -> [String: Node]) { value.merge(nextValue()) { a, _ in a } }
}

private struct TreeNode: View {
    let item: Diagram.Item
    let depth: Int
    let color: Color
    let diagram: Diagram
    let style: DiagramStyle

    var body: some View {
        let children = diagram.children(of: item.id)
        if diagram.kind == .mindmap {
            HStack(spacing: 30) {
                box
                if !children.isEmpty {
                    VStack(alignment: .leading, spacing: depth == 0 ? 14 : 6) {
                        ForEach(Array(children.enumerated()), id: \.element.id) { n, child in
                            TreeNode(item: child, depth: depth + 1, color: depth == 0 ? style.branches[n % style.branches.count] : color, diagram: diagram, style: style)
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 0) {
                box
                if !children.isEmpty {
                    HStack(alignment: .top, spacing: 22) {
                        ForEach(children) { child in
                            VStack(spacing: 0) {
                                // The wording sits beside the arrow, below the bend.
                                let isPlain = child.mark.isEmpty
                                Text(child.mark).font(.system(size: style.size - 1.5, weight: .medium)).foregroundStyle(style.muted)
                                    .padding(.horizontal, 4).background(style.surface).opacity(isPlain ? 0 : 1)
                                    .padding(.top, 13).padding(.bottom, isPlain ? 0 : 11).frame(height: isPlain ? 28 : nil).fixedSize()
                                TreeNode(item: child, depth: depth + 1, color: color, diagram: diagram, style: style)
                            }
                        }
                    }
                }
            }
        }
    }

    private var box: some View {
        let isLeaf = diagram.kind == .mindmap && depth > 1
        return WrapText(maxWidth: style.size * (diagram.kind == .flow ? 17 : depth == 0 ? 10 : depth == 1 ? 11 : 17)) {
            VStack(alignment: diagram.kind == .flow ? .center : .leading, spacing: 3) {
                Text(item.label).font(.system(size: depth == 0 && diagram.kind == .mindmap ? style.size + 1 : style.size, weight: isLeaf ? .regular : depth == 0 ? .semibold : .medium))
                if diagram.kind == .flow, !item.detail.isEmpty { Text(item.detail).font(.system(size: style.size - 1.5)).foregroundStyle(style.muted) }
            }
            .multilineTextAlignment(diagram.kind == .flow ? .center : .leading)
        }
        .foregroundStyle(depth == 0 && diagram.kind == .mindmap ? style.surface : style.ink)
        .padding(.horizontal, isLeaf ? 7 : 11).padding(.vertical, isLeaf ? 2 : 7)
        .background { shape }
        .anchorPreference(key: NodeBounds.self, value: .bounds) { [item.id: .init(anchor: $0, color: color)] }
    }

    @ViewBuilder private var shape: some View {
        if diagram.kind == .flow {
            RoundedRectangle(cornerRadius: 6).fill(style.surface).overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(style.muted.opacity(0.6)) }
        } else if depth == 0 {
            RoundedRectangle(cornerRadius: 7).fill(style.ink)
        } else if depth == 1 {
            RoundedRectangle(cornerRadius: 6).fill(style.surface).overlay { RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.14)) }
        } else {
            Color.clear
        }
    }
}

/// As narrow as its content, wrapping beyond `maxWidth`.
private struct WrapText: Layout {
    let maxWidth: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let ideal = view.sizeThatFits(.unspecified)
        return ideal.width <= maxWidth ? ideal : view.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width + 0.5, height: bounds.height))
    }
}

extension DiagramDrawing {
    @MainActor static func picture(_ diagram: Diagram) -> NSImage? {
        var style = DiagramStyle.print
        style.size = 14
        let drawing = VStack(alignment: .leading, spacing: 16) {
            if !diagram.title.isEmpty { Text(diagram.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.black) }
            DiagramDrawing(diagram: diagram, style: style).frame(width: isTree(diagram.kind) ? nil : 720)
        }
        let renderer = ImageRenderer(content: drawing.padding(24).background(.white).environment(\.colorScheme, .light))
        renderer.scale = 2
        return renderer.nsImage
    }
}
