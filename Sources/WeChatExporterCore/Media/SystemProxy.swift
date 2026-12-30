import Foundation
import SystemConfiguration

/// Points this Mac's automatic proxy setting at the Channels helper for a while, and puts back what was there.
public struct SystemProxy: Sendable {
    /// What to put back.
    public struct Saved: Codable, Equatable, Sendable {
        public var service: String
        public var url: String
        public var enabled: Bool
        /// The address we set, so that nothing is touched once someone else changed it.
        public var ours: String = ""
    }

    public enum Problem: LocalizedError, Equatable {
        case noNetwork, alreadyAutomatic, refused(String)
        public var errorDescription: String? {
            switch self {
            case .noNetwork: "没有找到正在使用的网络"
            case .alreadyAutomatic: "这台 Mac 已经在用自动代理配置，为了不影响它，没有继续"
            case .refused(let reason): "没能修改网络设置\(reason.isEmpty ? "" : "：\(reason)")"
            }
        }
    }

    public init() {}

    /// The proxy other traffic uses today: as a PAC answer, and as an address for the helper itself.
    public static func existing(_ settings: [String: Any]) -> (pac: String, upstream: String?) {
        func entry(_ prefix: String) -> String? {
            guard (settings["\(prefix)Enable"] as? NSNumber)?.intValue == 1, let host = settings["\(prefix)Proxy"] as? String, !host.isEmpty,
                  host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:".contains($0)) }),
                  let port = (settings["\(prefix)Port"] as? NSNumber)?.intValue, (1...65535).contains(port) else { return nil }
            return "\(host):\(port)"
        }
        if let web = entry("HTTPS") ?? entry("HTTP") { return ("PROXY \(web); DIRECT", "http://\(web)") }
        if let socks = entry("SOCKS") { return ("SOCKS5 \(socks); SOCKS \(socks); DIRECT", "socks5://\(socks)") }
        return ("DIRECT", nil)
    }

    public static func current() -> (pac: String, upstream: String?) {
        existing(SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:])
    }

    /// Name of the network service in use, such as "Wi-Fi".
    static func primaryService() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "WeChatExportHelper" as CFString, nil, nil) else { return nil }
        for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
            if let id = (SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any])?["PrimaryService"] as? String,
               let name = (SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(id)" as CFString) as? [String: Any])?["UserDefinedName"] as? String {
                return name
            }
        }
        return nil
    }

    /// Reads the answer of `networksetup -getautoproxyurl`.
    static func parse(_ output: String, service: String) -> Saved {
        var saved = Saved(service: service, url: "", enabled: false)
        for line in output.split(separator: "\n") {
            if line.hasPrefix("URL:") { saved.url = line.dropFirst(4).trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("Enabled:") { saved.enabled = line.dropFirst(8).trimmingCharacters(in: .whitespaces) == "Yes" }
        }
        if saved.url == "(null)" { saved.url = "" }
        return saved
    }

    /// What was set before. Fails when an automatic setting is in use, which could not be combined with ours.
    public func prepare(url: String) throws -> Saved {
        guard let service = Self.primaryService() else { throw Problem.noNetwork }
        var saved = Self.parse(Self.run("/usr/sbin/networksetup", ["-getautoproxyurl", service]).output, service: service)
        let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        if saved.enabled || (settings["ProxyAutoDiscoveryEnable"] as? NSNumber)?.intValue == 1 { throw Problem.alreadyAutomatic }
        saved.ours = url
        return saved
    }

    public func apply(_ saved: Saved) throws {
        try change([["-setautoproxyurl", saved.service, saved.ours], ["-setautoproxystate", saved.service, "on"]])
        let now = read(saved.service)
        guard now.enabled, now.url == saved.ours else { throw Problem.refused("") }
    }

    public func restore(_ saved: Saved) throws {
        guard read(saved.service).url == saved.ours else { return }
        // Without an address before, ours stays behind switched off: the system has no way to clear it.
        var steps = [["-setautoproxystate", saved.service, "off"]]
        if !saved.url.isEmpty { steps = [["-setautoproxyurl", saved.service, saved.url]] + steps }
        if !read(saved.service).enabled, saved.url.isEmpty { return }
        try change(steps)
    }

    private func read(_ service: String) -> Saved {
        Self.parse(Self.run("/usr/sbin/networksetup", ["-getautoproxyurl", service]).output, service: service)
    }

    /// Administrators may change the network themselves; where macOS insists, it asks for the password.
    private func change(_ steps: [[String]]) throws {
        if steps.allSatisfy({ Self.run("/usr/sbin/networksetup", $0).status == 0 }) { return }
        let result = Self.run("/usr/bin/osascript", ["-e", "do shell script \"\(Self.script(steps))\" with prompt \"微信聊天助手需要临时修改网络设置，用来连接视频号。\" with administrator privileges"])
        guard result.status == 0 else { throw Problem.refused(result.output.contains("-128") ? "你取消了授权" : "系统没有允许") }
    }

    /// Shell commands quoted for use inside an AppleScript string.
    static func script(_ steps: [[String]]) -> String {
        steps.map { step in
            (["/usr/sbin/networksetup"] + step).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        }
        .joined(separator: " && ")
        .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
