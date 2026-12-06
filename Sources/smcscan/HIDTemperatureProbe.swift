import Foundation
import IOKit

/// IOHID の温度センサーを読む（利用可能な環境でのみ）。
/// 公開ヘッダに無い関数は dlsym で解決し、見つからなければ何もしない。
enum HIDTemperatureProbe {
    private typealias CreateWithTypeFn = @convention(c) (CFAllocator?, Int, CFDictionary?) -> Unmanaged<CFTypeRef>?
    private typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias GetFloatFn = @convention(c) (CFTypeRef, Int32) -> Double
    private typealias GetIntFn = @convention(c) (CFTypeRef, Int32) -> Int64

    private static func handle(_ name: String) -> UnsafeMutableRawPointer? {
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW).flatMap { dl in
            dlsym(dl, name)
        }
    }

    static func dumpSensors() {
        guard let createPtr = handle("IOHIDEventSystemClientCreateWithType"),
              let servicesPtr = handle("IOHIDEventSystemClientCopyServices"),
              let copyPropertyPtr = handle("IOHIDServiceClientCopyProperty"),
              let copyEventPtr = handle("IOHIDServiceClientCopyEvent"),
              let getFloatPtr = handle("IOHIDEventGetFloatValue"),
              let getIntPtr = handle("IOHIDEventGetIntegerValue")
        else {
            print("IOHID の非公開関数を解決できません（この環境では利用不可）")
            return
        }

        let create = unsafeBitCast(createPtr, to: CreateWithTypeFn.self)
        let copyServices = unsafeBitCast(servicesPtr, to: CopyServicesFn.self)
        let copyProperty = unsafeBitCast(copyPropertyPtr, to: CopyPropertyFn.self)
        let copyEvent = unsafeBitCast(copyEventPtr, to: CopyEventFn.self)
        let getFloat = unsafeBitCast(getFloatPtr, to: GetFloatFn.self)
        let getInt = unsafeBitCast(getIntPtr, to: GetIntFn.self)

        // 1 = monitor client
        guard let client = create(kCFAllocatorDefault, 1, nil)?.takeRetainedValue() else {
            print("IOHIDEventSystemClient を作れません")
            return
        }
        guard let services = copyServices(client)?.takeRetainedValue() as? [CFTypeRef] else {
            print("IOHID サービス一覧を取得できません")
            return
        }

        let temperaturePage: Int64 = 0xff00
        let temperatureUsage: Int64 = 5
        let eventTypeTemperature: Int64 = 15

        for service in services {
            guard let usagePage = copyProperty(service, "PrimaryUsagePage" as CFString)?.takeRetainedValue() as? NSNumber,
                  let usage = copyProperty(service, "PrimaryUsage" as CFString)?.takeRetainedValue() as? NSNumber
            else { continue }
            guard usagePage.int64Value == temperaturePage, usage.int64Value == temperatureUsage else { continue }

            let name = (copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String) ?? "(no name)"

            guard let event = copyEvent(service, eventTypeTemperature, 0, 0)?.takeRetainedValue() else { continue }
            let type = getInt(event, 0) // kIOHIDEventFieldBase(type)
            _ = type
            let value = getFloat(event, Int32(eventTypeTemperature << 16))
            print("\(name)  \(String(format: "%.3f", value))")
        }
    }
}
