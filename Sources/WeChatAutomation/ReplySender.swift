import AppKit
import ApplicationServices
import Foundation

public struct ReplyTarget: Sendable, Hashable {
    public var chatID: String
    /// The title WeChat shows. The caller has checked that no other chat has the same one.
    public var chatName: String
    /// Text of the message being answered. It must be visible in the open chat.
    public var anchorText: String
}

public enum ReplyResult: Sendable, Equatable {
    /// WeChat took the text. The caller still verifies it against the message database.
    case handedOver
    /// Nothing was sent.
    case notSent(String)
    case unknown(String)
}

public protocol ReplySending: Sendable {
    /// Why replies cannot be sent right now, or nil.
    func obstacle() async -> String?
    /// Checks passed on one WeChat version do not count for another.
    func clientVersion() async -> String
    func send(_ text: String, to target: ReplyTarget) async -> ReplyResult
}

/// The few things needed from the WeChat window. Separate from the rules below so those can be tested.
@MainActor
protocol ChatWindow: AnyObject {
    func openChatTitle() -> String?
    /// Selects the chat in the visible list. False when it is not there.
    func selectChat(named name: String) -> Bool
    /// nil when the input box cannot be found.
    func draft() -> String?
    func setDraft(_ text: String) -> Bool
    func inputIsFocused() -> Bool
    func focusInput() -> Bool
    func showsMessage(containing text: String) -> Bool
    func pressReturn()
}

/// The order of checks that keeps a reply from landing in the wrong chat. Any doubt means nothing is sent.
@MainActor
struct GuardedReply {
    let window: ChatWindow
    var pause: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    nonisolated static func normalize(_ s: String) -> String { s.filter { !$0.isWhitespace && !$0.isNewline } }

    /// "群名 (38)" → "群名"
    nonisolated static func titleMatches(_ title: String?, _ name: String) -> Bool {
        guard let title else { return false }
        let bare = title.replacingOccurrences(of: #"\s*[\(（]\d+[\)）]\s*$"#, with: "", options: .regularExpression)
        return title.trimmingCharacters(in: .whitespaces) == name.trimmingCharacters(in: .whitespaces) || bare.trimmingCharacters(in: .whitespaces) == name.trimmingCharacters(in: .whitespaces)
    }

    func send(_ text: String, to target: ReplyTarget) async -> ReplyResult {
        if !Self.titleMatches(window.openChatTitle(), target.chatName) {
            // Leaving a chat with an unfinished draft could disturb it.
            if let draft = window.draft(), !draft.isEmpty { return .notSent("微信输入框里有没发出的内容，没有打扰") }
            guard window.selectChat(named: target.chatName) else { return .notSent("在微信的会话列表里没有看到「\(target.chatName)」，请先打开或置顶这个群") }
            await pause(0.6)
        }
        if let problem = check(target) { return .notSent(problem) }
        guard let draft = window.draft() else { return .notSent("没有找到微信的输入框") }
        guard draft.isEmpty else { return .notSent("微信输入框里有没发出的内容，没有打扰") }
        guard window.focusInput(), window.setDraft(text) else { return .notSent("无法写入微信的输入框") }
        await pause(0.3)

        // Everything again, right before the point of no return.
        if let problem = check(target) ?? (window.draft() == text ? nil : "输入框内容被改动了") ?? (window.inputIsFocused() ? nil : "焦点离开了输入框") {
            clear(text)
            return .notSent(problem)
        }
        window.pressReturn()
        for _ in 0..<10 {
            await pause(0.2)
            if window.draft() == "" { return .handedOver }
        }
        guard let left = window.draft() else { return .unknown("按下发送后找不到输入框，无法确认") }
        if left.trimmingCharacters(in: .newlines) == text {
            clear(left)
            return .notSent("微信没有发送（可能把回车设成了换行）")
        }
        return .unknown("按下发送后输入框内容异常，无法确认")
    }

    private func check(_ target: ReplyTarget) -> String? {
        guard Self.titleMatches(window.openChatTitle(), target.chatName) else { return "微信当前打开的不是「\(target.chatName)」" }
        guard window.showsMessage(containing: target.anchorText) else { return "在打开的聊天里没有看到原消息，无法确认是同一个群" }
        return nil
    }

    /// Removes only what we typed ourselves.
    private func clear(_ ours: String) {
        if window.draft() == ours { _ = window.setDraft("") }
    }
}

/// Sends through the official WeChat client with macOS accessibility. No coordinates, no changes to WeChat.
public struct WeChatReplySender: ReplySending {
    static let bundleID = "com.tencent.xinWeChat"

    public init() {}

    public static var hasPermission: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that leads to the Accessibility settings.
    @MainActor
    public static func requestPermission() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static var installedVersion: String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), let info = Bundle(url: url)?.infoDictionary else { return "unknown" }
        return "\(info["CFBundleShortVersionString"] ?? "?")-\(info["CFBundleVersion"] ?? "?")"
    }

    public func clientVersion() async -> String { Self.installedVersion }

    public func obstacle() async -> String? {
        guard Self.hasPermission else { return "没有「辅助功能」权限" }
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any], session["CGSSessionScreenIsLocked"] as? Bool == true { return "屏幕已锁定" }
        switch NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).count {
        case 0: return "微信没有运行"
        case 1: return nil
        default: return "同时运行了多个微信"
        }
    }

    @MainActor
    public func send(_ text: String, to target: ReplyTarget) async -> ReplyResult {
        if let obstacle = await obstacle() { return .notSent(obstacle) }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else { return .notSent("微信没有运行") }
        guard let window = AXChatWindow(pid: app.processIdentifier) else { return .notSent("没有找到微信的聊天窗口") }
        return await GuardedReply(window: window).send(text, to: target)
    }
}

@MainActor
final class AXChatWindow: ChatWindow {
    private let app: AXUIElement
    private let window: AXUIElement
    private let pid: pid_t

    init?(pid: pid_t) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        guard let window = Self.element(app, kAXMainWindowAttribute) ?? Self.elements(app, kAXWindowsAttribute).first else { return nil }
        self.window = window
    }

    // MARK: Attribute access

    private static func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &out) == .success ? out : nil
    }

    private static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = value(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func elements(_ e: AXUIElement, _ name: String) -> [AXUIElement] { value(e, name) as? [AXUIElement] ?? [] }
    private static func string(_ e: AXUIElement, _ name: String) -> String? { value(e, name) as? String }
    private static func role(_ e: AXUIElement) -> String { string(e, kAXRoleAttribute) ?? "" }
    private static func label(_ e: AXUIElement) -> [String] {
        [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { string(e, $0) }.filter { !$0.isEmpty }
    }

    private static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func walk(_ visit: (AXUIElement) -> Bool) {
        var queue = [window]
        var seen = 0
        while !queue.isEmpty, seen < 6000 {
            let e = queue.removeFirst()
            seen += 1
            if visit(e) { return }
            queue += Self.elements(e, kAXChildrenAttribute)
        }
    }

    /// The lowest editable text area; the search field above the chat list is a text field.
    private func input() -> AXUIElement? {
        var best: (AXUIElement, CGFloat)?
        walk { e in
            var settable = DarwinBoolean(false)
            if Self.role(e) == kAXTextAreaRole, AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
               let f = Self.frame(e), best == nil || f.minY > best!.1 {
                best = (e, f.minY)
            }
            return false
        }
        return best?.0
    }

    // MARK: ChatWindow

    /// The topmost text in the column of the input box, i.e. the chat header.
    func openChatTitle() -> String? {
        guard let input = input(), let box = Self.frame(input), let win = Self.frame(window) else { return nil }
        var best: (String, CGFloat)?
        walk { e in
            if Self.role(e) == kAXStaticTextRole, let f = Self.frame(e), f.minX >= box.minX - 40, f.minY < win.minY + 80,
               let text = Self.label(e).first, best == nil || f.minY < best!.1 {
                best = (text, f.minY)
            }
            return false
        }
        return best?.0
    }

    func selectChat(named name: String) -> Bool {
        let inputLeft = input().flatMap(Self.frame)?.minX
        var matches: [AXUIElement] = []
        walk { e in
            // Only the list to the left of the conversation, and only an exact title.
            if let f = Self.frame(e), inputLeft == nil || f.maxX <= inputLeft! + 1, Self.label(e).contains(where: { GuardedReply.titleMatches($0, name) }) {
                matches.append(e)
            }
            return false
        }
        for match in matches {
            var current: AXUIElement? = match
            for _ in 0..<5 {
                guard let e = current else { break }
                if Self.role(e) == kAXRowRole, AXUIElementSetAttributeValue(e, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success { return true }
                if AXUIElementPerformAction(e, kAXPressAction as CFString) == .success { return true }
                current = Self.element(e, kAXParentAttribute)
            }
        }
        return false
    }

    func draft() -> String? { input().map { Self.string($0, kAXValueAttribute) ?? "" } }

    func setDraft(_ text: String) -> Bool {
        guard let input = input() else { return false }
        return AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, text as CFString) == .success
    }

    func focusInput() -> Bool {
        guard let input = input() else { return false }
        return AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    func inputIsFocused() -> Bool {
        guard let input = input(), let focused = Self.element(app, kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(input, focused)
    }

    func showsMessage(containing text: String) -> Bool {
        let wanted = String(GuardedReply.normalize(text).prefix(60))
        guard !wanted.isEmpty, let input = input(), let left = Self.frame(input)?.minX else { return false }
        var found = false
        walk { e in
            if let f = Self.frame(e), f.minX >= left - 40, !CFEqual(e, input),
               Self.label(e).contains(where: { GuardedReply.normalize($0).contains(wanted) }) {
                found = true
            }
            return found
        }
        return found
    }

    /// Goes to the WeChat process only, whatever app is in front.
    func pressReturn() {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: down)?.postToPid(pid)
        }
    }
}
