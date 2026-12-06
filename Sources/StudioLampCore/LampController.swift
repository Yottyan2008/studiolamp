import Foundation
import Combine
#if canImport(AppKit)
import AppKit
#endif

/// 状態機械・センサー・ソケット・LED バックエンドをつなぐ中心。
///
/// UI の更新はすべてメインスレッドで行う。ソケットからの要求は
/// メインへ同期して処理する（数ミリ秒で返る）。
public final class LampController: ObservableObject {
    public static let shared = LampController()

    // MARK: 公開状態（UI が購読する）

    @Published public private(set) var sensor: SensorSnapshot = .empty
    @Published public private(set) var displayState: LampState = .base
    @Published public private(set) var displayReason: String = LampEngine.baseReason()
    @Published public private(set) var displayCount: Int = 0
    @Published public private(set) var sessions: [SessionSummary] = []
    @Published public private(set) var history: [LampEventRecord] = []
    @Published public private(set) var baseBrightness: Int = LampConfig.defaultBaseBrightness
    @Published public private(set) var lampBrightness: Double = 0
    @Published public private(set) var serverRunning: Bool = false
    @Published public private(set) var serverError: String?
    @Published public private(set) var backendName: String = ""
    @Published public private(set) var backendNote: String?
    @Published public private(set) var patternMode: String = "default"
    public private(set) var patternTable: PatternTable = .default
    /// 返答待ちタイマーの評価結果（UI 用、1 秒粒度で更新）。
    @Published public private(set) var responseTimers: [ResponseTimerItem] = []
    @Published public private(set) var timerSettings: ResponseTimerSettings = ResponseTimerSettings()

    /// 期限切れ通知の音を鳴らす処理。既定はシステムサウンド。テストでは差し替える。
    public var playSound: (String) -> Void = LampController.playSystemSound

    /// ウィジェット用 JSON（App Group）への書き出しを行うか。GUI アプリだけが true にする
    /// （テストや headless 起動が本物のウィジェットの表示を上書きしないように既定は false）。
    public var widgetPublishingEnabled = false
    /// widget.json を書き換えた後に呼ばれる（アプリ側で WidgetCenter の再読み込みを頼む）。
    public var onWidgetSnapshotWritten: (() -> Void)?
    /// 直近の書き出し失敗（設定画面などでの診断用）。
    @Published public private(set) var widgetError: String?
    private var lastWidgetSnapshot: WidgetSnapshot?
    private var lastWidgetWrite: Date = .distantPast
    /// 中身が変わらなくても書き出し時刻だけ更新する間隔。ウィジェットはこれが古いと
    /// 「応答なし」と表示する（アプリが停止中を書けずに落ちた場合の検知）。
    public static let widgetHeartbeatInterval: TimeInterval = 60

    public let backend: LEDBackend

    // MARK: 内部

    private let engine: LampEngine
    private let reader: SensorReader
    private let configStore: ConfigStore
    private let sensorQueue = DispatchQueue(label: "StudioLamp.SensorReader")
    private var server: EventServer?
    private var animationTimer: Timer?
    private var sensorTimer: DispatchSourceTimer?
    private var fileWatcher: FileWatcher?
    private var patternsWatcher: FileWatcher?
    private var waitsWatcher: FileWatcher?
    private let timerTracker = ResponseTimerTracker()
    private var lastTimerEvaluation: Date = .distantPast
    private var started = false

    public init(engine: LampEngine = LampEngine(),
                reader: SensorReader = SensorReader(),
                configStore: ConfigStore = ConfigStore(),
                backend: LEDBackend = LEDBackendFactory.makeDefault()) {
        self.engine = engine
        self.reader = reader
        self.configStore = configStore
        self.backend = backend
        self.baseBrightness = configStore.config.baseBrightness
        self.timerSettings = configStore.config.responseTimer
        self.backendName = backend.name
        self.backendNote = backend.note
    }

    deinit {
        sensorTimer?.cancel()
        animationTimer?.invalidate()
        server?.stop()
    }

    // MARK: 起動・停止

    public func start() {
        guard !started else { return }
        started = true

        configStore.ensureFileExists()
        // 実機バックエンドはここで power オン＋現在の基本輝度を送る。
        // ヘルパーが無ければ内部で mock にフォールバックする。
        backend.begin(baseBrightness: configStore.config.brightnessFraction)
        refreshDisplay()
        startSensorTimer()
        startAnimationTimer()
        startServer()
        startFileWatchers()
        readSensorsNow()
    }

    public func stop() {
        animationTimer?.invalidate()
        animationTimer = nil
        sensorTimer?.cancel()
        sensorTimer = nil
        server?.stop()
        server = nil
        serverRunning = false
        fileWatcher?.stop()
        fileWatcher = nil
        patternsWatcher?.stop()
        patternsWatcher = nil
        waitsWatcher?.stop()
        waitsWatcher = nil
        publishWidgetSnapshot(items: [], appRunning: false)
        backend.shutdown()
    }

    private func startFileWatchers() {
        let eventsURL = AppPaths.eventsFile
        let patternsURL = AppPaths.patternsFile

        let fWatcher = FileWatcher(fileURL: eventsURL) { [weak self] in
            self?.reloadEventsFile()
        }
        fWatcher.start()
        fWatcher.triggerNow()
        self.fileWatcher = fWatcher

        let pWatcher = FileWatcher(fileURL: patternsURL) { [weak self] in
            self?.reloadPatternsFile()
        }
        pWatcher.start()
        pWatcher.triggerNow()
        self.patternsWatcher = pWatcher

        let wWatcher = FileWatcher(fileURL: AppPaths.waitsFile) { [weak self] in
            self?.reloadWaitsFile()
        }
        wWatcher.start()
        wWatcher.triggerNow()
        self.waitsWatcher = wWatcher
    }

    // MARK: 返答待ちタイマー

    /// waits.json を読み直す。無ければ待ちなし、壊れていれば直前の状態を維持する。
    public func reloadWaitsFile() {
        let url = AppPaths.waitsFile
        let waits: [ResponseWait]
        if !FileManager.default.fileExists(atPath: url.path) {
            waits = []
        } else {
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? WaitsFileParser.parse(data: data) else { return }
            waits = parsed
        }
        let apply = { [weak self] in
            guard let self = self else { return }
            self.timerTracker.setWaits(waits)
            self.updateResponseTimers(force: true)
            self.refreshDisplay()
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// タイマーを評価し、期限切れをランプ（.timer チャンネル）へ反映、必要なら音を鳴らす。
    /// メインスレッド専用。通常は refreshDisplay から 1 秒ごとに呼ばれる。
    public func updateResponseTimers(now: Date = Date(), force: Bool = false) {
        guard force || now.timeIntervalSince(lastTimerEvaluation) >= 1.0 else { return }
        lastTimerEvaluation = now
        let settings = configStore.config.responseTimer
        let items = timerTracker.evaluate(now: now, settings: settings)
        engine.syncSessions(timerTracker.lampEntries(items: items, now: now), channel: .timer)
        if timerTracker.shouldPlaySound(items: items, now: now, settings: settings) {
            playSound(settings.soundName)
        }
        let changed = items.map(\.sessionID) != responseTimers.map(\.sessionID)
            || items.map { Int($0.remaining.rounded()) } != responseTimers.map { Int($0.remaining.rounded()) }
            || items.map(\.expired) != responseTimers.map(\.expired)
            || items.map(\.dismissed) != responseTimers.map(\.dismissed)
            || items.map(\.minutes) != responseTimers.map(\.minutes)
        if changed { responseTimers = items }
        publishWidgetSnapshot(items: items, appRunning: true, now: now)
    }

    /// 中身が変わった時だけ widget.json を書き、ウィジェットの再読み込みを頼む。
    /// 残り時間はウィジェット側で進むので、毎秒の書き込みはしない。
    public func publishWidgetSnapshot(items: [ResponseTimerItem], appRunning: Bool, now: Date = Date()) {
        guard widgetPublishingEnabled else { return }
        let snapshot = WidgetSnapshot.make(items: items, appRunning: appRunning, now: now)
        let unchanged = lastWidgetSnapshot.map { $0.sameContent(as: snapshot) } ?? false
        if unchanged && now.timeIntervalSince(lastWidgetWrite) < Self.widgetHeartbeatInterval { return }
        if let error = WidgetSharing.write(snapshot) {
            widgetError = "\(error)"
            return
        }
        widgetError = nil
        lastWidgetSnapshot = snapshot
        lastWidgetWrite = now
        // 書き出し時刻だけの更新（生存通知）では再読み込みを頼まない（WidgetKit の予算を使わない）。
        if !unchanged { onWidgetSnapshotWritten?() }
    }

    /// 期限切れの通知（ランプ・音）をそのセッションだけ止める。次の Stop でまた有効になる。
    public func dismissResponseTimer(sessionID: String) {
        timerTracker.dismiss(sessionID: sessionID)
        updateResponseTimers(force: true)
        refreshDisplay()
    }

    public func updateTimerSettings(_ mutate: (inout ResponseTimerSettings) -> Void) {
        configStore.update { mutate(&$0.responseTimer) }
        timerSettings = configStore.config.responseTimer
        updateResponseTimers(force: true)
        refreshDisplay()
    }

    public func testSound() {
        playSound(configStore.config.responseTimer.soundName)
    }

    /// `/System/Library/Sounds` にあるシステムサウンド名の一覧。
    public static func availableSystemSounds() -> [String] {
        let dir = "/System/Library/Sounds"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.map { ($0 as NSString).deletingPathExtension }.sorted()
    }

    public static func playSystemSound(_ name: String) {
        #if canImport(AppKit)
        DispatchQueue.main.async {
            (NSSound(named: NSSound.Name(name)) ?? NSSound(named: NSSound.Name("Glass")))?.play()
        }
        #endif
    }

    public func reloadEventsFile(now: Date = Date()) {
        let url = AppPaths.eventsFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            // ファイルが無い場合は「ファイル入力なし」として扱う
            let apply = { [weak self] in
                self?.engine.syncFileSessions([])
                self?.refreshDisplay()
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
            return
        }
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            let entries = try EventsFileParser.parse(data: data, now: now)
            let apply = { [weak self] in
                self?.engine.syncFileSessions(entries)
                self?.refreshDisplay()
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        } catch {
            // 壊れたJSONは丸ごと無視して直前の状態を維持する
        }
    }

    public func reloadPatternsFile() {
        let url = AppPaths.patternsFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            // ファイル無し＝既定
            let apply = { [weak self] in
                guard let self = self else { return }
                self.patternTable = .default
                self.patternMode = "default"
                self.refreshDisplay()
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
            return
        }
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            let table = try PatternsFileParser.parse(data: data)
            let apply = { [weak self] in
                guard let self = self else { return }
                self.patternTable = table
                self.patternMode = "custom"
                self.refreshDisplay()
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        } catch {
            // 壊れたJSONは丸ごと無視して直前の状態を維持する
        }
    }

    private func startServer() {
        let server = EventServer { [weak self] request in
            guard let self = self else {
                return LampResponse.failure("アプリが終了処理中です")
            }
            return self.handle(request)
        }
        do {
            try server.start()
            self.server = server
            serverRunning = true
            serverError = nil
        } catch {
            serverRunning = false
            serverError = "\(error)"
        }
    }

    private func startAnimationTimer() {
        animationTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            self?.refreshDisplay()
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func startSensorTimer() {
        sensorTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: sensorQueue)
        timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let snapshot = self.reader.readOnce()
            DispatchQueue.main.async {
                self.sensor = snapshot
            }
        }
        timer.resume()
        sensorTimer = timer
    }

    public func readSensorsNow() {
        sensorQueue.async { [weak self] in
            guard let self = self else { return }
            let snapshot = self.reader.readOnce()
            DispatchQueue.main.async {
                self.sensor = snapshot
            }
        }
    }

    /// スリープ復帰後に SMC 接続を作り直す。
    public func handleWake() {
        sensorQueue.async { [weak self] in
            guard let self = self else { return }
            self.reader.reconnect()
            let snapshot = self.reader.readOnce()
            DispatchQueue.main.async {
                self.sensor = snapshot
            }
        }
    }

    // MARK: 表示の解決

    /// 20 Hz で呼ばれ、期限切れの掃除・表示の決定・バックエンドへの 1 フレーム送信を行う。
    public func refreshDisplay() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshDisplay() }
            return
        }

        let now = Date()
        updateResponseTimers(now: now)
        let snapshot = engine.snapshot()

        if snapshot.state != displayState
            || snapshot.reason != displayReason
            || snapshot.count != displayCount {
            displayState = snapshot.state
            displayReason = snapshot.reason
            displayCount = snapshot.count
        }
        // 残り時間の表示が 1 秒単位で変わるので、その粒度で更新する。
        if sessions.map({ Int($0.expiresIn.rounded()) }) != snapshot.sessions.map({ Int($0.expiresIn.rounded()) })
            || sessions.map(\.id) != snapshot.sessions.map(\.id) {
            sessions = snapshot.sessions
        }
        if history != engine.history {
            history = engine.history
        }

        let base = configStore.config.brightnessFraction
        let elapsed = now.timeIntervalSince(snapshot.since)
        let config = snapshot.pattern ?? patternTable.config(for: snapshot.state)
        let value = config.waveform(elapsed: elapsed) * min(1.0, max(0.0, base))
        let frame = LampFrame(
            brightness: value,
            state: snapshot.state,
            pattern: snapshot.state.pattern,
            timestamp: now
        )
        backend.apply(frame)
        if backendName != backend.name {
            backendName = backend.name
        }
        if backendNote != backend.note {
            backendNote = backend.note
        }
        let displayed = backend.displayBrightness ?? 0
        if abs(displayed - lampBrightness) > 0.001 {
            lampBrightness = displayed
        }
    }

    // MARK: 設定

    public func setBaseBrightness(_ value: Int, persist: Bool = false) {
        let clamped = min(255, max(0, value))
        configStore.update(persist: persist) { $0.baseBrightness = clamped }
        baseBrightness = configStore.config.baseBrightness
        refreshDisplay()
    }

    public var representativeMode: String {
        configStore.config.representativeTemperature
    }

    public func setRepresentativeMode(_ mode: String) {
        configStore.update { $0.representativeTemperature = mode }
        objectWillChange.send()
    }

    // MARK: ソケット要求の処理

    /// 任意のスレッドから呼ばれる。UI 状態を触るためメインへ寄せる。
    public func handle(_ request: LampRequest) -> LampResponse {
        if Thread.isMainThread {
            return handleOnMain(request)
        }
        return DispatchQueue.main.sync { [weak self] in
            self?.handleOnMain(request) ?? .failure("アプリが終了処理中です")
        }
    }

    private func handleOnMain(_ request: LampRequest) -> LampResponse {
        switch request.cmd.lowercased() {
        case "event":
            return handleEvent(request)
        case "clear":
            return handleClear(request)
        case "status":
            return LampResponse(ok: true, status: buildStatus())
        case "ping":
            return LampResponse(ok: true, message: "pong")
        default:
            return .failure("未知の cmd です: \(request.cmd)")
        }
    }

    private func handleEvent(_ request: LampRequest) -> LampResponse {
        guard let rawState = request.state,
              let state = LampState(rawValue: rawState) else {
            return .failure("state が不正です。waiting_permission / waiting_input / error / finished / idle / timer_expired のいずれか")
        }
        guard let session = request.session, !session.isEmpty else {
            return .failure("session を指定してください")
        }
        let source = request.source?.isEmpty == false ? request.source! : "unknown"
        do {
            let entry = try engine.postEvent(
                state: state,
                source: source,
                session: session,
                ttl: request.ttl
            )
            refreshDisplay()
            let ttl = max(0, entry.expiresAt.timeIntervalSinceNow)
            return LampResponse(
                ok: true,
                message: "\(state.rawValue) を登録しました（session=\(session), ttl=\(Int(ttl.rounded()))秒）",
                status: buildStatus()
            )
        } catch {
            return .failure("\(error)")
        }
    }

    private func handleClear(_ request: LampRequest) -> LampResponse {
        guard let session = request.session, !session.isEmpty else {
            return .failure("session を指定してください")
        }
        let removed = engine.clearSession(session)
        refreshDisplay()
        return LampResponse(
            ok: true,
            message: removed ? "セッション \(session) を解除しました" : "セッション \(session) は登録されていません",
            status: buildStatus()
        )
    }

    // MARK: ステータス

    public func buildStatus() -> LampStatus {
        let mode = configStore.config.representativeTemperature
        let representativeSensorValue = sensor.representative(mode)

        func temperature(_ value: Double?, details: [SensorValue]) -> TemperatureStatus {
            var map: [String: String] = [:]
            for detail in details {
                map[detail.label] = SensorFormat.temperature(detail.value)
            }
            return TemperatureStatus(value: SensorFormat.temperature(value), details: map)
        }

        var temperatures: [String: TemperatureStatus] = [:]
        temperatures["cpu"] = temperature(sensor.cpu, details: sensor.cpuDetails)
        temperatures["gpu"] = temperature(sensor.gpu, details: sensor.gpuDetails)
        temperatures["soc"] = temperature(sensor.soc, details: sensor.socDetails)
        temperatures["ssd"] = TemperatureStatus(value: SensorFormat.temperature(sensor.ssd), details: [:])

        return LampStatus(
            display: displayState.rawValue,
            displayName: displayState.displayName,
            reason: displayReason,
            count: displayCount,
            brightness: Int((lampBrightness * 255).rounded()),
            baseBrightness: configStore.config.baseBrightness,
            backend: backendName,
            representative: mode,
            representativeValue: representativeSensorValue.map { SensorFormat.temperature($0) },
            temperatures: temperatures,
            fans: sensor.fans.map { "FAN\($0.index) \(SensorFormat.rpm($0.rpm))" },
            sensorUpdatedAt: LampProtocol.isoString(sensor.updatedAt),
            sensorError: sensor.errorText,
            sessions: sessions.map {
                SessionStatus(
                    session: $0.sessionID,
                    state: $0.state.rawValue,
                    source: $0.source,
                    expiresIn: $0.expiresIn.rounded(),
                    channel: $0.channel.rawValue
                )
            },
            history: history.map {
                HistoryStatus(
                    time: LampProtocol.isoString($0.date) ?? "",
                    action: $0.action.rawValue,
                    state: $0.state?.rawValue,
                    source: $0.source,
                    session: $0.session,
                    channel: $0.channel?.rawValue
                )
            },
            socket: AppPaths.socketFile.path,
            patternMode: patternMode,
            timers: responseTimers.map {
                TimerStatus(
                    session: $0.sessionID,
                    cwd: $0.cwd,
                    minutes: $0.minutes,
                    remaining: $0.remaining.rounded(),
                    expired: $0.expired,
                    dismissed: $0.dismissed
                )
            }
        )
    }
}
