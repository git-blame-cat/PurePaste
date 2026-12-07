import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 共享平台图标、相对时间、排除应用选择与颜色预览组件

func platformSymbol(_ platform: String) -> String {
    let lower = platform.lowercased()
    if lower.contains("mac") { return "laptopcomputer" }
    if lower.contains("win") { return "desktopcomputer" }
    if lower.contains("android") { return "smartphone" }
    return "display"
}

private let compactRelativeDateLock = NSLock()
private let compactRelativeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f
}()

func compactRelativeTime(_ date: Date) -> String {
    let sec = Int(Date().timeIntervalSince(date))
    if sec < 60 { return "刚刚" }
    if sec < 3600 { return "\(sec / 60)分钟前" }
    if sec < 86400 { return "\(sec / 3600)小时前" }
    compactRelativeDateLock.lock()
    defer { compactRelativeDateLock.unlock() }
    return compactRelativeFormatter.string(from: date)
}

func compactRelativeTime(_ date: Date?) -> String? {
    date.map(compactRelativeTime)
}

func excludedAppMeta(bundleId: String) -> (name: String, icon: NSImage?) {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
        let name = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        return (name, NSWorkspace.shared.icon(forFile: url.path))
    }
    return (bundleId, nil)
}

@MainActor
func pickExcludedApplicationBundleIds(existing: [String]) -> [String] {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.application]
    panel.allowsMultipleSelection = true
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    guard panel.runModal() == .OK else { return [] }
    var added: [String] = []
    for url in panel.urls {
        guard let id = Bundle(url: url)?.bundleIdentifier,
              !existing.contains(id), !added.contains(id) else { continue }
        added.append(id)
    }
    return added
}

struct ColorSwatchPreview: View {
    let rawColor: String
    var cornerRadius: CGFloat = 12
    var strokeColor: Color = Color.black.opacity(0.1)

    var body: some View {
        ZStack {
            CheckerboardBackground()
            if let brush = CSSColorParser.parse(rawColor) {
                switch brush {
                case .solid(let color): color
                case .linear(let grad): grad
                case .radial(let grad): grad
                case .angular(let grad): grad
                }
            } else {
                Color(hex: rawColor)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(strokeColor, lineWidth: 1)
        )
    }
}

// MARK: - 设置页复用行组件

struct SettingToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    init(_ title: String, subtitle: String, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct SettingLabeledRow<Content: View>: View {
    let title: String
    let subtitle: String
    var subtitleLineLimit: Int? = nil
    var truncationMode: Text.TruncationMode = .tail
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        subtitle: String,
        subtitleLineLimit: Int? = nil,
        truncationMode: Text.TruncationMode = .tail,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleLineLimit = subtitleLineLimit
        self.truncationMode = truncationMode
        self.content = content
    }

    var body: some View {
        LabeledContent {
            content()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(subtitleLineLimit)
                    .truncationMode(truncationMode)
            }
        }
    }
}

// MARK: - 共享云端记录与设备只读审查模型及子视图（设置弹窗与 Dock 浮窗共用）

@MainActor
final class CloudInspectorModel: ObservableObject {
    @Published var tab: Int = 0
    @Published var loading: Bool = false
    @Published var errorMessage: String?
    @Published var status: HubStatusSnapshot?
    @Published var devices: [HubDeviceSnapshot] = []
    @Published var records: [DecryptedCloudRecord] = []
    @Published var nextBefore: Int64?
    @Published var hasMore: Bool = false
    @Published var totalRecords: Int64 = 0

    func reload(sync: SyncEngine, reset: Bool, errorPrefix: String = "读取云端快照失败") async {
        guard !loading else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let before = reset ? nil : nextBefore
            async let devSnap = sync.hubDeviceSnapshot()
            async let recPage = sync.fetchDecryptedCloudRecords(before: before, limit: 30)
            let (devicesValue, recordsValue) = try await (devSnap, recPage)
            devices = devicesValue.devices
            status = devicesValue.hubStatus
            records = reset ? recordsValue.records : records + recordsValue.records
            nextBefore = recordsValue.nextBeforeSequence
            hasMore = recordsValue.hasMore
            totalRecords = recordsValue.total
        } catch {
            errorMessage = "\(errorPrefix)：\(error.localizedDescription)"
        }
    }
}

struct CloudQuotaCardView: View {
    let status: HubStatusSnapshot
    var compact: Bool = false

    private static let formatter = ByteCountFormatter()

    var body: some View {
        let ratio = status.maxBytes > 0 ? min(1.0, Double(status.usedBytes) / Double(status.maxBytes)) : 0
        let retentionText = status.retentionDays > 0 ? "保留 \(status.retentionDays) 天" : "永久保留"
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("云端存储")
                    .font(.system(size: 12, weight: compact ? .medium : .semibold))
                Spacer()
                Text("\(Int((ratio * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: ratio)
            Text("已用 \(Self.formatter.string(fromByteCount: status.usedBytes)) / \(Self.formatter.string(fromByteCount: status.maxBytes)) · 记录 \(status.itemCount)/\(status.maxItems > 0 ? "\(status.maxItems)" : "不限") · 附件 \(status.blobCount) · \(retentionText)")
                .font(compact ? .system(size: 10.5) : .caption)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.primary.opacity(compact ? 0.035 : 0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct CloudDeviceListView: View {
    let devices: [HubDeviceSnapshot]
    let loading: Bool
    var emptyText: String = "云端暂未登记设备"
    var compact: Bool = false
    var maxHeight: CGFloat? = nil

    var body: some View {
        if loading && devices.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载云端设备…").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: maxHeight == nil ? .infinity : nil)
            .padding(.vertical, maxHeight == nil ? 0 : 12)
        } else if devices.isEmpty {
            Text(emptyText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: maxHeight == nil ? .infinity : nil)
                .padding(.vertical, maxHeight == nil ? 0 : 12)
        } else {
            ScrollView {
                LazyVStack(spacing: compact ? 6 : 8) {
                    ForEach(devices) { device in
                        HStack(spacing: compact ? 8 : 10) {
                            Image(systemName: platformSymbol(device.platform))
                                .font(.system(size: compact ? 13 : 14))
                                .foregroundStyle(device.online ? Color(hex: "#16A34A") : .secondary)
                                .frame(width: compact ? 18 : 22)
                            VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                                HStack(spacing: 5) {
                                    Text(device.deviceName)
                                        .font(.system(size: compact ? 12 : 13, weight: .medium))
                                    if device.current {
                                        Text("本机")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color(hex: "#007AFF").opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color(hex: "#007AFF"))
                                    }
                                }
                                let verText = device.appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
                                let detail = compact
                                    ? (verText.isEmpty ? SyncEngine.formatPlatformName(device.platform) : "\(SyncEngine.formatPlatformName(device.platform)) · v\(verText)")
                                    : "\(SyncEngine.formatPlatformName(device.platform)) · ID \(device.deviceId.prefix(8))"
                                Text(detail)
                                    .font(compact ? .system(size: 10.5) : .caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            StatusPill(text: device.online ? "在线" : "离线", color: device.online ? .green : .secondary)
                        }
                        .padding(compact ? 8 : 10)
                        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: compact ? 9 : 10, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: maxHeight)
        }
    }
}

struct CloudRecordsListView: View {
    @ObservedObject var model: CloudInspectorModel
    let redactSecrets: Bool
    @ObservedObject var sync: SyncEngine
    var compact: Bool = false
    var maxHeight: CGFloat? = nil
    let onLoadMore: () -> Void

    var body: some View {
        if model.loading && model.records.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在端到端解密云端记录…").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: maxHeight == nil ? .infinity : nil)
            .padding(.vertical, maxHeight == nil ? 0 : 12)
        } else if model.records.isEmpty {
            Text("当前无云端剪贴板记录")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: maxHeight == nil ? .infinity : nil)
                .padding(.vertical, maxHeight == nil ? 0 : 12)
        } else {
            ScrollView {
                LazyVStack(spacing: compact ? 6 : 8) {
                    ForEach(model.records) { record in
                        CloudRecordRowView(record: record, redactSecrets: redactSecrets, sync: sync)
                    }
                    if model.hasMore && !compact {
                        Button(model.loading ? "加载中…" : "加载更多", action: onLoadMore)
                            .controlSize(.small)
                            .disabled(model.loading)
                            .padding(.vertical, 6)
                    }
                }
            }
            .frame(maxHeight: maxHeight)
            if model.hasMore && compact {
                HStack(spacing: 8) {
                    Button("加载更多", action: onLoadMore)
                        .font(.caption)
                        .disabled(model.loading)
                    if model.loading { ProgressView().controlSize(.mini) }
                }
            }
        }
    }
}
