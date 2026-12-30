import SwiftUI

/// An entry of a menu that opens where something was clicked in the notes.
struct MenuEntry {
    var title: String
    var symbol: String?
    var isOn = false
    var isDisabled = false
    var children: [MenuEntry] = []
    var action: @MainActor () -> Void = {}

    static let divider = MenuEntry(title: "")

    /// At a place in a view, or else where the pointer is.
    @MainActor static func popUp(_ entries: [MenuEntry], at place: NSPoint? = nil, in view: NSView? = nil) {
        let menu = menu(entries)
        // The click that opens it has to end first.
        DispatchQueue.main.async {
            var point = NSEvent.mouseLocation
            if let place, let view, let window = view.window { point = window.convertPoint(toScreen: view.convert(place, to: nil)) }
            // Near the bottom of the screen it would be cut off.
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) })?.visibleFrame { point.y = min(max(point.y, screen.minY + menu.size.height), screen.maxY) }
            menu.popUp(positioning: nil, at: point, in: nil)
        }
    }

    @MainActor private static func menu(_ entries: [MenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            if entry.title.isEmpty { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: entry.title, action: #selector(Target.run), keyEquivalent: ""), target = Target(entry.action)
            // The item does not keep its target.
            (item.target, item.representedObject) = (target, target)
            item.image = entry.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            item.state = entry.isOn ? .on : .off
            item.isEnabled = !entry.isDisabled
            if !entry.children.isEmpty { item.submenu = self.menu(entry.children) }
            menu.addItem(item)
        }
        return menu
    }

    @MainActor private final class Target: NSObject {
        let action: @MainActor () -> Void
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }
        // Menus end before what they do begins, which may open an editor.
        @objc func run() { DispatchQueue.main.async { [action] in action() } }
    }
}
