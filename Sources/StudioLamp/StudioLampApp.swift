import SwiftUI
import AppKit
import WidgetKit
import StudioLampCore

struct StudioLampApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = LampController.shared
    @StateObject private var touchController = TouchController.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView(controller: controller, touchController: touchController)
        } label: {
            MenuBarLabel(controller: controller)
        }
        .menuBarExtraStyle(.window)

        // ダッシュボードのメニューボタン →「設定…」（⌘,）で開く（RunCat Neo と同じ導線）。
        Settings {
            SettingsView(controller: controller)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // ウィジェット（返答待ちタイマー）へ App Group 経由で状態を渡す。GUI 起動で、かつ
        // App Group が設定されたビルド（Team ID 付き署名）の時だけ。
        LampController.shared.widgetPublishingEnabled = WidgetSharing.fileURL != nil
        LampController.shared.onWidgetSnapshotWritten = {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSharing.widgetKind)
        }
        LampController.shared.start()
        TouchController.shared.start()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            LampController.shared.handleWake()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        LampController.shared.stop()
        TouchController.shared.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
