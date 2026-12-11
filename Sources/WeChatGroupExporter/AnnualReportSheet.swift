import SwiftUI
import WeChatExporterCore

struct AnnualReportSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss

    private let aiAvailable = ConversationSummarizerFactory.isOnDeviceModelAvailable
    private let aiStatus = ConversationSummarizerFactory.onDeviceAvailabilityDescription

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section("统计范围") {
                    Picker("年份", selection: $state.annualReportYear) {
                        ForEach(state.availableReportYears, id: \.self) { year in
                            Text(verbatim: "\(year) 年").tag(year)
                        }
                    }
                    Toggle("私聊（和每个人的一对一聊天）", isOn: $state.annualIncludePrivateChats)
                    Toggle("群聊", isOn: $state.annualIncludeGroups)
                    Stepper(value: $state.annualTopCount, in: 3...12) {
                        Text("深度总结 Top \(state.annualTopCount) 位好友和 Top \(state.annualTopCount) 个群")
                    }
                }

                Section {
                    Toggle(isOn: $state.annualUseOnDeviceAI) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("用 Apple 端侧大模型总结沟通内容")
                            Text(aiStatus)
                                .font(.caption)
                                .foregroundStyle(aiAvailable ? .green : .secondary)
                        }
                    }
                    .disabled(!aiAvailable)
                } header: {
                    Text("内容总结")
                } footer: {
                    Text("不论是否开启 AI，关键词、原话摘录和所有统计数字都直接取自聊天记录。AI 只在本机运行，聊天内容不会上传。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("输出") {
                    LabeledContent("保存到") {
                        Text(state.outputDirectory.appendingPathComponent("年度总结_\(String(state.annualReportYear))").path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(state.isGeneratingAnnualReport)

            footer
        }
        .frame(width: 560)
        .onAppear {
            if !state.availableReportYears.contains(state.annualReportYear), let latest = state.availableReportYears.first {
                state.annualReportYear = latest
            }
            if !aiAvailable { state.annualUseOnDeviceAI = false }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: [.pink, .purple, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 46, height: 46)
                Image(systemName: "sparkles")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("微信年度总结")
                    .font(.title3.weight(.bold))
                Text("把一年的聊天整理成一页离线网页：全年日历、聊得最多的人和群、每季度的话题和原话")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if state.isGeneratingAnnualReport {
                ProgressView(value: state.annualProgress)
                Text(state.annualStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = state.annualError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let url = state.lastAnnualReportURL, !state.isGeneratingAnnualReport {
                HStack {
                    Label("已生成并在浏览器中打开", systemImage: "checkmark.seal.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                    Spacer()
                    Button("再次打开") { NSWorkspace.shared.open(url) }
                    Button("在 Finder 中显示") { state.revealInFinder(url.path) }
                }
            }
            HStack {
                Button(state.isGeneratingAnnualReport ? "取消生成" : "关闭") {
                    if state.isGeneratingAnnualReport {
                        state.cancelAnnualReport()
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    state.generateAnnualReport()
                } label: {
                    Label("生成 \(String(state.annualReportYear)) 年度总结", systemImage: "wand.and.stars")
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.isGeneratingAnnualReport || !state.hasLoadedData)
            }
        }
        .padding(20)
    }
}
