import AppKit
import ApplicationServices

/// Opens 视频号 in the official WeChat client the way a person would: by its button in the side bar.
@MainActor
public enum ChannelsPage {
    /// False when WeChat shows no such button right now, for example before login.
    public static func open() -> Bool {
        guard WeChatReplySender.hasPermission,
              let running = NSRunningApplication.runningApplications(withBundleIdentifier: WeChatReplySender.bundleID).first else { return false }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 2)
        for window in value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            guard let bounds = frame(window) else { continue }
            var queue = [window], seen = 0
            while !queue.isEmpty, seen < 3000 {
                let element = queue.removeFirst()
                seen += 1
                // Only the narrow bar at the left: a chat may have the same name.
                if let place = frame(element), place.width < 120, place.maxX <= bounds.minX + 120, isChannels(labels(element)), press(element) { return true }
                queue += value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
        }
        return false
    }

    nonisolated static func isChannels(_ labels: [String]) -> Bool {
        labels.contains { ["视频号", "Channels", "視頻號", "影音號"].contains($0.trimmingCharacters(in: .whitespaces)) }
    }

    private static func press(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<3 {
            guard let e = current else { return false }
            if AXUIElementPerformAction(e, kAXPressAction as CFString) == .success { return true }
            current = value(e, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        return false
    }

    private static func labels(_ element: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].compactMap { value(element, $0) as? String }
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &out) == .success ? out : nil
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
}
