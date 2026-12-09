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

    @State private var selectedName: String = "ANTHROPIC_API_KEY"
    @State private var selectedGroupId: String = ""
    @State private var customName: String = ""
    @State private var secretValue: String = ""
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isWorking = false

    // MARK: - 本机 Token

    /// 从 ~/Library/Application Support/PiMac/token 读取的本机 token；nil 表示尚未就绪或未找到。
    @State private var tokenText: String? = nil
    @State private var tokenLoading = false
    @State private var tokenError: String? = nil

    private var effectiveName: String {
        let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? selectedName : trimmed
    }

    /// 当前选中的 provider 分组；分组列表为空（后端未起且兜底也空）时为 nil。
    private var currentGroup: ProviderGroup? {
        model.providerGroups.first { $0.id == selectedGroupId } ?? model.providerGroups.first
    }

    /// 当前键名是否属于配置型（`*_BASE_URL` / region 等，非敏感，用明文输入框）。
    private var effectiveIsConfig: Bool {
        APIKeyNames.kind(of: effectiveName) == .config
    }

    /// 正在探活当前键（状态放在 model 里，切分组 / 切键名时不会串）。
    private var isProbing: Bool {
        model.probingNames.contains(APIKeyNames.normalize(effectiveName))
    }

    /// 有输入值，或 PiCore 内存里已存了这个键，才谈得上「测试」。
    private var canProbe: Bool {
        if !secretValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let name = APIKeyNames.normalize(effectiveName)
        return model.apiKeyStatuses.contains { $0.name == name && $0.onServer }
    }

    private var currentProbeResult: SecretProbeResult? {
        model.probeResults[APIKeyNames.normalize(effectiveName)]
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
                    tokenSection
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
            await model.refreshProviderCatalog()
            await model.refreshSecretStatuses()
            model.refreshLaunchAtLogin()
            // 本机 Token：从本地文件读取（不经过网络，不写入任何配置）。
            await loadToken()
        }
        // 输入一变，上一次的绿灯就作废——避免换了 key 还挂着旧结论。
        .onChange(of: secretValue) { _, _ in
            model.clearProbeResult(name: effectiveName)
        }
    }

    // MARK: - 测试连接结果

    /// 探活结论行。
    ///
    /// 三种语义分开渲染，不把「测不出来」说成「失败」：
    /// 成功（绿/橙）、明确失败（红）、对方没这个接口所以判定不了（问号）。
    private func probeRow(_ result: SecretProbeResult) -> some View {
        let outcome = result.outcome ?? "unknown"
        let symbol: String
        let tint: Color
        switch outcome {
        case "verified":
            symbol = "checkmark.circle.fill"
            tint = .green
        case "rate_limited":
            // 认证已经过了，只是此刻被限流。
            symbol = "checkmark.circle.fill"
            tint = .orange
        case "unauthorized", "server_error", "unreachable", "blocked":
            symbol = "xmark.circle.fill"
            tint = .red
        default:
            symbol = "questionmark.circle"
            tint = .secondary
        }

        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.message ?? outcome)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = probeDetail(result) {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func probeDetail(_ result: SecretProbeResult) -> String? {
        var parts: [String] = []
        if let endpoint = result.endpoint { parts.append(endpoint) }
        if let status = result.status { parts.append("HTTP \(status)") }
        if let latency = result.latencyMs { parts.append("\(latency) ms") }
        if result.source == "stored" { parts.append("测的是 PiCore 已存的值") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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
            if model.apiKeyStatuses.isEmpty {
                Text("尚未配置任何 provider。在下方选择 provider 与键名后填写即可。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.apiKeyStatuses) { status in
                HStack(spacing: 10) {
                    Image(systemName: status.inKeychain ? "key.fill" : "key")
                        .foregroundStyle(status.inKeychain ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(status.isConfig ? "\(status.name)（配置）" : status.name)
                            .font(.system(.body, design: .monospaced))
                        Text(status.summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("填入") {
                        selectedName = status.name
                        customName = ""
                        if let group = model.providerGroups.first(where: { group in
                            group.entries.contains { $0.name == status.name }
                        }) {
                            selectedGroupId = group.id
                        }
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
                ErrorNotice(message: "与服务端同步失败：\(error)", compact: true)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("录入 / 更新")
                .font(.subheadline.weight(.semibold))

            if !model.providerGroups.isEmpty {
                HStack(spacing: 8) {
                    Picker("", selection: $selectedGroupId) {
                        ForEach(model.providerGroups) { group in
                            Text(group.isCloud ? "\(group.label)（云凭据）" : group.label).tag(group.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    .disabled(!customName.isEmpty)
                    .onChange(of: selectedGroupId) { _, _ in
                        if let first = currentGroup?.entries.first {
                            selectedName = first.name
                            secretValue = ""
                        }
                    }

                    Picker("", selection: $selectedName) {
                        ForEach(currentGroup?.entries ?? []) { entry in
                            Text(entry.isConfig ? "\(entry.name)（配置）" : entry.name).tag(entry.name)
                        }
                    }
                    .labelsHidden()
                    .disabled(!customName.isEmpty)
                    .onChange(of: selectedName) { _, _ in secretValue = "" }
                }
                if let note = currentGroup?.note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                TextField("自定义变体键名（留空则用上面的选择）", text: $customName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }

            if effectiveIsConfig {
                TextField("配置值，例如 https://api.openai.com/v1（非敏感，会明文回显）", text: $secretValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            } else {
                SecureField("粘贴 API Key（写入后不会再显示明文）", text: $secretValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }

            HStack(spacing: 10) {
                Button {
                    Task { await probe() }
                } label: {
                    if isProbing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("测试连接", systemImage: "bolt.horizontal.circle")
                    }
                }
                .disabled(isProbing || isWorking || !canProbe)
                .help("用当前输入框里的 key 发一次只读请求（不消耗模型额度）；输入框为空时测 PiCore 内存里已存的那个。")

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

                Button("清空输入") {
                    secretValue = ""
                    model.clearProbeResult(name: effectiveName)
                }
                .disabled(secretValue.isEmpty)

                Spacer()
                Text(APIKeyNames.isAllowed(effectiveName) ? "键名合法" : "键名不在白名单")
                    .font(.caption2)
                    .foregroundStyle(APIKeyNames.isAllowed(effectiveName) ? Color.secondary : Color.orange)
            }

            if let result = currentProbeResult {
                probeRow(result)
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

    // MARK: - 本机 Token（B8：token 只读，不写入任何配置）

    private var tokenSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本机 Token")
                .font(.subheadline.weight(.semibold))

            if tokenLoading {
                ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            } else if let error = tokenError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let text = tokenText {
                HStack(spacing: 6) {
                    Text(text)
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        .padding(4)

                    Button(action: copyToken) {
                        Image(systemName: "doc.on.doc.fill")
                            .foregroundStyle(Color.accentColor)
                            .help("复制本机 token")
                    }
                    .buttonStyle(.borderless)
                    .disabled(tokenText == nil || tokenText!.isEmpty)
                }
                .padding(.horizontal, -2)

                Text("该 token 用于本机 PiCore 鉴权（Authorization / x-pimac-token / ?token=），仅本机有效。如需在局域网手机 PWA 中使用，请确保连接的是同一台机器。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("尚未找到本机 token：请先启动 PiCore（python -m picore）后再查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 读取 ~/Library/Application Support/PiMac/token 并复制到剪贴板。
    private func loadToken() async {
        tokenLoading = true
        defer { tokenLoading = false }
        do {
            let home = NSHomeDirectory()
            let tokenPath = URL(fileURLWithPath: home)
                .appendingPathComponent("Library/Application Support/PiMac/token")
            if !FileManager.default.fileExists(atPath: tokenPath.path) {
                tokenError = "未找到本机 token 文件：\(tokenPath.path)"
                return
            }
            let text = try String(contentsOf: tokenPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                tokenError = "本机 token 文件为空，请重新启动 PiCore。"
                return
            }
            tokenText = text
        } catch {
            tokenError = "读取本机 token 失败：\(error.localizedDescription)"
        }
    }

    /// 将当前已读取的 token 复制到剪贴板。
    private func copyToken() {
        guard let text = tokenText, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "已复制本机 token"
        statusIsError = false
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("说明")
                .font(.caption.weight(.semibold))
            Text("· 键名白名单：以 PiCore 注册表为准（Anthropic / OpenAI / Azure OpenAI / DeepSeek / Gemini / Groq / xAI / OpenRouter 等），另接受同家族的 _API_KEY 变体。")
            Text("· 存储位置：系统钥匙串 service = \(KeychainStore.service)，不写入任何配置文件。")
            Text("· 注入方式：PiCore 仅在启动 pi 子进程时按注册表合并环境变量（密钥 + BASE_URL / 模型 / region 等配置项一起注入）。")
            Text("· 回显口径：密钥型只回 `***` + 尾 4 位；配置型（*_BASE_URL、*_MODEL 等）回明文，因为它本来就不敏感。")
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
        await model.refreshProviderCatalog()
        await model.refreshSecretStatuses()
    }

    /// 测连接：只走 PiCore 的一次 GET，不落盘、不消耗模型额度。
    private func probe() async {
        // 请求层面的失败（PiCore 没起 / 只读模式）才占用顶部提示；
        // key 本身无效属于探活结论，由 probeRow 渲染。
        let failure = await model.probeAPIKey(name: effectiveName, value: secretValue)
        statusMessage = failure
        statusIsError = failure != nil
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
