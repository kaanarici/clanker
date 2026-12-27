import Foundation

/// JSON from a model, a server, the driver or a file. Foundation reads `-1e999` as minus infinity, and ends the app when
/// told to write that, or to write anything but an object or a list.
public enum SafeJSON {
    public static func object(_ data: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], JSONSerialization.isValidJSONObject(object) else { return nil }
        return object
    }

    public static func data(_ value: Any, options: JSONSerialization.WritingOptions = []) -> Data? {
        JSONSerialization.isValidJSONObject(value) ? try? JSONSerialization.data(withJSONObject: value, options: options) : nil
    }

    /// A token count from a server. No reply comes near ten million; billed as said, one such count would use up the limit for good.
    static func tokens(_ value: Any?) -> Int? { (value as? Int).flatMap { (0...10_000_000).contains($0) ? $0 : nil } }
}

extension BinaryFloatingPoint {
    /// Nil for what is no number, has no end or is too large to be meant. `Int()` ends the app on all of them.
    func within(_ limit: Self) -> Self? { magnitude <= limit ? self : nil }
}
