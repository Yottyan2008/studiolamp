import SwiftUI
import AppKit
import StudioLampCore

// MARK: - 設定ウィンドウ
//
// RunCat Neo と同じく、ダッシュボードのメニューボタン →「設定…」で開く
// SwiftUI の Settings シーン（タブ付き）。RunCat Neo のコードは流用せず、導線だけを揃えている。
// 値は config.json（LampController → ConfigStore）に保存される。

struct SettingsView: View {
    @ObservedObject var controller: LampController

    var body: some View {
        TabView {
            TimerSettingsTab(controller: controller)
                .tabItem { Label("返答待ちタイマー", systemImage: "hourglass") }
            GeneralSettingsTab(controller: controller)
                .tabItem { Label("一般", systemImage: "gearshape") }
        }
        .frame(width: 520, height: 520)
    }
}

// MARK: タイマー

private struct TimerSettingsTab: View {
    @ObservedObject var controller: LampController
    private let sounds = LampController.availableSystemSounds()

    private var settings: ResponseTimerSettings { controller.timerSettings }

    var body: some View {
        Form {
            Section {
                Toggle("返答待ちタイマーを使う", isOn: binding(\.enabled))
                Stepper(value: binding(\.defaultMinutes),
                        in: ResponseTimerSettings.minMinutes...ResponseTimerSettings.maxMinutes,
                        step: ResponseTimerSettings.minuteStep) {
                    LabeledContent("既定の時間", value: "\(settings.defaultMinutes) 分")
                }
                .disabled(!settings.enabled)
            } footer: {
                Text("Claude Code が返答を終えてから、この時間内に次の指示を送らないと音とランプで知らせます（プロンプトキャッシュは約 1 時間で切れます）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("音") {
                Toggle("期限切れで音を鳴らす", isOn: binding(\.soundEnabled))
                Stepper(value: binding(\.soundIntervalMinutes),
                        in: ResponseTimerSettings.minSoundInterval...ResponseTimerSettings.maxSoundInterval) {
                    LabeledContent("返答するまで繰り返す間隔", value: "\(settings.soundIntervalMinutes) 分")
                }
                .disabled(!settings.soundEnabled)
                HStack {
                    Picker("サウンド", selection: binding(\.soundName)) {
                        ForEach(soundChoices, id: \.self) { Text($0).tag($0) }
                    }
                    Button("試聴") { controller.testSound() }
                }
                .disabled(!settings.soundEnabled)
            }

            Section {
                if settings.folders.isEmpty {
                    Text("フォルダ別の設定はありません（すべて既定の時間）")
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.folders.keys.sorted(), id: \.self) { path in
                    FolderRow(controller: controller, path: path)
                }
                HStack {
                    Button("フォルダを追加…") { addFolderWithPanel() }
                    if !waitingCandidates.isEmpty {
                        Menu("待ち中のセッションから追加") {
                            ForEach(waitingCandidates, id: \.self) { cwd in
                                Button(abbreviate(cwd)) { addFolder(cwd) }
                            }
                        }
                        .fixedSize()
                    }
                }
            } header: {
                Text("フォルダ別の設定")
            } footer: {
                Text("セッションの作業フォルダ（サブフォルダを含む）に最も長く一致する設定が使われます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var soundChoices: [String] {
        sounds.contains(settings.soundName) ? sounds : [settings.soundName] + sounds
    }

    /// 待ち中のセッションの cwd のうち、まだフォルダ設定に無いもの。
    private var waitingCandidates: [String] {
        let existing = Set(settings.folders.keys)
        return Array(Set(controller.responseTimers.map { ResponseTimerSettings.normalizeFolder($0.cwd) }))
            .filter { !existing.contains($0) && $0 != "/" }
            .sorted()
    }

    private func binding<T>(_ keyPath: WritableKeyPath<ResponseTimerSettings, T>) -> Binding<T> {
        Binding(
            get: { controller.timerSettings[keyPath: keyPath] },
            set: { value in controller.updateTimerSettings { $0[keyPath: keyPath] = value } }
        )
    }

    private func addFolder(_ path: String) {
        let key = ResponseTimerSettings.normalizeFolder(path)
        controller.updateTimerSettings { settings in
            if settings.folders[key] == nil {
                settings.folders[key] = FolderTimerOverride(enabled: true, minutes: settings.defaultMinutes)
            }
        }
    }

    private func addFolderWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "追加"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            addFolder(url.path)
        }
    }
}

private struct FolderRow: View {
    @ObservedObject var controller: LampController
    let path: String

    private var override: FolderTimerOverride {
        controller.timerSettings.folders[path] ?? FolderTimerOverride()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(abbreviate(path))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Spacer()
                Button(role: .destructive) {
                    controller.updateTimerSettings { $0.folders.removeValue(forKey: path) }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("この設定を削除")
            }
            HStack {
                Toggle("通知する", isOn: Binding(
                    get: { override.enabled },
                    set: { value in update { $0.enabled = value } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                Spacer()
                Stepper(value: Binding(
                    get: { override.minutes ?? controller.timerSettings.defaultMinutes },
                    set: { value in update { $0.minutes = value } }
                ), in: ResponseTimerSettings.minMinutes...ResponseTimerSettings.maxMinutes,
                   step: ResponseTimerSettings.minuteStep) {
                    Text(override.enabled
                         ? "\(override.minutes ?? controller.timerSettings.defaultMinutes) 分"
                         : "OFF")
                        .monospacedDigit()
                        .foregroundStyle(override.enabled ? .primary : .secondary)
                }
                .disabled(!override.enabled)
                .fixedSize()
            }
        }
        .padding(.vertical, 2)
    }

    private func update(_ mutate: @escaping (inout FolderTimerOverride) -> Void) {
        controller.updateTimerSettings { settings in
            var value = settings.folders[path] ?? FolderTimerOverride()
            mutate(&value)
            settings.folders[path] = value
        }
    }
}

// MARK: 一般

private struct GeneralSettingsTab: View {
    @ObservedObject var controller: LampController

    var body: some View {
        Form {
            Section("設定ファイル") {
                LabeledContent("場所", value: abbreviate(AppPaths.appSupportDirectory.path))
                Button("設定フォルダを開く") {
                    NSWorkspace.shared.open(AppPaths.appSupportDirectory)
                }
            }
            Section("ランプ") {
                LabeledContent("LED バックエンド", value: controller.backendName)
                LabeledContent("点滅パターン", value: controller.patternMode == "custom" ? "カスタム（patterns.json）" : "既定")
            }
        }
        .formStyle(.grouped)
    }
}

/// ホームフォルダを ~ に縮めて表示する。
func abbreviate(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}
