import Foundation
import StudioLampCore

// 読み取り専用の調査ツール。SMC の値を眺めるだけで、書き込みは一切しない。

func usage() {
    print("""
    usage: smcscan [--key KEY]... [--prefix P]... [--hid]
      --key KEY      指定キーを表示（複数可）
      --prefix P     4文字キーの先頭 P で始まるキーを総当たり（T / F / Tp / Tg など）
      --hid          IOHID の温度センサー名も列挙（利用できる場合のみ）
    いずれも省略時は既定の調査セットを表示する。
    """)
}

var keys: [String] = []
var prefixes: [String] = []
var showHID = false
var showSummary = false

var args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--key":
        i += 1
        if i < args.count { keys.append(args[i]) }
    case "--prefix":
        i += 1
        if i < args.count { prefixes.append(args[i]) }
    case "--hid":
        showHID = true
    case "--summary":
        showSummary = true
    case "-h", "--help":
        usage()
        exit(0)
    default:
        usage()
        exit(2)
    }
    i += 1
}

guard let smc = SMCClient() else {
    print("AppleSMC を開けませんでした")
    exit(1)
}

if showSummary {
    let families = ["TPD", "TRD", "TVD", "Te0", "Tex", "Tg0", "Tg1", "Tg2", "Tg3", "Ts0", "Tsx", "TC", "TH0", "TPM", "TPS", "TB0", "TBB", "Tp0", "Tp1", "Tp2", "Tpx"]
    for family in families {
        var maxValue: Double = -999
        var maxKey = "-"
        var count = 0
        if family.count == 4 {
            if let v = smc.readNumber(family), v.isFinite, v > -100, v < 300 {
                maxValue = v; maxKey = family; count = 1
            }
        } else {
            let all = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
            for c in all {
                let key = family + String(c)
                guard key.utf8.count == 4, let v = smc.readNumber(key), v.isFinite, v > -100, v < 300 else { continue }
                count += 1
                if v > maxValue { maxValue = v; maxKey = key }
            }
        }
        if count > 0 {
            print("\(family)  max=\(String(format: "%.2f", maxValue)) (\(maxKey))  n=\(count)")
        }
    }
    exit(0)
}

if keys.isEmpty && prefixes.isEmpty && !showHID {
    keys = [
        "TVD0", "TCMb", "TCMz", "Te06", "Te0T", "Tex1",
        "TPDX", "TRDX", "Tg0k", "Tg1l", "Ts0I", "Tsx1",
        "TH0a", "TH0b", "TH0x",
        "F0Ac", "F1Ac", "FNum"
    ]
}

for key in keys {
    if let raw = smc.readRaw(key) {
        let value = raw.number.map { String(format: "%.3f", $0) } ?? "-"
        let hex = raw.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
        print("\(key)  [\(raw.dataType)]  \(value)  (bytes \(hex))")
    } else {
        print("\(key)  -- 読み取り不可")
    }
}

if !prefixes.isEmpty {
    let all = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    for prefix in prefixes {
        print("== prefix \(prefix) ==")
        for c1 in all {
            for c2 in all {
                let key = prefix + String(c1) + String(c2)
                guard key.utf8.count == 4 else { continue }
                if let raw = smc.readRaw(key), let value = raw.number {
                    if value.isFinite && value != 0 {
                        print("\(key)  [\(raw.dataType)]  \(String(format: "%.3f", value))")
                    }
                }
            }
        }
    }
}

if showHID {
    print("== IOHID ==")
    HIDTemperatureProbe.dumpSensors()
}
