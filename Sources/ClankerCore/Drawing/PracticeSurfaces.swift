import Foundation

/// Computah's own windows that the agent should see and act on (onboarding practice, practice
/// studio). Everything else Computah shows stays hidden from the model.
public enum PracticeSurfaces {
    nonisolated(unsafe) private static var numbers: Set<UInt32> = []
    private static let lock = NSLock()

    public static var windowNumbers: Set<UInt32> { lock.withLock { numbers } }
    public static func add(_ windowNumber: Int) { lock.withLock { _ = numbers.insert(UInt32(windowNumber)) } }
    public static func remove(_ windowNumber: Int) { lock.withLock { _ = numbers.remove(UInt32(windowNumber)) } }
}
