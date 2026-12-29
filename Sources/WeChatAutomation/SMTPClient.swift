import Foundation

public struct MailMessage: Sendable, Hashable {
    public var fromName: String
    public var fromAddress: String
    public var to: [String]
    public var subject: String
    public var text: String
    public var html: String?

    /// For the history.
    var record: String { "收件人：\(to.joined(separator: "、"))\n主题：\(subject)\n\n\(text)" }

    public init(fromName: String, fromAddress: String, to: [String], subject: String, text: String, html: String? = nil) {
        self.fromName = fromName
        self.fromAddress = fromAddress
        self.to = to
        self.subject = subject
        self.text = text
        self.html = html
    }
}

public enum SMTPError: LocalizedError, Sendable {
    case connectionFailed(String)
    case timeout(String)
    case server(step: String, code: Int, message: String)
    case invalidAddress(String)
    case notConfigured(String)
    /// The connection broke after the message was handed over, so it may or may not have been delivered.
    case unconfirmed(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "连接邮件服务器失败：\(m)"
        case .timeout(let step): return "邮件服务器响应超时（\(step)）"
        case .invalidAddress(let a): return "邮箱地址不正确：\(a)"
        case .notConfigured(let m): return m
        case .unconfirmed(let m): return "邮件可能已经发出，但没有收到服务器确认：\(m)"
        case .server(let step, let code, let message):
            if code == 535 || code == 534 || (step == "登录" && code >= 500) {
                return "登录被拒绝（\(code)）：账号或授权码不对。注意这里要填邮箱的 SMTP 授权码，不是登录密码。服务器说：\(message)"
            }
            return "邮件服务器在「\(step)」这一步返回 \(code)：\(message)"
        }
    }
}

/// A small synchronous SMTP client (implicit TLS, STARTTLS or plain), enough to deliver one message.
public enum SMTPClient {
    public static func isValidAddress(_ address: String) -> Bool {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else { return false }
        return !address.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" || $0 == "," })
    }

    public static func send(_ message: MailMessage, settings: SMTPSettings, password: String, timeout: TimeInterval = 30) throws {
        guard isValidAddress(message.fromAddress) else { throw SMTPError.invalidAddress(message.fromAddress) }
        guard !message.to.isEmpty else { throw SMTPError.notConfigured("没有填写收件邮箱") }
        for r in message.to where !isValidAddress(r) { throw SMTPError.invalidAddress(r) }

        let conn = try Connection(host: settings.host, port: settings.port, implicitTLS: settings.security == .tls, timeout: timeout)
        defer { conn.close() }
        _ = try conn.expect([220], step: "连接")
        let helo = "EHLO wechat-export-helper.local"
        var caps = try conn.command(helo, expect: [250], step: "EHLO")
        if settings.security == .startTLS {
            guard caps.contains(where: { $0.uppercased().hasPrefix("STARTTLS") }) else {
                throw SMTPError.connectionFailed("服务器不支持 STARTTLS，请改用 SSL/TLS（通常是 465 端口）")
            }
            _ = try conn.command("STARTTLS", expect: [220], step: "STARTTLS")
            try conn.upgradeToTLS()
            caps = try conn.command(helo, expect: [250], step: "EHLO")
        }

        if !settings.username.isEmpty {
            let authLine = caps.first { $0.uppercased().hasPrefix("AUTH") }?.uppercased() ?? "AUTH LOGIN PLAIN"
            if authLine.contains("PLAIN") {
                let token = Data("\u{0}\(settings.username)\u{0}\(password)".utf8).base64EncodedString()
                _ = try conn.command("AUTH PLAIN \(token)", expect: [235], step: "登录")
            } else {
                _ = try conn.command("AUTH LOGIN", expect: [334], step: "登录")
                _ = try conn.command(Data(settings.username.utf8).base64EncodedString(), expect: [334], step: "登录")
                _ = try conn.command(Data(password.utf8).base64EncodedString(), expect: [235], step: "登录")
            }
        }

        _ = try conn.command("MAIL FROM:<\(message.fromAddress)>", expect: [250], step: "发件人")
        for r in message.to {
            _ = try conn.command("RCPT TO:<\(r)>", expect: [250, 251], step: "收件人 \(r)")
        }
        _ = try conn.command("DATA", expect: [354], step: "DATA")
        do {
            try conn.write(MIMEBuilder.dotStuff(MIMEBuilder.render(message)) + "\r\n.\r\n")
            _ = try conn.expect([250], step: "发送正文")
        } catch let error as SMTPError {
            // An explicit rejection is certain; a lost connection is not.
            if case .server = error { throw error }
            throw SMTPError.unconfirmed(error.localizedDescription)
        }
        _ = try? conn.command("QUIT", expect: [221], step: "QUIT")
    }

    final class Connection {
        let input: InputStream
        let output: OutputStream
        let timeout: TimeInterval
        private var buffer = Data()

        init(host: String, port: Int, implicitTLS: Bool, timeout: TimeInterval) throws {
            var r: InputStream?
            var w: OutputStream?
            Stream.getStreamsToHost(withName: host, port: port, inputStream: &r, outputStream: &w)
            guard let r, let w else { throw SMTPError.connectionFailed("无法创建到 \(host):\(port) 的连接") }
            input = r
            output = w
            self.timeout = timeout
            if implicitTLS { setTLS() }
            input.open()
            output.open()
            let deadline = Date().addingTimeInterval(timeout)
            while input.streamStatus == .opening || output.streamStatus == .opening {
                if Date() > deadline { throw SMTPError.timeout("连接") }
                usleep(10_000)
            }
            try checkError()
        }

        private func setTLS() {
            input.setProperty(StreamSocketSecurityLevel.negotiatedSSL, forKey: .socketSecurityLevelKey)
            output.setProperty(StreamSocketSecurityLevel.negotiatedSSL, forKey: .socketSecurityLevelKey)
        }

        func upgradeToTLS() throws {
            buffer.removeAll()
            setTLS()
            try checkError()
        }

        func close() {
            input.close()
            output.close()
        }

        private func checkError() throws {
            if input.streamStatus == .error || output.streamStatus == .error {
                let message = (input.streamError ?? output.streamError)?.localizedDescription ?? "未知错误"
                throw SMTPError.connectionFailed(message)
            }
        }

        func write(_ string: String) throws {
            let data = Array(string.utf8)
            var offset = 0
            let deadline = Date().addingTimeInterval(timeout)
            while offset < data.count {
                try checkError()
                if !output.hasSpaceAvailable {
                    if Date() > deadline { throw SMTPError.timeout("写入") }
                    usleep(5_000)
                    continue
                }
                let n = data[offset...].withUnsafeBufferPointer { output.write($0.baseAddress!, maxLength: $0.count) }
                if n < 0 { try checkError(); throw SMTPError.connectionFailed("写入失败") }
                offset += n
            }
        }

        private func readLine(step: String) throws -> String {
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                if let range = buffer.range(of: Data("\r\n".utf8)) {
                    let line = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                    return line
                }
                try checkError()
                if input.hasBytesAvailable {
                    var chunk = [UInt8](repeating: 0, count: 4096)
                    let n = input.read(&chunk, maxLength: chunk.count)
                    if n < 0 { try checkError(); throw SMTPError.connectionFailed("读取失败") }
                    if n == 0 { throw SMTPError.connectionFailed("服务器关闭了连接") }
                    buffer.append(contentsOf: chunk[0..<n])
                } else {
                    if input.streamStatus == .atEnd { throw SMTPError.connectionFailed("服务器关闭了连接") }
                    if Date() > deadline { throw SMTPError.timeout(step) }
                    usleep(5_000)
                }
            }
        }

        /// Reads one (possibly multi-line) reply; returns the code and the text of each line.
        func expect(_ codes: Set<Int>, step: String) throws -> [String] {
            var lines: [String] = []
            var code = 0
            while true {
                let line = try readLine(step: step)
                guard line.count >= 3, let c = Int(line.prefix(3)) else {
                    throw SMTPError.connectionFailed("无法识别的服务器回复：\(line.prefix(80))")
                }
                code = c
                lines.append(line.count > 4 ? String(line.dropFirst(4)) : "")
                let separator = line.count > 3 ? line[line.index(line.startIndex, offsetBy: 3)] : " "
                if separator != "-" { break }
            }
            guard codes.contains(code) else {
                throw SMTPError.server(step: step, code: code, message: lines.joined(separator: " "))
            }
            return lines
        }

        func command(_ line: String, expect codes: Set<Int>, step: String) throws -> [String] {
            try write(line + "\r\n")
            return try expect(codes, step: step)
        }
    }
}

/// Builds an RFC 5322 / MIME message with UTF-8 headers and a text + HTML body.
public enum MIMEBuilder {
    public static func render(_ m: MailMessage, date: Date = Date(), boundary: String = "=_wce_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))") -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let domain = m.fromAddress.split(separator: "@").last.map(String.init) ?? "localhost"
        var headers = [
            "From: \(mailbox(name: m.fromName, address: m.fromAddress))",
            "To: \(m.to.joined(separator: ", "))",
            "Subject: \(encodeHeader(m.subject))",
            "Date: \(df.string(from: date))",
            "Message-ID: <\(UUID().uuidString)@\(domain)>",
            "MIME-Version: 1.0",
            "X-Mailer: WeChatExportHelper",
        ]
        var body: [String] = []
        if let html = m.html {
            headers.append("Content-Type: multipart/alternative; boundary=\"\(boundary)\"")
            body += ["--\(boundary)", "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64", "", base64Lines(m.text)]
            body += ["--\(boundary)", "Content-Type: text/html; charset=UTF-8", "Content-Transfer-Encoding: base64", "", base64Lines(html)]
            body.append("--\(boundary)--")
        } else {
            headers += ["Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64"]
            body.append(base64Lines(m.text))
        }
        return (headers + [""] + body).joined(separator: "\r\n")
    }

    static func mailbox(name: String, address: String) -> String {
        name.isEmpty ? address : "\(encodeHeader(name)) <\(address)>"
    }

    /// RFC 2047 encoded words, split so each stays under the 75-character limit.
    public static func encodeHeader(_ value: String) -> String {
        if value.allSatisfy({ $0.isASCII && !$0.isNewline }) && !value.contains("=?") { return value }
        var words: [String] = []
        var current = ""
        for ch in value where !ch.isNewline {
            if (current + String(ch)).utf8.count > 45 {
                words.append(current)
                current = ""
            }
            current.append(ch)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: "\r\n ")
    }

    static func base64Lines(_ text: String) -> String {
        Data(text.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }

    /// SMTP transparency: a line starting with "." gets an extra "." (RFC 5321 §4.5.2).
    public static func dotStuff(_ data: String) -> String {
        data.components(separatedBy: "\r\n").map { $0.hasPrefix(".") ? "." + $0 : $0 }.joined(separator: "\r\n")
    }
}
