import Foundation

/// ファイル変更を監視するクラス。
///
/// - ポーリングは行わず、DispatchSource のファイルシステムイベント（kqueue）を使用する。
/// - ディレクトリ監視とファイル自体の監視を組み合わせることで、「一時ファイル→リネーム」のアトミック差し替え、
///   インプレース書き換え、削除、新規作成のすべてに反応する。
/// - イベント検知後は指定ミリ秒（既定 100ms）のデバウンスを行ってからコールバックを呼ぶ。
public final class FileWatcher {
    public let fileURL: URL
    public let directoryURL: URL
    public let debounceMs: Int

    private let queue: DispatchQueue
    private let onChange: () -> Void

    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var fileSource: DispatchSourceFileSystemObject?
    private var fileFD: Int32 = -1
    private var debounceWorkItem: DispatchWorkItem?
    private var isRunning: Bool = false

    public init(fileURL: URL,
                debounceMs: Int = 100,
                queue: DispatchQueue? = nil,
                onChange: @escaping () -> Void) {
        self.fileURL = fileURL
        self.directoryURL = fileURL.deletingLastPathComponent()
        self.debounceMs = debounceMs
        let qName = "StudioLamp.FileWatcher.\(fileURL.lastPathComponent)"
        self.queue = queue ?? DispatchQueue(label: qName)
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    public func start() {
        queue.async { [weak self] in
            guard let self = self, !self.isRunning else { return }
            self.isRunning = true
            self.startDirectorySource()
            self.attachFileSource()
        }
    }

    public func stop() {
        queue.sync { [weak self] in
            guard let self = self, self.isRunning else { return }
            self.isRunning = false
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil

            self.detachFileSource()

            if let source = self.dirSource {
                self.dirSource = nil
                source.cancel()
            }
            self.dirFD = -1
        }
    }

    private func startDirectorySource() {
        // ディレクトリが存在しない場合は作成を試みる
        if !FileManager.default.fileExists(atPath: directoryURL.path) {
            try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }

        let fd = open(directoryURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        self.dirFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .link],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleDebouncedChange()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        self.dirSource = source
    }

    private func attachFileSource() {
        detachFileSource()

        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let fd = open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        self.fileFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .delete, .rename],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleDebouncedChange()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        self.fileSource = source
    }

    private func detachFileSource() {
        if let source = fileSource {
            fileSource = nil
            source.cancel()
        }
        fileFD = -1
    }

    private func scheduleDebouncedChange() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isRunning else { return }
            self.attachFileSource()
            self.onChange()
        }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + .milliseconds(debounceMs), execute: item)
    }

    /// デバウンスを待たずに即時コールバックを呼ぶ（初期読み取り用）。
    public func triggerNow() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.attachFileSource()
            self.onChange()
        }
    }
}
