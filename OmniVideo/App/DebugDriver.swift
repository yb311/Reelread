#if DEBUG
import AppKit
import WebKit

/// Runs a list of steps against the live window and saves pictures of it, for checking the
/// interface without taking over the screen. Only in debug builds, when OMNI_STEPS is set.
@MainActor
enum DebugDriver {
    private static var isRunning = false
    private static var menuObserver: (any NSObjectProtocol)?

    static func start(_ model: AppModel) {
        guard !isRunning, let path = ProcessInfo.processInfo.environment["OMNI_STEPS"],
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        isRunning = true
        // Keeps Stage Manager from shrinking the window, and out of the way of other apps.
        NSApp.setActivationPolicy(.accessory)
        Task {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                await run(parts[0], parts.count > 1 ? parts[1] : "", model)
            }
            exit(0) // An open sheet would hold up a normal quit.
        }
    }

    private static var window: NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.canBecomeKey && $0.styleMask.contains(.titled) }.max { $0.orderedIndex > $1.orderedIndex }
    }

    private static func run(_ command: String, _ argument: String, _ model: AppModel) async {
        let numbers = argument.split(separator: " ").compactMap { Double($0) }
        switch command {
        case "wait": try? await Task.sleep(for: .seconds(numbers[0]))
        case "idle":
            for _ in 0..<2400 where model.processor.activity != nil || !model.processor.queued.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        case "import": model.importFiles(argument.split(separator: "|").map { URL(fileURLWithPath: String($0)) })
        case "open": if let item = model.library.items.first(where: { $0.title.contains(argument) }) { model.open(item.id) }
        case "front": NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil); print("active", NSApp.isActive, window?.isKeyWindow ?? false)
        case "back": model.openID = nil
        case "touch": if let id = model.openID { model.library.touch(id) }
        case "redo": if let id = model.openID { model.processor.redo(.notes, id) }
        case "recording": model.recorder.pretend()
        case "update": print("version", Updater.version, "ready", model.updater.ready ?? "none", "automatic", model.updater.isAutomatic)
        case "quit": NSApp.terminate(nil)
        case "setup": model.showsSetup = true
        case "ai": // ai <job> <source> [model]
            let words = argument.split(separator: " ", maxSplits: 2).map(String.init), source = words[1]
            model.processor.connections.choose(words.count > 2 ? ModelChoice(source: source, model: words[2]) : .usual(source, for: Job(rawValue: words[0])!), for: Job(rawValue: words[0])!)
        case "look": await model.processor.connections.look()
        case "download": ModelPack(rawValue: argument).map(model.processor.models.download)
        case "watch": if let id = model.openID { model.watch = .init(item: id, section: (try? model.library.db.note(id))?.sections.dropFirst(Int(argument) ?? 0).first?.id) }
        case "choose": model.importFiles(argument.split(separator: "|").map { URL(fileURLWithPath: String($0)) }, asking: true)
        case "query": model.query = argument
        case "filter": model.filter = argument == "all" ? .all : .kind(ContentKind(rawValue: argument)!)
        case "kind": if let id = model.openID { model.library.update(id) { $0.kind = ContentKind(rawValue: argument)! } }
        case "theme": model.settings.theme = ThemeSetting(rawValue: argument)!
        case "language": model.settings.language = AppLanguage(rawValue: argument)!
        case "select": model.selection = Set(model.library.items.prefix(Int(numbers[0])).map(\.id))
        case "ask": model.showsLibraryAssistant.toggle()
        case "export": model.export = .init(ids: model.library.items.map(\.id))
        case "save":
            for item in model.library.items {
                do { _ = try Exporter.export(item, Set(ExportOutput.allCases), speakers: true, from: model.library, to: URL(fileURLWithPath: argument)) } catch { print("error", error) }
            }
        case "size": window?.setContentSize(NSSize(width: numbers[0], height: numbers[1]))
        case "settings": NSApp.mainMenu?.items.first?.submenu.map { menu in
            if let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) { menu.performActionForItem(at: i) }
        }
        case "hover":
            // Moves nothing on screen: only tells what is under that point that the pointer is there.
            if let window, let content = window.contentView?.superview, let event = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: numbers[0], y: window.frame.height - numbers[1]), modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                          eventNumber: 0, clickCount: 0, pressure: 0) {
                func tell(_ view: NSView) {
                    for area in view.trackingAreas where area.options.contains(.mouseMoved) || area.options.contains(.mouseEnteredAndExited) {
                        guard let owner = area.owner as? NSView else { continue }
                        if let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: event.locationInWindow, modifierFlags: [], timestamp: event.timestamp, windowNumber: event.windowNumber,
                                                              context: nil, eventNumber: 0, trackingNumber: unsafeBitCast(area, to: Int.self), userData: nil) { owner.mouseEntered(with: enter) }
                        owner.mouseMoved(with: event)
                    }
                    view.subviews.forEach(tell)
                }
                tell(content)
            }
        case "menu":
            // Chooses from the next menu that opens, by the titles on the way to the item. "?" only lists them.
            let path = argument.split(separator: "|").map(String.init)
            menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                MainActor.assumeIsolated {
                    guard let top = note.object as? NSMenu else { return }
                    menuObserver.map(NotificationCenter.default.removeObserver)
                    // Closes it only once it is really open.
                    RunLoop.main.perform(inModes: [.eventTracking]) { MainActor.assumeIsolated {
                    var menu = top
                    defer { top.cancelTrackingWithoutAnimation() }
                    if path == ["?"] { print("menu", menu.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isEnabled ? "" : " (off)") }) }
                    for (n, title) in path.enumerated() where title != "?" {
                        menu.delegate?.menuNeedsUpdate?(menu)
                        guard let i = menu.items.firstIndex(where: { $0.title.hasPrefix(title) }) else { print("no item", title, menu.items.map(\.title)); break }
                        if n == path.count - 1 { menu.performActionForItem(at: i) } else if let next = menu.items[i].submenu { menu = next }
                    }
                    } }
                }
            }
        case "click": click(numbers[0], numbers[1], flags: numbers.count > 2 ? .command : [])
        case "double": click(numbers[0], numbers[1], count: 1); click(numbers[0], numbers[1], count: 2)
        case "right": click(numbers[0], numbers[1], button: (.rightMouseDown, .rightMouseUp))
        case "chars": (window?.firstResponder as? NSTextView)?.insertText(argument, replacementRange: NSRange(location: NSNotFound, length: 0))
        case "do": (window?.firstResponder as? NSTextView)?.doCommand(by: Selector(argument))
        case "note": if let id = model.openID, let note = try? model.library.db.note(id) { print(note.sections.map { "== \($0.title)\n\($0.body)\n-- \(($0.diagrams ?? []).map { "\($0.title) \($0.items.map(\.label)) \($0.columns) \($0.rows)" })" }.joined(separator: "\n")) }
        case "type": for c in argument { key(String(c)) }
        case "key": key(argument == "space" ? " " : argument == "return" ? "\r" : argument, code: argument == "space" ? 49 : argument == "return" ? 36 : 0)
        case "scroll":
            func scrollers(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollers) }
            if let content = window?.contentView, let view = scrollers(content).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) {
                view.contentView.scroll(to: NSPoint(x: 0, y: numbers[0]))
                view.reflectScrolledClipView(view.contentView)
            }
        case "shot": shoot(argument)
        case "draw": await draw(argument)
        case "focus": print("focus", window?.firstResponder.map { type(of: $0) } as Any, (window?.firstResponder as? NSTextView)?.string ?? "", window?.standardWindowButton(.closeButton).map { $0.convert($0.bounds, to: nil) } as Any)
        case "page":
            // Runs a script in the notes and prints its answer with the place of the page in the window.
            func pages(_ view: NSView) -> [WKWebView] { (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(pages) }
            guard let content = window?.contentView, let page = pages(content).first else { return print("no page") }
            let answer = try? await page.callAsyncJavaScript("return " + argument, contentWorld: .page)
            print(page.convert(page.bounds, to: nil), window?.frame.height ?? 0, window?.isKeyWindow == true, window?.firstResponder.map { type(of: $0) } as Any, answer ?? "failed")
        default: print("unknown step", command)
        }
    }

    /// Points from the top left of the window.
    private static func click(_ x: Double, _ y: Double, flags: NSEvent.ModifierFlags = [], count: Int = 1,
                              button: (NSEvent.EventType, NSEvent.EventType) = (.leftMouseDown, .leftMouseUp)) {
        guard let window else { return }
        let point = NSPoint(x: x, y: window.frame.height - y)
        for type in [button.0, button.1] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) { NSApp.postEvent(event, atStart: false) }
        }
    }

    private static func key(_ characters: String, code: UInt16 = 0) {
        guard let window = window.map({ $0.attachedSheet ?? $0 }), let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    /// Draws the window itself, which also works while the screen is locked. Glass is missing.
    private static func draw(_ path: String) async {
        guard let window = window.map({ $0.attachedSheet ?? $0 }), let view = window.contentView?.superview, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: image)
        func pages(_ view: NSView) -> [WKWebView] { (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(pages) }
        for page in pages(view) {
            guard let picture = try? await page.takeSnapshot(configuration: nil) else { print("no page picture"); continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            // Leaves what floats over the page.
            let place = page.convert(page.bounds, to: view)
            NSRect(x: place.minX, y: view.isFlipped ? place.minY : place.minY + 90, width: place.width, height: place.height - 90).clip()
            picture.draw(in: page.convert(page.bounds, to: view))
            NSGraphicsContext.restoreGraphicsState()
        }
        try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// The app may always capture its own windows, so this needs no screen recording permission.
    private static func shoot(_ path: String) {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let window, let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let id = UInt32((window.attachedSheet ?? window).windowNumber)
        guard let image = unsafeBitCast(symbol, to: Capture.self)(.null, 1 << 3, id, 1 << 0 | 1 << 4)?.takeRetainedValue() else { return print("no picture") }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif
