import PiMacKit
import SwiftUI

/// 文件浏览（只读）：目录树列表 + 文本预览。
/// 安全约束：不渲染 SVG、不在内嵌视图里执行 JS，二进制/PDF 只给出元信息。
struct FilesView: View {
    @EnvironmentObject private var model: AppModel

    private var previewBinding: Binding<Bool> {
        Binding(
            get: { model.workspace.openFile != nil },
            set: { shown in if !shown { model.workspace.closeFile() } }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Divider()
            content
        }
        .task {
            if model.workspace.entries.isEmpty {
                await model.workspace.listFiles(path: "")
            }
        }
        .sheet(isPresented: previewBinding) {
            FilePreviewSheet(file: model.workspace.openFile)
                .environmentObject(model)
        }
    }

    private var pathBar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await model.workspace.goUp() }
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(model.workspace.currentPath.isEmpty)
            .help("返回上级目录")

            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text(model.workspace.currentPath.isEmpty ? "/" : "/" + model.workspace.currentPath)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.head)
                .textSelection(.enabled)

            Spacer()

            if let root = model.workspace.sessionsRoot {
                Text(root)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help("pi 会话目录（只读参考）")
            }

            Button {
                Task { await model.workspace.listFiles(path: model.workspace.currentPath) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("刷新目录")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        switch model.workspace.filesState {
        case .loading:
            ProgressView("读取目录…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                Text(message)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("重试") {
                    Task { await model.workspace.listFiles(path: model.workspace.currentPath) }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            if model.workspace.entries.isEmpty {
                Text("空目录")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.workspace.entries) { entry in
                        EntryRow(entry: entry)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if entry.isDirectory {
                                    Task { await model.workspace.enterDirectory(entry) }
                                } else {
                                    Task { await model.workspace.openFile(entry) }
                                }
                            }
                    }
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct EntryRow: View {
    let entry: FileEntry

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 16)
            Text(entry.name)
                .font(.callout)
                .lineLimit(1)
            Spacer()
            if let modified = entry.modifiedAt {
                Text(Date(timeIntervalSince1970: modified / 1000).formatted(date: .numeric, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Text(entry.sizeLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)
        }
        .padding(.vertical, 1)
    }

    private var icon: String {
        if entry.isDirectory { return "folder.fill" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift", "py", "js", "ts", "tsx", "go", "rs", "sh":
            return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "json", "yml", "yaml", "toml":
            return "doc.text"
        case "png", "jpg", "jpeg", "gif", "webp", "svg":
            return "photo"
        default:
            return "doc"
        }
    }
}

// MARK: - 文件预览

struct FilePreviewSheet: View {
    let file: WorkspaceStore.OpenFile?
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text((file?.path as NSString?)?.lastPathComponent ?? "预览")
                        .font(.headline)
                    Text(file?.path ?? "")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Text(file?.mimeType ?? "-")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: Int64(file?.byteCount ?? 0), countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button("关闭") {
                    model.workspace.closeFile()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            payload
        }
        .frame(minWidth: 720, idealWidth: 900, minHeight: 460, idealHeight: 620)
    }

    @ViewBuilder
    private var payload: some View {
        if let file {
            if let text = file.text {
                ScrollView([.vertical, .horizontal]) {
                    Text(text)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.questionmark")
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text(unsupportedReason(mimeType: file.mimeType))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    Text("v0.1 只读浏览，不内嵌渲染：SVG 不解析、PDF 不执行脚本、图片与二进制只展示元信息。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func unsupportedReason(mimeType: String) -> String {
        let lower = mimeType.lowercased()
        if lower.contains("svg") { return "SVG 文件不在 App 内渲染，避免脚本注入风险。" }
        if lower.contains("pdf") { return "PDF 文件不内嵌渲染（不执行 JS）。" }
        if lower.contains("image") { return "图片预览在 v0.1 未开启，仅显示元信息。" }
        return "该文件不是文本类型，v0.1 不做二进制渲染。"
    }
}
