import SwiftUI
import AppKit
import StudioLampCore

// MARK: - メニューバー表示

struct MenuBarLabel: View {
    @ObservedObject var controller: LampController

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbolName)
            Text(text)
                .monospacedDigit()
        }
        .accessibilityLabel("StudioLamp \(text) \(controller.displayReason)")
    }

    private var symbolName: String {
        let state = controller.displayState
        guard state != .base else {
            if let cpu = controller.sensor.cpu, cpu >= 90 { return "thermometer.high" }
            return "thermometer.medium"
        }
        // モックの点滅をアイコンの塗り／抜きで表す。
        if controller.lampBrightness < 0.5 {
            return state.symbolName.replacingOccurrences(of: ".fill", with: "")
        }
        return state.symbolName
    }

    private var text: String {
        let mode = controller.representativeMode
        let prefix: String
        switch mode {
        case "gpuMax": prefix = "GPU"
        case "socMax": prefix = "SoC"
        case "ssdMax": prefix = "SSD"
        case "hottest": prefix = "MAX"
        default: prefix = "CPU"
        }
        let value = controller.sensor.representative(mode)
        guard let value = value, value.isFinite else { return "\(prefix) —" }
        return String(format: "%@ %.0f°", prefix, value)
    }
}

// MARK: - ダッシュボード（プルダウン）
//
// RunCat Neo のダッシュボードと同じ考え方で、指標ごとに
// 「タイトル＋大きな値＋バー」のカードを並べる。
// データの供給元は従来どおり LampController／SensorReader／Config で、
// ここは表示層だけを差し替えている。

struct MenuView: View {
    @ObservedObject var controller: LampController
    @ObservedObject var touchController: TouchController
    @Environment(\.openSettings) private var openSettings

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                temperatureGrid
                touchCard
                lampCard
                fanCard
                timerCard
                eventCard
                controlCard
                statusLine
                quitButton
            }

            .padding(12)
        }
        .frame(width: 352, height: 640)
    }

    // MARK: タッチ状態カード

    private var touchCard: some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Label("タッチ", systemImage: "hand.tap")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Toggle("有効", isOn: Binding(
                        get: { touchController.settings.enabled },
                        set: { touchController.setEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                Text(touchStateLabel)
                    .font(.callout)
                    .foregroundStyle(touchStateColor)
                Text(touchController.snapshot.statusNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("スクロール: \(touchController.settings.scrollVariant) ・ momentum: \(touchController.settings.scrollMomentum ? "ON" : "OFF")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text("アクセシビリティ: \(touchController.snapshot.accessibilityTrusted ? "許可済み" : "未許可")")
                    Text("入力監視: \(inputMonitoringLabel)")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("アクセシビリティを開く") {
                        touchController.openAccessibilitySettings()
                    }
                    Button("入力監視を開く") {
                        touchController.openInputMonitoringSettings()
                    }
                    Button("ログ") {
                        touchController.openLog()
                    }
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
        }
    }

    private var inputMonitoringLabel: String {
        switch touchController.snapshot.inputMonitoringStatus {
        case .granted: return "許可済み"
        case .denied: return "拒否"
        case .notDetermined: return "未要求"
        }
    }

    private var touchStateLabel: String {
        switch touchController.snapshot.state {
        case .connected: return "接続中"
        case .waitingForDevice: return "未接続"
        case .waitingForDisplay: return "ディスプレイ待ち"
        case .seizeFailed: return "seize失敗"
        case .permissionRequired: return "権限不足"
        case .error: return "エラー"
        case .stopped: return touchController.settings.enabled ? "停止中" : "無効"
        }
    }

    private var touchStateColor: Color {
        switch touchController.snapshot.state {
        case .connected: return .green
        case .seizeFailed, .permissionRequired, .error: return .orange
        default: return .secondary
        }
    }

    // MARK: ランプ状態カード

    private var lampCard: some View {
        DashboardCard {
            HStack(spacing: 12) {
                LampIndicator(level: controller.lampBrightness)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("StudioLamp")
                            .font(.headline)
                        Text(controller.displayState.displayName)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(color(for: controller.displayState).opacity(0.18)))
                            .foregroundStyle(color(for: controller.displayState))
                    }
                    Text(controller.displayReason)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("バックエンド: \(backendLabel) ・ パターン: \(controller.patternMode == "custom" ? "カスタム" : "既定")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if controller.backendName == "mock" {
                        Text(String(format: "輝度 %d / 255（モック）", Int((controller.lampBrightness * 255).rounded())))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let note = controller.backendNote {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: 温度カード

    private var temperatureGrid: some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                temperatureCard(title: "CPU", value: controller.sensor.cpu, modeKey: "cpuMax")
                temperatureCard(title: "GPU", value: controller.sensor.gpu, modeKey: "gpuMax")
                temperatureCard(title: "SoC", value: controller.sensor.soc, modeKey: "socMax")
                temperatureCard(title: "SSD", value: controller.sensor.ssd, modeKey: "ssdMax")
            }
            if !controller.sensor.cpuDetails.isEmpty {
                Text("CPU内訳: " + controller.sensor.cpuDetails
                    .map { "\($0.label) \(SensorFormat.temperature($0.value))" }
                    .joined(separator: " ・ "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }
            if let error = controller.sensor.errorText {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 2)
            } else if let updated = controller.sensor.updatedAt {
                Text("更新 \(Self.clockFormatter.string(from: updated)) ・ 2秒間隔")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }
        }
    }

    private func temperatureCard(title: String, value: Double?, modeKey: String) -> some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if isRepresentative(modeKey: modeKey, value: value) {
                        Text("代表")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer(minLength: 0)
                }
                Text(SensorFormat.temperature(value))
                    .font(.system(.title, design: .rounded).weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(value == nil ? Color.secondary : Color.primary)
                MeterBar(fraction: value.map { min(max($0 / 100.0, 0), 1) } ?? 0)
            }
        }
    }

    private func isRepresentative(modeKey: String, value: Double?) -> Bool {
        if controller.representativeMode == modeKey { return true }
        guard controller.representativeMode == "hottest", let value = value, value.isFinite else { return false }
        let all = [controller.sensor.cpu, controller.sensor.gpu, controller.sensor.soc, controller.sensor.ssd]
            .compactMap { $0 }
        return !all.isEmpty && value == all.max()
    }

    // MARK: ファンカード

    private var fanCard: some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("ファン")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if controller.sensor.fans.isEmpty {
                    Text("—")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.sensor.fans, id: \.index) { fan in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("ファン \(fan.index + 1)")
                                    .font(.callout)
                                Spacer()
                                Text(SensorFormat.rpm(fan.rpm))
                                    .font(.callout)
                                    .monospacedDigit()
                            }
                            MeterBar(fraction: fanFraction(fan))
                        }
                    }
                }
            }
        }
    }

    private func fanFraction(_ fan: FanValue) -> Double {
        let scale = fan.maxRPM.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 3000
        return min(max(fan.rpm / scale, 0), 1)
    }

    // MARK: イベントカード

    private var eventCard: some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 6) {
                Text("イベント")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if controller.sessions.isEmpty {
                    Text("待ち中のセッションなし")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.sessions.prefix(8)) { session in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(color(for: session.state))
                                .frame(width: 7, height: 7)
                            Text(session.state.displayName)
                                .font(.caption)
                            Text(session.channel == .file ? "\(session.source) (file)" : session.source)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Text(shortSession(session.sessionID))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("残り \(remaining(session.expiresIn))")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                Text("履歴")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if controller.history.isEmpty {
                    Text("まだイベントはありません")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.history.prefix(5)) { record in
                        HStack(spacing: 6) {
                            Text(Self.clockFormatter.string(from: record.date))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(record.actionLabel)
                                .font(.caption2)
                            Text(record.channel == .file ? "\(record.source) (file)" : record.source)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Text(shortSession(record.session))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: 操作（フッター）

    private var controlCard: some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("基本輝度")
                        .font(.callout)
                    Spacer()
                    Text("\(Int((Double(controller.baseBrightness) / 255.0 * 100).rounded()))%")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(controller.baseBrightness) },
                        set: { controller.setBaseBrightness(Int($0.rounded()), persist: false) }
                    ),
                    in: 0...255,
                    onEditingChanged: { editing in
                        if !editing {
                            controller.setBaseBrightness(controller.baseBrightness, persist: true)
                        }
                    }
                )

                HStack {
                    Text("代表温度")
                        .font(.callout)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { controller.representativeMode },
                        set: { controller.setRepresentativeMode($0) }
                    )) {
                        Text("CPU").tag("cpuMax")
                        Text("GPU").tag("gpuMax")
                        Text("SoC").tag("socMax")
                        Text("SSD").tag("ssdMax")
                        Text("最大").tag("hottest")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 90)
                }

                Divider()

                HStack {
                    Button("設定フォルダを開く") {
                        NSWorkspace.shared.open(AppPaths.appSupportDirectory)
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                    Spacer()
                    dashboardMenu
                }
            }
        }
    }

    // MARK: メニューボタン（RunCat Neo のダッシュボードメニューと同じ導線）

    private var dashboardMenu: some View {
        Menu {
            Button("設定…") { showSettings() }
                .keyboardShortcut(",", modifiers: .command)
            Button("設定フォルダを開く") {
                NSWorkspace.shared.open(AppPaths.appSupportDirectory)
            }
            Divider()
            Button("StudioLamp を終了") { NSApp.terminate(nil) }
        } label: {
            Label("メニュー", systemImage: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("設定などのメニュー")
    }

    private func showSettings() {
        // メニューバー常駐（accessory）アプリなので、先に前面化しないと設定ウィンドウが背面に出る。
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    // MARK: 返答待ちタイマーカード

    private var timerCard: some View {
        DashboardCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("返答待ちタイマー")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(controller.timerSettings.enabled ? "既定 \(controller.timerSettings.defaultMinutes) 分" : "OFF")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if controller.responseTimers.isEmpty {
                    Text("返答待ちのセッションなし")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.responseTimers.prefix(8)) { item in
                        HStack(spacing: 6) {
                            Image(systemName: item.expired ? "hourglass.bottomhalf.filled" : "hourglass")
                                .font(.caption)
                                .foregroundStyle(timerColor(item))
                            Text(item.folderName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(item.cwd)
                            Spacer()
                            Text(timerText(item))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(timerColor(item))
                            if item.expired && !item.dismissed {
                                Button("止める") {
                                    controller.dismissResponseTimer(sessionID: item.sessionID)
                                }
                                .buttonStyle(.link)
                                .font(.caption2)
                                .help("このセッションの期限切れ通知（ランプ・音）を止めます")
                            }
                        }
                    }
                }
            }
        }
    }

    private func timerText(_ item: ResponseTimerItem) -> String {
        guard item.minutes != nil else { return "OFF" }
        if item.expired { return item.dismissed ? "期限切れ（停止）" : "期限切れ" }
        return "残り \(remaining(item.remaining))"
    }

    private func timerColor(_ item: ResponseTimerItem) -> Color {
        if item.minutes == nil || item.dismissed { return .secondary }
        if item.expired { return color(for: .timerExpired) }
        return item.remaining < 600 ? .orange : .secondary
    }

    // MARK: 終了ボタン（パネル最下部に独立配置）

    private var quitButton: some View {
        Button {
            NSApp.terminate(nil)
        } label: {
            Text("終了")
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private var statusLine: some View {
        HStack {
            Text(controller.serverRunning ? "受付中" : "ソケット停止")
                .font(.caption2)
                .foregroundStyle(controller.serverRunning ? Color.secondary : Color.orange)
            Spacer()
            Text("StudioLamp")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
        .help(controller.serverError.map { "\(AppPaths.socketFile.path)\n\($0)" } ?? AppPaths.socketFile.path)
    }

    // MARK: 補助

    private var backendLabel: String {
        switch controller.backendName {
        case "real": return "実機（ヘルパー経由）"
        case "mock": return "モック"
        case "readonly": return "読み取り専用"
        default: return controller.backendName
        }
    }

    private func shortSession(_ id: String) -> String {
        if id.count <= 10 { return id }
        return String(id.prefix(8)) + "…"
    }

    private func remaining(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return "\(total / 3600)h" }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func color(for state: LampState) -> Color {
        switch state {
        case .waitingPermission: return .orange
        case .error: return .red
        case .waitingInput: return .blue
        case .finished: return .green
        case .idle: return .purple
        case .timerExpired: return .pink
        case .base: return .gray
        }
    }
}

// MARK: - パネルの外観について
//
// RunCat Neo (runcat-dev/RunCatNeo, Apache-2.0) のダッシュボードと同じく、
// MenuBarExtra（.window）のシステムパネルに Liquid Glass と外周の輪郭を任せる。
// ここで独自の glassEffect、角丸クリップ、ウィンドウ透明化を重ねないことで、
// コンテンツの角丸とウィンドウの角が別々になることを防ぐ。RunCat Neo のコードは
// 流用せず、実現方式だけを採用している。

// MARK: - カードの枠

private struct DashboardCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.11), lineWidth: 1)
            )
    }
}

// MARK: - バー

private struct MeterBar: View {
    var fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(Color.accentColor.opacity(0.75))
                    .frame(width: max(0, min(1, fraction)) * geometry.size.width)
            }
        }
        .frame(height: 5)
    }
}

// MARK: - ランプ表示
//
// 現在の表示フレーム（controller.lampBrightness）をそのまま映す。
// 実機バックエンドでも、実機へ送っているのと同じ波形・基本輝度連動の
// 明るさになるため、モック／実機を問わずプレビューとして機能する。

private struct LampIndicator: View {
    var level: Double

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.85))
                .frame(width: 46, height: 46)
            Circle()
                .fill(Color.white.opacity(0.06 + 0.94 * level))
                .frame(width: 36, height: 36)
                .shadow(color: .white.opacity(0.85 * level), radius: 8)
        }
        .overlay(Circle().strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1))
    }
}
