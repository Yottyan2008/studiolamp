import Foundation
import StudioLampCore

// StudioLamp へイベントを送る CLI。
signal(SIGPIPE, SIG_IGN)
// 例:
//   lampctl event waiting_permission --source claude-code --session abc --ttl 600
//   lampctl clear --session abc
//   lampctl status

func writeSTDERR(_ text: String) {
    FileHandle.standardError.write(Data(text.utf8))
}

func usage() -> String {
    """
    usage:
      lampctl event <state> --source <名前> --session <ID> [--ttl 秒]
      lampctl clear --session <ID>
      lampctl status [--json]

    state: waiting_permission | waiting_input | error | finished | idle | timer_expired

    接続先: \(AppPaths.socketFile.path)
    """
}

func fail(_ message: String, code: Int32 = 2) -> Never {
    writeSTDERR(message + "\n")
    exit(code)
}

struct ParsedArguments {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var switches: Set<String> = []
}

func parse(_ arguments: [String], valueFlags: Set<String>, switchFlags: Set<String>) -> ParsedArguments {
    var result = ParsedArguments()
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument.hasPrefix("--") {
            let name = String(argument.dropFirst(2))
            if switchFlags.contains(name) {
                result.switches.insert(name)
            } else if valueFlags.contains(name) {
                guard index + 1 < arguments.count else {
                    fail("--\(name) の値がありません")
                }
                result.flags[name] = arguments[index + 1]
                index += 1
            } else {
                fail("未知のオプションです: \(argument)")
            }
        } else {
            result.positional.append(argument)
        }
        index += 1
    }
    return result
}

func pad(_ value: String, _ width: Int) -> String {
    if value.count >= width { return value }
    return value + String(repeating: " ", count: width - value.count)
}

func printStatus(_ status: LampStatus) {
    print("表示: \(status.displayName) (\(status.display))")
    print("理由: \(status.reason)")
    print("バックエンド: \(status.backend)")
    if let pMode = status.patternMode {
        print("パターン: \(pMode == "custom" ? "カスタム" : "既定")")
    }
    print("")

    let order = ["cpu", "gpu", "soc", "ssd"]
    let labels = ["cpu": "CPU", "gpu": "GPU", "soc": "SoC", "ssd": "SSD"]
    let temperatures = order.compactMap { key -> String? in
        guard let value = status.temperatures[key]?.value else { return nil }
        return "\(labels[key] ?? key) \(value)"
    }
    print("温度: " + temperatures.joined(separator: " / "))
    if !status.fans.isEmpty {
        print("ファン: " + status.fans.joined(separator: " / "))
    }
    if let error = status.sensorError {
        print("センサー: \(error)")
    }
    print(String(format: "基本輝度: %d/255 (%d%%)", status.baseBrightness,
                 Int((Double(status.baseBrightness) / 255.0 * 100).rounded())))
    if let value = status.representativeValue {
        print("代表温度: \(status.representative) (\(value))")
    } else {
        print("代表温度: \(status.representative)")
    }
    print("")

    print("セッション: \(status.sessions.count)件")
    if status.sessions.isEmpty {
        print("  （なし）")
    } else {
        for session in status.sessions {
            let sourceLabel = session.channel == "file" ? "\(session.source) (file)" : session.source
            print("  \(pad(session.session, 14)) \(pad(session.state, 20)) \(pad(sourceLabel, 16)) 残り \(Int(session.expiresIn))秒")
        }
    }
    print("")

    print("履歴: \(status.history.count)件")
    for entry in status.history {
        let time = entry.time
        let sourceLabel = entry.channel == "file" ? "\(entry.source) (file)" : entry.source
        print("  \(time)  \(entry.action == "clear" ? "解除" : (entry.state ?? "?"))  \(sourceLabel)  \(entry.session)")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    print(usage())
    exit(2)
}

let rest = Array(arguments.dropFirst())

do {
    switch command {
    case "event":
        let parsed = parse(rest, valueFlags: ["source", "session", "ttl"], switchFlags: [])
        guard let state = parsed.positional.first else {
            fail("state を指定してください\n\n" + usage())
        }
        guard let source = parsed.flags["source"], !source.isEmpty else {
            fail("--source を指定してください")
        }
        guard let session = parsed.flags["session"], !session.isEmpty else {
            fail("--session を指定してください")
        }
        var ttl: Double?
        if let raw = parsed.flags["ttl"] {
            guard let value = Double(raw), value >= 1 else {
                fail("--ttl は 1 以上の秒数で指定してください")
            }
            ttl = value
        }
        let request = LampRequest(cmd: "event", state: state, source: source, session: session, ttl: ttl)
        let response = try SocketClient.send(request)
        if response.ok {
            print(response.message ?? "登録しました")
            if let status = response.status {
                print("表示: \(status.displayName) — \(status.reason)")
            }
            exit(0)
        } else {
            fail(response.error ?? "失敗しました", code: 2)
        }

    case "clear":
        let parsed = parse(rest, valueFlags: ["session"], switchFlags: [])
        guard let session = parsed.flags["session"], !session.isEmpty else {
            fail("--session を指定してください")
        }
        let request = LampRequest(cmd: "clear", session: session)
        let response = try SocketClient.send(request)
        if response.ok {
            print(response.message ?? "解除しました")
            if let status = response.status {
                print("表示: \(status.displayName) — \(status.reason)")
            }
            exit(0)
        } else {
            fail(response.error ?? "失敗しました", code: 2)
        }

    case "status":
        let parsed = parse(rest, valueFlags: [], switchFlags: ["json"])
        let response = try SocketClient.send(LampRequest(cmd: "status"))
        guard response.ok, let status = response.status else {
            fail(response.error ?? "状態を取得できません", code: 1)
        }
        if parsed.switches.contains("json") {
            print(try String(data: LampProtocol.encoder.encode(status), encoding: .utf8) ?? "{}")
        } else {
            printStatus(status)
        }
        exit(0)

    case "help", "-h", "--help":
        print(usage())
        exit(0)

    default:
        fail("未知のコマンドです: \(command)\n\n" + usage())
    }
} catch {
    writeSTDERR("\(error)\n")
    exit(1)
}
