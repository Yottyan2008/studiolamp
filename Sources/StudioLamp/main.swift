import Foundation
import AppKit
import StudioLampCore

// ソケット相手が先に閉じても SIGPIPE で落ちないようにする。
signal(SIGPIPE, SIG_IGN)

// `--headless` は UI なしで状態機械とソケットだけを動かす（結合確認用）。
// 通常起動は SwiftUI の MenuBarExtra アプリ。
if CommandLine.arguments.contains("--headless") {
    let controller = LampController.shared
    controller.start()
    if controller.serverRunning {
        print("StudioLamp headless: listening on \(AppPaths.socketFile.path)")
    } else {
        print("StudioLamp headless: ソケットを開けませんでした: \(controller.serverError ?? "unknown")")
        exit(1)
    }
    signal(SIGINT) { _ in
        LampController.shared.stop()
        exit(0)
    }
    signal(SIGTERM) { _ in
        LampController.shared.stop()
        exit(0)
    }
    RunLoop.main.run()
} else {
    StudioLampApp.main()
}
