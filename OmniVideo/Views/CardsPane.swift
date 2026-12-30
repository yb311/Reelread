import SwiftUI

/// Questions about the video. A click shows the answer, and its time leads to the moment that gives it.
struct CardsPane: View {
    let item: MediaItem
    let deck: CardDeck
    let time: () -> Double
    let seek: (Double) -> Void
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings

    var body: some View {
        if deck.document.note == nil {
            PendingView(item: item, title: L("有了笔记才能出题"), action: L("生成笔记")) { processor.redo(.notes, item.id) }
        } else if deck.cards.isEmpty {
            VStack(spacing: 14) {
                Text(L("看看记住了多少")).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.ink)
                Text(L("根据笔记出一组问答卡片。先在心里回答，再点开看答案；点时间就回到视频里讲到它的地方。")).font(.system(size: 13)).lineSpacing(3).foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center).frame(maxWidth: 340)
                if deck.isWriting { writing } else {
                    HStack(spacing: 8) {
                        Button(L("出一组卡片"), action: make).buttonStyle(.main)
                        Button(L("自己写一张")) { deck.add(at: time()) }.buttonStyle(.soft)
                    }
                }
                problem
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).padding(26)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Segments(L("显示"), selection: Binding { deck.showsUnknownOnly } set: { deck.showsUnknownOnly = $0 }, [(false, L("全部")), (true, L("没记住的"))])
                    Text(L("记住了 %d / %d", deck.known, deck.cards.count)).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(Theme.muted).padding(.leading, 4)
                    Spacer(minLength: 4)
                    if deck.isWriting { writing } else { Button(action: make) { Label(L("再出几张"), systemImage: "sparkles") }.buttonStyle(.smallSoft) }
                    IconButton(symbol: "plus", title: L("自己写一张")) { deck.showsUnknownOnly = false; deck.add(at: time()) }
                    Menu { Button(L("全部重新来过")) { deck.forgetAll() } } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)) }
                        .flatMenu(isSquare: true).help(L("更多")).accessibilityLabel(L("更多"))
                }
                .padding(.horizontal, 18).padding(.bottom, 10)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            problem
                            if deck.shown.isEmpty { EmptyHint(symbol: "checkmark.circle", title: L("都记住了")).frame(height: 200) }
                            ForEach(deck.shown) { CardRow(card: $0, deck: deck, seek: seek).id($0.id) }
                        }
                        .padding(.horizontal, 18).padding(.top, 2).padding(.bottom, 110)
                    }
                    .onChange(of: deck.editing) { _, id in if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } } }
                }
            }
        }
    }

    private var writing: some View {
        HStack(spacing: 7) { ProgressView().controlSize(.mini); Text(L("正在出题…")).font(.system(size: 12.5)).foregroundStyle(Theme.muted) }
    }
    @ViewBuilder private var problem: some View { if let error = deck.error { Text(error).font(.system(size: 13)).foregroundStyle(Theme.bad).frame(maxWidth: 420) } }
    private func make() { deck.make(ai: processor.ai(.notes), language: settings.noteLanguageName) }
}

private struct CardRow: View {
    let card: Card
    let deck: CardDeck
    let seek: (Double) -> Void
    @State private var question = ""
    @State private var answer = ""
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let isOpen = deck.open.contains(card.id)
        VStack(alignment: .leading, spacing: 0) {
            if deck.editing == card.id { editor } else {
                Button { withAnimation(.easeOut(duration: 0.18)) { deck.open.formSymmetricDifference([card.id]) } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(card.question).font(.system(size: 15, weight: .semibold)).lineSpacing(4).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        if card.isKnown { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.good).accessibilityLabel(L("记住了")) }
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.muted).rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityHint(isOpen ? L("收起答案") : L("显示答案"))
                if isOpen {
                    VStack(alignment: .leading, spacing: 12) {
                        MarkdownText(text: card.answer, size: 14.5).textSelection(.enabled)
                        HStack(spacing: 8) {
                            if let time = card.time { TimeButton(time: time) { seek(time) } }
                            Spacer()
                            Button(L("再看看")) { withAnimation(.easeOut(duration: 0.18)) { deck.answer(card.id, known: false) } }.buttonStyle(.smallQuiet)
                            Button(L("记住了")) { withAnimation(.easeOut(duration: 0.18)) { deck.answer(card.id, known: true) } }.buttonStyle(.flat(.main, height: 28))
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 14).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(hovering && !isOpen ? Theme.softer : Theme.soft, in: .rect(cornerRadius: Theme.panel))
        .onHover { hovering = $0 }
        .contextMenu {
            Button(L("修改")) { edit() }
            Button(L("删除"), role: .destructive) { deck.remove(card.id) }
        }
        .onAppear { if deck.editing == card.id { edit() } }
    }

    private func edit() { (question, answer) = (card.question, card.answer); deck.editing = card.id; focused = true }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextField(L("问题"), text: $question, axis: .vertical).font(.system(size: 15, weight: .semibold)).focused($focused)
            Rectangle().fill(Theme.line).frame(height: 1)
            TextField(L("答案"), text: $answer, axis: .vertical).font(.system(size: 14.5)).lineSpacing(3)
            HStack(spacing: 8) {
                if let time = card.time { TimeButton(time: time) { seek(time) } }
                Spacer()
                Button(L("删除"), role: .destructive) { deck.editing = nil; deck.remove(card.id) }.buttonStyle(.smallQuiet)
                Button(L("好")) { deck.write(card.id, question: question, answer: answer) }.buttonStyle(.flat(.main, height: 28))
            }
        }
        .textFieldStyle(.plain).foregroundStyle(Theme.ink).padding(16)
        .onAppear { (question, answer) = (card.question, card.answer); focused = true }
        // Whoever goes elsewhere in the middle of it does not lose it.
        .onDisappear { if deck.editing == card.id { deck.write(card.id, question: question, answer: answer) } }
        .onExitCommand { deck.write(card.id, question: card.question, answer: card.answer) }
    }
}
