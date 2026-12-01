import PiMacKit
import SwiftUI

/// 设置界面：API Key（B8）+ 开机自动启动（B7）。
///
/// - API Key：只写 macOS 钥匙串，连接后推送到 PiCore 内存；界面永远只显示掩码
///   （`***` + 尾 4 位），已存密钥不回填输入框，避免明文长期停留在视图状态里。
/// - 开机自动启动：优先 `SMAppService.mainApp` 注册登录项；注册失败或需审批时，
///   界面必须展示失败原因与 `deploy/dev.pimac.core.plist` 的 launchd 兜底路径，不静默失败。
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedName: String = AppModel.knownAPIKeyNames.first ?? "ANTHROPIC_API_KEY"
    @State private var customName: String = ""
    @State private var secretValue: String = ""
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isWorking = false

    private var effectiveName: String {
        let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? selectedName : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    keyList
                    Divider()
                    editor
                    if let statusMessage {
                        Label(statusMessage, systemImage: statusIsError ? "exclamationmark.triangle" : "checkmark.circle")
                            .font(.callout)
                            .foregroundStyle(statusIsError ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    startupSection
                    footnote
                }
                .padding(18)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 660)
        .task {
            await model.refreshSecretStatuses()
            model.refreshLaunchAtLogin()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.horizontal")
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("设置")
                    .font(.headline)
                Text("API Key 只存 macOS 钥匙串（PiCore 仅在内存持有，不落盘、不回明文）；开机自动启动走 SMAppService。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("重新读取钥匙串与服务端状态")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var keyList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已配置")
                .font(.subheadline.weight(.semibold))
            ForEach(model.apiKeyStatuses) { status in
                HStack(spacing: 10) {
                    Image(systemName: status.inKeychain ? "key.fill" : "key")
                        .foregroundStyle(status.inKeychain ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(status.name)
                            .font(.system(.body, design: .monospaced))
                        Text(status.summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("填入") {
                        selectedName = status.name
                        customName = ""
                    }
                    .controlSize(.small)
                    .disabled(status.inKeychain == false && status.onServer == false)

                    Button("清除", role: .destructive) {
                        Task { await remove(status.name) }
                    }
                    .controlSize(.small)
                    .disabled(!status.inKeychain && !status.onServer)
                }
                .padding(.vertical, 2)
            }
            if let error = model.secretsSyncError {
                Text("与服务端同步失败：\(error)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("录入 / 更新")
                .font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                Picker("", selection: $selectedName) {
                    ForEach(AppModel.knownAPIKeyNames, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
                .frame(width: 240)
                .disabled(!customName.isEmpty)

                TextField("自定义变体（留空则用左侧选择）", text: $customName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }
            SecureField("粘贴 API Key（写入后不会再显示）", text: $secretValue)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            HStack(spacing: 10) {
                Button {
                    Task { await save() }
                } label: {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("保存并推送")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking || secretValue.isEmpty)

                Button("清空输入") { secretValue = "" }
                    .disabled(secretValue.isEmpty)

                Spacer()
                Text(APIKeyNames.isAllowed(effectiveName) ? "键名合法" : "键名不在白名单")
                    .font(.caption2)
                    .foregroundStyle(APIKeyNames.isAllowed(effectiveName) ? Color.secondary : Color.orange)
            }
        }
    }

    // MARK: - 开机自动启动（B7）

    private var startupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("开机自动启动")
                .font(.subheadline.weight(.semibold))

            Toggle(isOn: Binding(
                get: { model.launchAtLoginEnabled },
                set: { model.setLaunchAtLogin($0) }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("登录 macOS 时自动启动 PiMac")
                    Text("优先用 SMAppService 注册登录项；未打包成 .app 或系统拒绝时会给出失败原因与 launchd 兜底命令。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            if model.launchAtLoginNeedsApproval {
                Label("登录项待系统批准", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }

            if let detail = model.launchAtLoginDetail {
                Text(detail)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(model.launchAtLoginNeedsApproval ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button("打开登录项设置") { model.openLoginItemsSettings() }
                    .controlSize(.small)
                Button("重新检查") { model.refreshLaunchAtLogin() }
                    .controlSize(.small)
                Spacer()
            }
        }
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("说明")
                .font(.caption.weight(.semibold))
            Text("· 键名白名单：ANTHROPIC_API_KEY、OPENAI_API_KEY 及同前缀的 _API_KEY 变体。")
            Text("· 存储位置：系统钥匙串 service = \(KeychainStore.service)，不写入任何配置文件。")
            Text("· 注入方式：PiCore 仅在启动 pi 子进程时按白名单合并环境变量，GET /api/secrets 只回键名与尾 4 位。")
            Text("· 无签名环境：钥匙串可能拒绝访问，此时会给出提示而不会崩溃。")
            Text("· 开机自动启动：SMAppService 注册失败或需审批时不会静默失败，会展示原因与 deploy/dev.pimac.core.plist 的 launchd 兜底命令。")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        HStack {
            if !model.apiKeyStatuses.contains(where: { $0.onServer }) {
                Label("PiCore 尚未收到任何密钥", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    // MARK: - 动作

    private func reload() async {
        await model.refreshSecretStatuses()
    }

    private func save() async {
        isWorking = true
        defer { isWorking = false }
        let name = effectiveName
        let failure = await model.saveAPIKey(name: name, value: secretValue)
        // 无论成败都立刻清空输入框，避免明文残留在界面状态。
        secretValue = ""
        if let failure {
            statusMessage = failure
            statusIsError = true
        } else {
            statusMessage = "已保存到钥匙串并推送到 PiCore：\(name)"
            statusIsError = false
        }
    }

    private func remove(_ name: String) async {
        isWorking = true
        defer { isWorking = false }
        let failure = await model.deleteAPIKey(name: name)
        if let failure {
            statusMessage = failure
            statusIsError = true
        } else {
            statusMessage = "已清除：\(name)"
            statusIsError = false
        }
    }
}
