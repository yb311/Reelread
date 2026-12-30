import SwiftUI

/// What can be recorded, for the menus it is in.
struct RecordMenu: View {
    @Bindable var recorder: Recorder

    var body: some View {
        Group {
            Button(L("屏幕和声音…"), systemImage: "macwindow") { recorder.start(.screen) }
            Button(L("只录电脑里的声音…"), systemImage: "speaker.wave.2") { recorder.start(.sound) }
            Button(L("只录麦克风"), systemImage: "mic") { recorder.start(.microphone) }
        }
        .disabled(recorder.isBusy)
        Toggle(L("录电脑时也录我的麦克风"), isOn: $recorder.hearsMicrophone)
    }
}

/// How long it has been recording.
struct RecordingClock: View {
    let recorder: Recorder

    var body: some View {
        if recorder.state == .recording {
            Label(Timecode.string(recorder.seconds), systemImage: "record.circle").labelStyle(.titleAndIcon).monospacedDigit()
        } else { Label(L("正在保存录制…"), systemImage: "record.circle") }
    }
}

/// Shows a recording in the sidebar, with stop.
struct RecordPanel: View {
    @Environment(Recorder.self) private var recorder

    var body: some View {
        if recorder.state != .idle {
            HStack(spacing: 9) {
                Circle().fill(recorder.state == .recording ? Theme.signal : Theme.muted).frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    switch recorder.state {
                    case .choosing: Text(L("选一个窗口或屏幕…")).font(.label)
                    case .finishing: Text(L("正在保存录制…")).font(.label)
                    default:
                        Text(Timecode.string(recorder.seconds)).font(.label).monospacedDigit()
                        Text(what).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
                .foregroundStyle(Theme.ink)
                Spacer(minLength: 0)
                if recorder.state == .choosing { Button(L("取消")) { recorder.cancel() }.buttonStyle(.smallSoft) }
                if recorder.state == .recording { Button(L("停止")) { Task { await recorder.stop() } }.buttonStyle(.flat(.main, height: 28)) }
            }
            .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 11)
            .background(Theme.soft, in: .rect(cornerRadius: Theme.panel))
        }
    }

    private var what: String {
        switch recorder.mode {
        case .screen: recorder.hearsMicrophone ? L("屏幕、声音和麦克风") : L("屏幕和声音")
        case .sound: recorder.hearsMicrophone ? L("电脑里的声音和麦克风") : L("电脑里的声音")
        case .microphone: L("麦克风")
        }
    }
}
