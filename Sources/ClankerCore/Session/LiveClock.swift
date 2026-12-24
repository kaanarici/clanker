import Foundation

public enum LiveClock {
    public static func monotonicNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    public static func monotonicSeconds() -> Double {
        Double(monotonicNanoseconds()) / 1_000_000_000.0
    }

    public static func ntpMilliseconds(date: Date = Date()) -> Int64 {
        // NTP epoch is 1900-01-01; Unix epoch offset is 2_208_988_800 seconds.
        let unixSeconds = date.timeIntervalSince1970
        return Int64((unixSeconds + 2_208_988_800.0) * 1000.0)
    }

    public static func elapsedMilliseconds(since startNS: UInt64, now nowNS: UInt64 = monotonicNanoseconds()) -> Double {
        guard nowNS >= startNS else { return 0 }
        return Double(nowNS - startNS) / 1_000_000.0
    }
}
