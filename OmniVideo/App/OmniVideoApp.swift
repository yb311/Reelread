import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var model: AppModel?
    private var waiting: [URL] = []

    #if DEBUG
    /// Tests run in the background, without a window or a Dock icon in the way.
    func applicationWillFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { NSApp.setActivationPolicy(.prohibited) }
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Files dropped on the Dock icon, or opened with the app.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let model { model.importFiles(urls) } else { waiting += urls }
    }

    func attach(_ model: AppModel) {
        self.model = model
        if !waiting.isEmpty { model.importFiles(waiting); waiting = [] }
    }

    /// Work continues with the window closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A model loaded for this app would otherwise stay in memory.
    func applicationWillTerminate(_ notification: Notification) {
        let done = DispatchSemaphore(value: 0)
        Task.detached { await LMStudioLoader.shared.unloadAll(); done.signal() }
        _ = done.wait(timeout: .now() + 1.5)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.content.userInfo["item"] as? String
        await MainActor.run {
            NSApp.activate()
            if let id { model?.open(id) }
        }
    }
}

@main
struct OmniVideoApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model: AppModel?
    @State private var failure: String?

    private static var isTesting: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init() {
        guard !Self.isTesting else { return }
        do { _model = State(initialValue: try AppModel.live()) } catch { _failure = State(initialValue: error.localizedDescription) }
    }

    var body: some Scene {
        Window("Reelread", id: "main") {
            Group {
                if let model {
                    RootView()
                        .environment(model)
                        .environment(model.library)
                        .environment(model.settings)
                        .environment(model.processor)
                        .preferredColorScheme(model.settings.theme.scheme)
                        .onAppear {
                            delegate.attach(model)
                            model.processor.kick()
                            model.processor.readMissingText()
                            #if DEBUG
                            DebugDriver.start(model)
                            #endif
                        }
                } else {
                    EmptyHint(symbol: "externaldrive.badge.exclamationmark", title: L("资料库打不开"), detail: failure ?? "")
                }
            }
            .frame(minWidth: 940, minHeight: 600)
        }
        .defaultSize(width: 1360, height: 860)
        .windowStyle(.hiddenTitleBar)
        .commands { if let model { AppCommands(model: model) } }

        Settings {
            if let model {
                SettingsView()
                    .environment(model)
                    .environment(model.library)
                    .environment(model.settings)
                    .environment(model.processor)
                    .preferredColorScheme(model.settings.theme.scheme)
                    .id(model.settings.language)
            }
        }
    }
}

struct AppCommands: Commands {
    let model: AppModel
    @AppStorage("showsSidebar") private var showsSidebar = true

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L("导入…")) { model.chooseFiles() }.keyboardShortcut("o")
            Button(L("导入并选择处理方式…")) { model.chooseFiles(asking: true) }.keyboardShortcut("o", modifiers: [.command, .shift])
            Divider()
            Button(L("导出…")) { model.export = .init(ids: model.openID.map { [$0] } ?? Array(model.selection)) }
                .keyboardShortcut("e").disabled(model.openID == nil && model.selection.isEmpty)
        }
        CommandGroup(after: .textEditing) {
            Button(L("搜索所有视频")) { model.openID = nil; model.focusSearch += 1 }.keyboardShortcut("k")
        }
        CommandGroup(replacing: .sidebar) {
            Button(showsSidebar ? L("隐藏边栏") : L("显示边栏")) { showsSidebar.toggle() }.keyboardShortcut("s", modifiers: [.command, .control]).disabled(model.openID != nil)
        }
        CommandMenu(L("处理")) {
            Button(model.processor.isPaused ? L("继续队列") : L("暂停队列")) { model.processor.setPaused(!model.processor.isPaused) }
            Button(L("全部停止")) { model.processor.stopAll() }
        }
    }
}
