import Foundation

/// AppleSMC から温度とファン回転数を読む（読み取り専用・非特権）。
///
/// 読めないキーは黙って飛ばし、その項目は nil のまま返す。
/// アプリ側は nil を「—」と表示するだけで、落ちない。
public final class SensorReader {
    private var smc: SMCClient?
    private var consecutiveFailures = 0

    public init() {
        smc = SMCClient()
    }

    /// 1 回分のスナップショットを読む。呼び出しは単一スレッドから行うこと。
    public func readOnce(now: Date = Date()) -> SensorSnapshot {
        if smc == nil {
            smc = SMCClient()
        }
        guard let smc = smc else {
            return SensorSnapshot(updatedAt: now, errorText: "AppleSMC を開けません")
        }

        var snapshot = SensorSnapshot()
        snapshot.updatedAt = now

        // CPU: グループごとの最大を取り、その最大を代表にする。
        let cpuGroups = readGroups(SensorMap.cpuGroups, smc: smc)
        snapshot.cpuDetails = cpuGroups
        snapshot.cpu = cpuGroups.map(\.value).max()

        let gpuGroups = readGroups(SensorMap.gpuGroups, smc: smc)
        snapshot.gpuDetails = gpuGroups
        snapshot.gpu = gpuGroups.map(\.value).max()

        let socGroups = readGroups(SensorMap.socGroups, smc: smc)
        snapshot.socDetails = socGroups
        snapshot.soc = socGroups.map(\.value).max()

        snapshot.ssd = readFirstValid(SensorMap.ssdKeys, smc: smc)?.value

        snapshot.fans = readFans(smc: smc)

        let nothingRead = snapshot.cpu == nil && snapshot.gpu == nil && snapshot.soc == nil
            && snapshot.ssd == nil && snapshot.fans.isEmpty
        if nothingRead {
            consecutiveFailures += 1
            snapshot.errorText = "センサー値を読めません"
            // 30 秒ほど読めない状態が続いたら接続を作り直す（スリープ復帰対策）。
            if consecutiveFailures >= 15 {
                smc.reconnect()
                consecutiveFailures = 0
            }
        } else {
            consecutiveFailures = 0
        }

        return snapshot
    }

    public func reconnect() {
        smc?.reconnect()
        consecutiveFailures = 0
    }

    // MARK: - 内部

    private func readGroups(_ groups: [SensorMap.Group], smc: SMCClient) -> [SensorValue] {
        var result: [SensorValue] = []
        for group in groups {
            if let best = readBest(group.keys, smc: smc) {
                result.append(SensorValue(label: group.label, key: best.key, value: best.value))
            }
        }
        return result
    }

    private func readBest(_ keys: [String], smc: SMCClient) -> (key: String, value: Double)? {
        var best: (key: String, value: Double)?
        for key in keys {
            guard let raw = smc.readNumber(key),
                  raw.isFinite,
                  SensorMap.temperatureValidRange.contains(raw)
            else { continue }
            if best == nil || raw > best!.value {
                best = (key, raw)
            }
        }
        return best
    }

    private func readFirstValid(_ keys: [String], smc: SMCClient) -> (key: String, value: Double)? {
        for key in keys {
            if let raw = smc.readNumber(key),
               raw.isFinite,
               SensorMap.temperatureValidRange.contains(raw) {
                return (key, raw)
            }
        }
        return nil
    }

    private func readFans(smc: SMCClient) -> [FanValue] {
        let declared = smc.readNumber(SensorMap.fanCountKey)
        let count = min(Int(declared ?? 0), SensorMap.maxFans)
        guard count > 0 else { return [] }

        var fans: [FanValue] = []
        for index in 0..<count {
            guard let rpm = smc.readNumber("F\(index)Ac"), rpm.isFinite, rpm >= 0 else { continue }
            let minRPM = smc.readNumber("F\(index)Mn")
            let maxRPM = smc.readNumber("F\(index)Mx")
            fans.append(FanValue(
                index: index,
                rpm: rpm,
                minRPM: minRPM.flatMap { $0.isFinite ? $0 : nil },
                maxRPM: maxRPM.flatMap { $0.isFinite ? $0 : nil }
            ))
        }
        return fans
    }
}
