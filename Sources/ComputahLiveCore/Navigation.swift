import Foundation

enum Navigation {
    @MainActor static func verify(pid: UInt32, valid: () -> Bool, focused: () -> UInt32?,
                                  window: () -> ComputahWindowInfo?, attempts: Int = 12) async -> ComputahWindowInfo? {
        for i in 0..<attempts {
            guard !Task.isCancelled, valid() else { return nil }
            if focused() == pid, let w = window(), w.pid == pid, w.layer == 0, w.onScreen,
               !w.minimized, !w.offSpace, w.bounds.width > 90, w.bounds.height > 90 { return w }
            if i + 1 < attempts { try? await Task.sleep(for: .milliseconds(25)) }
        }
        return nil
    }
}
