import Foundation

/// When a digest rule runs.
public struct DigestSchedule: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case daily
        case weekly
        case hourly

        public var label: String {
            switch self {
            case .daily: return "每天"
            case .weekly: return "每周"
            case .hourly: return "每隔几小时"
            }
        }
    }

    public var kind: Kind
    public var hour: Int
    public var minute: Int
    /// Calendar weekday, 1 = Sunday … 7 = Saturday.
    public var weekday: Int
    public var intervalHours: Int

    public init(kind: Kind = .daily, hour: Int = 9, minute: Int = 0, weekday: Int = 2, intervalHours: Int = 4) {
        self.kind = kind
        self.hour = hour
        self.minute = minute
        self.weekday = weekday
        self.intervalHours = intervalHours
    }

    /// How far back the very first run looks.
    public var period: TimeInterval {
        switch kind {
        case .daily: return 24 * 3600
        case .weekly: return 7 * 24 * 3600
        case .hourly: return TimeInterval(max(1, intervalHours)) * 3600
        }
    }

    /// The most recent scheduled moment at or before `now` (daily and weekly only).
    public func lastFire(atOrBefore now: Date, calendar: Calendar = .current) -> Date? {
        var components = DateComponents(hour: hour, minute: minute, second: 0)
        switch kind {
        case .daily: break
        case .weekly: components.weekday = weekday
        case .hourly: return nil
        }
        return calendar.nextDate(
            after: now.addingTimeInterval(1),
            matching: components,
            matchingPolicy: .nextTime,
            direction: .backward
        )
    }

    /// The next scheduled moment after `now`, given when the rule last ran.
    public func nextFire(after now: Date, lastRun: Date?, calendar: Calendar = .current) -> Date? {
        switch kind {
        case .hourly:
            let base = lastRun ?? now
            return max(now, base.addingTimeInterval(TimeInterval(max(1, intervalHours)) * 3600))
        case .daily, .weekly:
            var components = DateComponents(hour: hour, minute: minute, second: 0)
            if kind == .weekly { components.weekday = weekday }
            return calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
        }
    }

    /// True when a scheduled moment has passed since the rule last ran.
    public func isDue(lastRun: Date, now: Date, calendar: Calendar = .current) -> Bool {
        switch kind {
        case .hourly:
            // A minute of slack so a 15-minute checker does not drift past the interval.
            return now.timeIntervalSince(lastRun) >= TimeInterval(max(1, intervalHours)) * 3600 - 60
        case .daily, .weekly:
            guard let fire = lastFire(atOrBefore: now, calendar: calendar) else { return false }
            return lastRun < fire
        }
    }

    public var summary: String {
        let time = String(format: "%02d:%02d", hour, minute)
        switch kind {
        case .daily: return "每天 \(time)"
        case .weekly: return "每\(Self.weekdayNames[(weekday - 1 + 7) % 7]) \(time)"
        case .hourly: return "每 \(max(1, intervalHours)) 小时"
        }
    }

    public static let weekdayNames = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
}

/// Outgoing mail server. The password (an app-specific authorization code) lives in the Keychain.
public struct SMTPSettings: Codable, Hashable, Sendable {
    public enum Security: String, Codable, CaseIterable, Sendable {
        case tls
        case startTLS
        case none

        public var label: String {
            switch self {
            case .tls: return "SSL/TLS"
            case .startTLS: return "STARTTLS"
            case .none: return "不加密"
            }
        }
    }

    public var host: String
    public var port: Int
    public var security: Security
    public var username: String
    public var fromName: String

    public init(host: String = "smtp.qq.com", port: Int = 465, security: Security = .tls, username: String = "", fromName: String = "微信提醒") {
        self.host = host
        self.port = port
        self.security = security
        self.username = username
        self.fromName = fromName
    }

    public var isConfigured: Bool { !host.isEmpty && port > 0 && SMTPClient.isValidAddress(username) }

    public struct Preset: Sendable, Identifiable {
        public var id: String { name }
        public let name: String
        public let host: String
        public let port: Int
        public let security: Security
        public let hint: String
    }

    public static let presets: [Preset] = [
        Preset(name: "QQ 邮箱", host: "smtp.qq.com", port: 465, security: .tls, hint: "在 QQ 邮箱「设置 → 账号」里开启 SMTP 服务，生成授权码"),
        Preset(name: "163 邮箱", host: "smtp.163.com", port: 465, security: .tls, hint: "在 163 邮箱「设置 → POP3/SMTP/IMAP」里开启 SMTP，生成授权码"),
        Preset(name: "126 邮箱", host: "smtp.126.com", port: 465, security: .tls, hint: "在 126 邮箱设置里开启 SMTP，生成授权码"),
        Preset(name: "Gmail", host: "smtp.gmail.com", port: 465, security: .tls, hint: "开启两步验证后，在 Google 账号里生成「应用专用密码」"),
        Preset(name: "iCloud 邮件", host: "smtp.mail.me.com", port: 587, security: .startTLS, hint: "在 Apple 账户网站生成「App 专用密码」"),
        Preset(name: "Outlook", host: "smtp-mail.outlook.com", port: 587, security: .startTLS, hint: "微软个人邮箱已逐步停用密码登录 SMTP，可能无法使用，建议改用 QQ/163 邮箱"),
    ]
}

/// Where the background job reads chats from.
public struct DigestSource: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// An encrypted WeChat account storage folder, decrypted with keys saved in the Keychain.
        case account
        /// A folder of databases that are already decrypted.
        case decryptedDirectory
        /// The built-in fictional demo data (for trying the feature).
        case demo
    }

    public var kind: Kind
    public var path: String?
    public var label: String

    public init(kind: Kind, path: String? = nil, label: String) {
        self.kind = kind
        self.path = path
        self.label = label
    }
}
