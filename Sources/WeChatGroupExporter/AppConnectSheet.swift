import CoreImage.CIFilterBuiltins
import SwiftUI
import WeChatAutomation

/// Shows a code for the phone to scan, and closes itself once the phone has.
struct AppConnectSheet: View {
    let automation: AutomationController
    let app: ConnectableApp
    @Environment(\.dismiss) private var dismiss

    private enum Step { case preparing, waiting(AppLinkClient.Pairing, NSImage), expired, failed(String) }
    @State private var step = Step.preparing
    @State private var round = 0
    @State private var copied = false

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Text("连接「\(app.name)」").font(.title3.bold())
                Text("在手机上打开「\(app.name)」，进入\n\(app.whereToScan)").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.white)
                switch step {
                case .preparing: ProgressView().colorScheme(.light)
                case .waiting(_, let image): Image(nsImage: image).interpolation(.none).resizable().padding(12).accessibilityLabel("连接用的二维码")
                case .expired: retry("二维码已过期", "换一个")
                case .failed(let why): retry(why, "重试")
                }
            }
            .frame(width: 232, height: 232)
            Text("消息端到端加密，只有你的手机能解开。二维码 10 分钟内有效，只能用一次。").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                Button(copied ? "已复制" : "复制连接码") {
                    guard case .waiting(let pairing, _) = step else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pairing.code, forType: .string)
                    copied = true
                }
                .disabled({ if case .waiting = step { false } else { true } }())
                .help("不方便扫码时，把它发到手机上，在同一个页面粘贴")
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 340)
        .task(id: round) { await run() }
    }

    private func retry(_ text: String, _ button: String) -> some View {
        VStack(spacing: 10) {
            Text(text).font(.callout).foregroundStyle(.black.opacity(0.7)).multilineTextAlignment(.center)
            Button(button) { round += 1 }
        }
        .padding(16).colorScheme(.light)
    }

    private func run() async {
        step = .preparing
        copied = false
        let client = AppLinkClient()
        let pairing: AppLinkClient.Pairing
        do { pairing = try await client.startPairing(app: app, computerName: Host.current().localizedName ?? "Mac") } catch { return step = .failed(error.localizedDescription) }
        guard let image = Self.code(pairing.code) else { return step = .failed("无法生成二维码") }
        step = .waiting(pairing, image)
        while !Task.isCancelled, Date() < pairing.expires {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { break }
            do {
                guard let (connection, secret) = try await client.finishPairing(pairing) else { continue }
                try automation.connected(connection, secret: secret)
                return dismiss()
            } catch AppLinkError.unreachable { continue } catch AppLinkError.gone { return step = .expired } catch {
                await client.cancel(pairing)
                return step = .failed(error.localizedDescription)
            }
        }
        // Closed or too late: the code must not work any more.
        await Task.detached { await client.cancel(pairing) }.value
        if !Task.isCancelled { step = .expired }
    }

    private static func code(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)), let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: output.extent.size)
    }
}

/// The options of an app's use, as the app declares them.
struct AppUseFields: View {
    let automation: AutomationController
    @Binding var action: RuleAction
    @State private var connecting = false

    private var config: AutomationConfig { automation.config }
    private var connection: AppConnection? { config.connection(action.appID) }
    private var app: ConnectableApp? { ConnectableApp.all.first { $0.id == action.appID } }

    var body: some View {
        Group {
            if let connection, !connection.gone {
                ForEach(config.use(of: action)?.options ?? []) { option in
                    if option.isChoice {
                        Picker(option.title, selection: value(option.id)) {
                            if !(option.choices ?? []).contains(where: { $0.id == action.options?[option.id] }) { Text("请选择").tag(action.options?[option.id] ?? "") }
                            ForEach(option.choices ?? []) { Text($0.name).tag($0.id) }
                        }
                    } else if option.isText {
                        TextField(option.title, text: value(option.id), prompt: Text(option.hint ?? "可以不填"))
                    }
                }
                Text("会把消息原文、发送人、群名和时间加密发到「\(connection.profile.device)」，由手机上的 AI 挑出值得记的。").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text(connection == nil ? "还没有连接手机" : "手机已断开连接").foregroundStyle(.secondary)
                    Spacer()
                    Button(connection == nil ? "连接手机..." : "重新连接...") { connecting = true }.disabled(app == nil)
                }
            }
        }
        .sheet(isPresented: $connecting) { if let app { AppConnectSheet(automation: automation, app: app) } }
        .onChange(of: connection?.profile, initial: true) {
            let filled = config.withDefaults(action)
            if filled != action { action = filled }
        }
    }

    private func value(_ id: String) -> Binding<String> {
        Binding(get: { action.options?[id] ?? "" }, set: { action.options = (action.options ?? [:]).merging([id: $0]) { $1 } })
    }
}
