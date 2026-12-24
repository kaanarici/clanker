import AppKit
import Darwin

extension NSRunningApplication {
    /// The app's process. macOS can list an app that runs and say its number is −1; then the process is found by the
    /// file it runs. Nil when there is none.
    public var pid: UInt32? {
        Self.process(numbered: processIdentifier) { executableURL.flatMap { Self.process(running: $0.path) } }
    }

    static func process(numbered number: pid_t, else find: () -> UInt32?) -> UInt32? { number > 0 ? UInt32(number) : find() }

    static func process(running path: String) -> UInt32? {
        // One folder, two spellings: /var is /private/var.
        func plain(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let path = plain(path)
        var all = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size))
        var name = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return all.prefix(Int(max(0, count))).first { $0 > 0 && proc_pidpath($0, &name, UInt32(name.count)) > 0 && plain(String(cString: name)) == path }.map(UInt32.init)
    }
}
