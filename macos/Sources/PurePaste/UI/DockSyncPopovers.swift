import AppKit
import SwiftUI

// MARK: - 顶栏同步按钮组、局域网/云端/传输中心弹出视图、分组管理与快捷键速查

/// 独立观察 SyncEngine 的顶栏状态按钮组：实时响应局域网/云端/传输态变化，且不触发下方卡片列表重绘。
struct DesktopSyncToolbarCluster: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @ObservedObject var ui: DockUIState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let lanDisabled = !vm.settings.syncEnabled || !vm.settings.lanEnabled
        let hasLanOnline = !lanDisabled && !sync.lanPeers.isEmpty
        let hasLanError = !lanDisabled && !hasLanOnline && (sync.lanStatusText.contains("失败") || sync.lanStatusText.contains("异常"))
        let lanTint: Color = lanDisabled
            ? Color.primary.opacity(0.45)
            : (hasLanOnline ? Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A")
                : (hasLanError ? Color(hex: "#FF4D4F") : Color.primary.opacity(0.45)))

        Button { ui.showLanPopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                LucideIcon(lanDisabled ? .wifiOff : .wifi, size: 16, strokeWidth: 2.0)
                    .foregroundStyle(lanTint)
                    .offset(y: -0.5)
                    .frame(width: 28, height: 28)
                    .hoverHighlight(shape: Circle(), opacity: 0.06)
                    .contentShape(Circle())
                if hasLanError {
                    Circle()
                        .fill(Color(hex: "#FF4D4F"))
                        .frame(width: 6, height: 6)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverTooltip("局域网同步状态", alignment: .bottom)
        .nativePopover(isPresented: $ui.showLanPopover, id: "lan", panelController: vm.panelController) {
            DockLanPopoverView(vm: vm, sync: sync, ui: ui)
        }

        let cloudDisabled = !vm.settings.syncEnabled || !vm.settings.cloudEnabled || vm.settings.hubUrl.isEmpty
        let cloudTint: Color = {
            if cloudDisabled { return Color.primary.opacity(0.45) }
            switch sync.hubConnectionState {
            case .connected: return Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A")
            case .connecting: return Color(hex: "#1677FF")
            case .disconnected: return Color(hex: "#F59E0B")
            }
        }()
        Button { ui.showCloudPopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                LucideIcon(cloudDisabled ? .cloudOff : .cloud, size: 16, strokeWidth: 2.0)
                    .foregroundStyle(cloudTint)
                    .frame(width: 28, height: 28)
                    .hoverHighlight(shape: Circle(), opacity: 0.06)
                    .contentShape(Circle())
                if !cloudDisabled && sync.hubConnectionState == .disconnected {
                    Circle()
                        .fill(Color(hex: "#F59E0B"))
                        .frame(width: 5, height: 5)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverTooltip("云端同步状态", alignment: .bottom)
        .nativePopover(isPresented: $ui.showCloudPopover, id: "cloud", panelController: vm.panelController) {
            DockCloudPopoverView(vm: vm, sync: sync, ui: ui)
        }

        let isHubCatchingUp = !cloudDisabled && sync.hubLatestSeq > sync.hubAppliedSeq
        let hasActiveTransfers = isHubCatchingUp || sync.transfers.contains { $0.state == "running" || $0.state == "pending" }
        let hasFailedTransfers = sync.transfers.contains { $0.state == "failed" }
        let transferTint: Color = hasActiveTransfers
            ? Color(hex: "#1677FF")
            : (hasFailedTransfers ? Color(hex: "#FF4D4F") : Color.primary.opacity(0.45))
        Button { ui.showTransferPopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                LucideIcon(.arrowUpDown, size: 15, strokeWidth: 2.0)
                    .foregroundStyle(transferTint)
                    .frame(width: 28, height: 28)
                    .hoverHighlight(shape: Circle(), opacity: 0.06)
                    .contentShape(Circle())
                if hasActiveTransfers || hasFailedTransfers {
                    Circle()
                        .fill(hasActiveTransfers ? Color(hex: "#1677FF") : Color(hex: "#FF4D4F"))
                        .frame(width: 6, height: 6)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverTooltip("传输中心", alignment: .bottom)
        .nativePopover(isPresented: $ui.showTransferPopover, id: "transfer", panelController: vm.panelController) {
            DockTransferPopoverView(vm: vm, sync: sync, ui: ui)
        }
    }
}

private func dockPlatformSymbol(_ platform: String) -> String {
    let lower = platform.lowercased()
    if lower.contains("mac") { return "laptopcomputer" }
    if lower.contains("win") { return "desktopcomputer" }
    if lower.contains("android") { return "smartphone" }
    return "display"
}

private func dockPlatformTitle(_ platform: String) -> String {
    let lower = platform.lowercased()
    if lower.contains("mac") { return "macOS" }
    if lower.contains("win") { return "Windows" }
    if lower.contains("android") { return "Android" }
    return platform.isEmpty ? "未知系统" : platform
}

private func dockCompactTime(_ date: Date?) -> String? {
    guard let date else { return nil }
    let sec = Int(Date().timeIntervalSince(date))
    if sec < 60 { return "刚刚" }
    if sec < 3600 { return "\(sec / 60)分钟前" }
    if sec < 86400 { return "\(sec / 3600)小时前" }
    let fmt = DateFormatter()
    fmt.dateFormat = "MM-dd HH:mm"
    return fmt.string(from: date)
}

@MainActor
private func dockCopyChip(_ value: String, vm: AppViewModel, ui: DockUIState) {
    vm.clipboard.copyIgnoringCapture(value)
    ui.copiedChipValue = value
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        if ui.copiedChipValue == value { ui.copiedChipValue = nil }
    }
}

struct DockLanPopoverView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @ObservedObject var ui: DockUIState

    var body: some View {
        let pairedRaw = sync.pairedPeers
        let onlineMap = Dictionary(uniqueKeysWithValues: sync.lanPeers.map { ($0.deviceId, $0) })
        let mergedPeers: [SyncPeer] = pairedRaw.map { base in
            if let live = onlineMap[base.deviceId] { return live }
            return SyncPeer(
                deviceId: base.deviceId,
                deviceName: base.deviceName,
                platform: base.platform,
                lanHost: base.lanHost,
                lanPort: base.lanPort,
                isOnline: false,
                lastSeenAt: base.lastSeenAt
            )
        } + sync.lanPeers.filter { live in !pairedRaw.contains(where: { $0.deviceId == live.deviceId }) }
        let sortedPeers = mergedPeers.sorted { lhs, rhs in
            if lhs.isOnline != rhs.isOnline { return lhs.isOnline && !rhs.isOnline }
            return lhs.deviceName.localizedStandardCompare(rhs.deviceName) == .orderedAscending
        }
        let onlineCount = sortedPeers.filter(\.isOnline).count
        let lanEnabled = vm.settings.syncEnabled && vm.settings.lanEnabled
        let unpairedNearbyCount = sync.nearbyDevices.filter { !$0.isSameSpace }.count
        let spaceTitle = sync.activeSpaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的同步空间" : sync.activeSpaceName

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("局域网同步").font(.system(size: 13.5, weight: .semibold))
                if lanEnabled && !sortedPeers.isEmpty {
                    Text("\(onlineCount)/\(sortedPeers.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((onlineCount > 0 ? Color(hex: "#22C55E") : Color.secondary).opacity(0.14), in: Capsule())
                        .foregroundStyle(onlineCount > 0 ? Color(hex: "#16A34A") : .secondary)
                }
                Spacer()
                Button { sync.reconnectAllLANPeers() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(enabled: lanEnabled && !sortedPeers.isEmpty, shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!lanEnabled || sortedPeers.isEmpty)
                .hoverTooltip("重连全部局域网设备", alignment: .bottomTrailing)

                Button { sync.refreshNearbyDevices() } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(enabled: lanEnabled, shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!lanEnabled)
                .hoverTooltip("重新扫描附近设备", alignment: .bottomTrailing)

                Button {
                    ui.showLanPopover = false
                    vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverTooltip("打开同步设置", alignment: .bottomTrailing)
            }

            HStack(alignment: .top, spacing: 10) {
                let hasLanError = lanEnabled && onlineCount == 0 && (sync.lanStatusText.contains("失败") || sync.lanStatusText.contains("异常"))
                let stateColor: Color = !lanEnabled ? .secondary : (onlineCount > 0 ? Color(hex: "#22C55E") : (hasLanError ? Color(hex: "#FF4D4F") : .secondary))
                let lanHeadline: String = {
                    if !lanEnabled { return "局域网同步已关闭" }
                    if sync.lanStatusText.contains("失败") || sync.lanStatusText.contains("异常") {
                        return sync.lanStatusText
                    }
                    return onlineCount > 0 ? "局域网就绪 · 已连接 \(onlineCount) 台设备" : "局域网就绪 · 等待发现同空间设备"
                }()
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(stateColor.opacity(0.14))
                    LucideIcon(lanEnabled ? .wifi : .wifiOff, size: 15, strokeWidth: 2.0)
                        .foregroundStyle(stateColor)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(lanHeadline)
                            .font(.system(size: 12.5, weight: .medium))
                        if lanEnabled {
                            Spacer(minLength: 4)
                            Text(spaceTitle)
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if lanEnabled {
                        Text("本机：\(vm.clipboard.deviceName) · 端口 \(String(sync.localLanPort))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        if !sync.lanNetworkDetails.isEmpty {
                            Text(sync.lanNetworkDetails)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    } else {
                        Text("开启后可在同一局域网内直连同步剪贴板与大文件。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Button("前往同步设置") {
                            ui.showLanPopover = false
                            vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !sortedPeers.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(sortedPeers, id: \.deviceId) { peer in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill((peer.isOnline ? Color(hex: "#22C55E") : Color.secondary).opacity(0.14))
                                        Image(systemName: dockPlatformSymbol(peer.platform))
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(peer.isOnline ? Color(hex: "#16A34A") : .secondary)
                                    }
                                    .frame(width: 26, height: 26)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(peer.deviceName)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            Text(dockPlatformTitle(peer.platform))
                                            if let seen = dockCompactTime(peer.lastSeenAt) {
                                                Text("· \(seen)")
                                            }
                                        }
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 4)

                                    Text(peer.isOnline ? "在线" : "离线")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((peer.isOnline ? Color(hex: "#22C55E") : Color.secondary).opacity(0.12), in: Capsule())
                                        .foregroundStyle(peer.isOnline ? Color(hex: "#16A34A") : .secondary)

                                    Button {
                                        sync.reconnectPeer(peer.deviceId)
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 11))
                                            .frame(width: 22, height: 22)
                                            .hoverHighlight(enabled: lanEnabled, shape: Circle(), opacity: 0.08)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!lanEnabled)
                                    .hoverTooltip("重连 \(peer.deviceName)", alignment: .bottomTrailing)
                                }

                                if peer.isOnline, let host = peer.lanHost, !host.isEmpty {
                                    let addr = "\(host):\(peer.lanPort ?? 0)"
                                    Button { dockCopyChip(addr, vm: vm, ui: ui) } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: ui.copiedChipValue == addr ? "checkmark" : "doc.on.doc")
                                                .font(.system(size: 9.5))
                                            Text(ui.copiedChipValue == addr ? "已复制地址" : addr)
                                                .font(.system(size: 10.5, design: .monospaced))
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .hoverTooltip("点击复制设备地址", alignment: .bottomLeading)
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 220)
            } else if lanEnabled {
                VStack(spacing: 4) {
                    Text("暂未配对同空间设备")
                        .font(.system(size: 12, weight: .medium))
                    Text(unpairedNearbyCount > 0
                        ? "确保设备在同一局域网，并在同步设置中完成配对（附近发现 \(unpairedNearbyCount) 台未配对设备）"
                        : "确保设备在同一局域网，并在同步设置中完成配对")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .padding(.horizontal, 8)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            if unpairedNearbyCount > 0 {
                Button {
                    ui.showLanPopover = false
                    vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "radar").font(.system(size: 11))
                        Text("附近发现 \(unpairedNearbyCount) 台未配对设备，点击前往配对")
                            .font(.system(size: 11))
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 10))
                    }
                    .foregroundStyle(Color(hex: "#007AFF"))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 356)
    }
}

struct DockCloudPopoverView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @ObservedObject var ui: DockUIState

    private func refreshHubSnapshot(resetRecords: Bool) async {
        guard vm.settings.syncEnabled, vm.settings.cloudEnabled, !vm.settings.hubUrl.isEmpty else {
            ui.cloudErrorMessage = nil
            return
        }
        guard !ui.cloudRefreshing else { return }
        ui.cloudRefreshing = true
        ui.cloudErrorMessage = nil
        defer { ui.cloudRefreshing = false }
        do {
            let before = resetRecords ? nil : ui.hubRecordsNextBefore
            async let devices = sync.hubDeviceSnapshot()
            async let records = sync.fetchDecryptedCloudRecords(before: before, limit: 30)
            let (deviceValue, recordValue) = try await (devices, records)
            ui.hubDevices = deviceValue.devices
            ui.hubStatus = deviceValue.hubStatus
            ui.hubRecordsTotal = recordValue.total
            ui.hubRecords = resetRecords ? recordValue.records : ui.hubRecords + recordValue.records
            ui.hubRecordsNextBefore = recordValue.nextBeforeSequence
            ui.hubRecordsHasMore = recordValue.hasMore
        } catch {
            ui.cloudErrorMessage = "刷新云端状态失败：\(error.localizedDescription)"
        }
    }

    var body: some View {
        let cloudConfigured = vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.isEmpty
        let isCatchingUp = cloudConfigured && sync.hubConnected && sync.hubLatestSeq > sync.hubAppliedSeq
        let spaceTitle = sync.activeSpaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的同步空间" : sync.activeSpaceName
        let serverVersionLabel: String = {
            if let v = sync.hubServerVersion, !v.isEmpty {
                return v.hasPrefix("v") ? "服务端 \(v)" : "服务端 v\(v)"
            }
            return sync.hubConnected ? "服务端版本未知 · 建议更新镜像" : "连接后读取服务端版本"
        }()

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("云端同步").font(.system(size: 13.5, weight: .semibold))
                let cloudBadgeText: String = !cloudConfigured ? "未启用" : {
                    switch sync.hubConnectionState {
                    case .connected: return "已连接"
                    case .connecting: return "连接中"
                    case .disconnected: return "重连中"
                    }
                }()
                let cloudBadgeBg: Color = !cloudConfigured ? Color.secondary : {
                    switch sync.hubConnectionState {
                    case .connected: return Color(hex: "#22C55E")
                    case .connecting: return Color(hex: "#007AFF")
                    case .disconnected: return Color(hex: "#F59E0B")
                    }
                }()
                let cloudBadgeFg: Color = !cloudConfigured ? .secondary : {
                    switch sync.hubConnectionState {
                    case .connected: return Color(hex: "#16A34A")
                    case .connecting: return Color(hex: "#007AFF")
                    case .disconnected: return Color(hex: "#D97706")
                    }
                }()
                Text(cloudBadgeText)
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(cloudBadgeBg.opacity(0.14), in: Capsule())
                    .foregroundStyle(cloudBadgeFg)

                Spacer()

                if cloudConfigured {
                    Button { sync.reconnectHubOnly() } label: {
                        Image(systemName: "bolt.horizontal")
                            .font(.system(size: 12))
                            .frame(width: 24, height: 24)
                            .hoverHighlight(shape: Circle(), opacity: 0.08)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverTooltip("重新连接云端", alignment: .bottomTrailing)

                    if ui.cloudRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                            .frame(width: 24, height: 24)
                    } else {
                        Button { Task { await refreshHubSnapshot(resetRecords: true) } } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12))
                                .frame(width: 24, height: 24)
                                .hoverHighlight(shape: Circle(), opacity: 0.08)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverTooltip("刷新云端状态与记录", alignment: .bottomTrailing)
                    }
                }

                Button {
                    ui.showCloudPopover = false
                    vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverTooltip("打开同步设置", alignment: .bottomTrailing)
            }

            if cloudConfigured {
                Picker("视图", selection: $ui.cloudTab) {
                    Text("概览").tag(0)
                    Text("设备 (\(ui.hubDevices.count))").tag(1)
                    Text("记录 (\(ui.hubRecordsTotal > 0 ? Int(ui.hubRecordsTotal) : ui.hubRecords.count))").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if !cloudConfigured || ui.cloudTab == 0 {
                HStack(alignment: .top, spacing: 10) {
                    let badgeColor: Color = !cloudConfigured ? .secondary : (sync.hubConnected ? (isCatchingUp ? Color(hex: "#007AFF") : Color(hex: "#22C55E")) : Color(hex: "#007AFF"))
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(badgeColor.opacity(0.14))
                        LucideIcon(cloudConfigured ? .cloud : .cloudOff, size: 15, strokeWidth: 2.0)
                            .foregroundStyle(badgeColor)
                    }
                    .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(
                                !cloudConfigured
                                    ? "未启用云端同步"
                                    : (!sync.hubConnected
                                        ? "正在等待重连…"
                                        : (isCatchingUp ? "正在同步云端变更…" : "云端已同步"))
                            )
                            .font(.system(size: 12.5, weight: .semibold))

                            if cloudConfigured {
                                Spacer(minLength: 4)
                                Text(spaceTitle)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if cloudConfigured {
                            Text(serverVersionLabel)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)

                            Button { dockCopyChip(vm.settings.hubUrl, vm: vm, ui: ui) } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: ui.copiedChipValue == vm.settings.hubUrl ? "checkmark" : "link")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(ui.copiedChipValue == vm.settings.hubUrl ? Color(hex: "#16A34A") : .secondary)
                                    Text(ui.copiedChipValue == vm.settings.hubUrl ? "已复制云端地址" : vm.settings.hubUrl)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .hoverTooltip("点击复制云端地址", alignment: .bottomLeading)
                        } else {
                            Text("纯局域网模式下无需配置；开启后支持跨公网加密同步与离线中转。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Button("前往同步设置") {
                                ui.showCloudPopover = false
                                vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let status = ui.hubStatus {
                    let formatter = ByteCountFormatter()
                    let ratio = status.maxBytes > 0 ? min(1.0, Double(status.usedBytes) / Double(status.maxBytes)) : 0
                    let percent = Int((ratio * 100).rounded())
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("云端存储").font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text("\(percent)%")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: ratio)
                        let retentionText = status.retentionDays > 0 ? "保留 \(status.retentionDays) 天" : "永久保留"
                        Text("已用 \(formatter.string(fromByteCount: status.usedBytes)) / \(formatter.string(fromByteCount: status.maxBytes)) · 记录 \(status.itemCount)/\(status.maxItems > 0 ? "\(status.maxItems)" : "不限") · 附件 \(status.blobCount) · \(retentionText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if cloudConfigured && ui.cloudRefreshing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取云端空间配额…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                }

                if let err = ui.cloudErrorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            } else if ui.cloudTab == 1 {
                if ui.cloudRefreshing && ui.hubDevices.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载云端设备列表…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else if ui.hubDevices.isEmpty {
                    Text("云端暂未登记设备").font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(ui.hubDevices) { device in
                                HStack(spacing: 8) {
                                    Image(systemName: dockPlatformSymbol(device.platform))
                                        .font(.system(size: 13))
                                        .foregroundStyle(device.online ? Color(hex: "#16A34A") : .secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 5) {
                                            Text(device.deviceName).font(.system(size: 12, weight: .medium))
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
                                        Text(verText.isEmpty ? dockPlatformTitle(device.platform) : "\(dockPlatformTitle(device.platform)) · v\(verText)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(device.online ? "在线" : "离线")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((device.online ? Color(hex: "#22C55E") : Color.secondary).opacity(0.12), in: Capsule())
                                        .foregroundStyle(device.online ? Color(hex: "#16A34A") : .secondary)
                                }
                                .padding(8)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            } else {
                Text("共 \(ui.hubRecordsTotal) 条云端记录（端到端加密只读视图）")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if ui.cloudRefreshing && ui.hubRecords.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在端到端解密云端记录…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else if ui.hubRecords.isEmpty {
                    Text("当前无云端剪贴板记录").font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(ui.hubRecords) { record in
                                CloudRecordRowView(record: record, redactSecrets: vm.settings.redactSecrets, sync: sync)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                    if ui.hubRecordsHasMore {
                        HStack(spacing: 8) {
                            Button("加载更多") { Task { await refreshHubSnapshot(resetRecords: false) } }
                                .font(.caption)
                                .disabled(ui.cloudRefreshing)
                            if ui.cloudRefreshing { ProgressView().controlSize(.mini) }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 390)
        .onAppear { Task { await refreshHubSnapshot(resetRecords: true) } }
    }
}

struct DockTransferPopoverView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @ObservedObject var ui: DockUIState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let activeTasks = sync.transfers.filter { $0.state == "running" || $0.state == "pending" }
        let failedTasks = sync.transfers.filter { $0.state == "failed" }
        let completedTasks = sync.transfers.filter { $0.state == "completed" }
        let cloudConfigured = vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.isEmpty
        let appliedSeq = sync.hubAppliedSeq
        let isCatchingUp = cloudConfigured && sync.hubLatestSeq > appliedSeq

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("传输中心").font(.system(size: 13.5, weight: .semibold))
                if !activeTasks.isEmpty {
                    Text("\(activeTasks.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color(hex: "#1677FF").opacity(0.14), in: Capsule())
                        .foregroundStyle(Color(hex: "#1677FF"))
                }
                if !failedTasks.isEmpty {
                    Text("失败 \(failedTasks.count)")
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color(hex: "#FF4D4F").opacity(0.14), in: Capsule())
                        .foregroundStyle(Color(hex: "#FF4D4F"))
                }
                Spacer()
                if !failedTasks.isEmpty {
                    Button("全部重试") {
                        for task in failedTasks {
                            sync.retryTransfer(task.transferId, syncKey: task.syncKey)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(hex: "#1677FF"))
                }
                if !completedTasks.isEmpty {
                    Button("清除") { sync.clearFinishedTransfers() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .help("清除已完成记录")
                }
            }

            if isCatchingUp {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        LucideIcon(.history, size: 12, strokeWidth: 2.0)
                            .foregroundStyle(Color(hex: "#1677FF"))
                        Text("正在补齐离线记录")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer()
                        Text("\(appliedSeq) / \(sync.hubLatestSeq)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: Double(appliedSeq) / Double(max(1, sync.hubLatestSeq)))
                }
                .padding(9)
                .background(Color(hex: "#1677FF").opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            if !isCatchingUp && sync.transfers.isEmpty {
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 34, height: 34)
                        LucideIcon(.arrowUpDown, size: 15, strokeWidth: 1.9)
                            .foregroundStyle(.secondary)
                    }
                    Text("暂无文件传输")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("大文件与超 512 KB 图片的同步进度会显示在这里")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            } else if !sync.transfers.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !activeTasks.isEmpty {
                            transferSectionHeader("进行中", count: activeTasks.count)
                            ForEach(activeTasks) { task in
                                transferTaskRow(task)
                            }
                        }
                        if !failedTasks.isEmpty {
                            transferSectionHeader("传输失败", count: failedTasks.count)
                            ForEach(failedTasks) { task in
                                transferTaskRow(task)
                            }
                        }
                        if !completedTasks.isEmpty {
                            transferSectionHeader("最近完成", count: completedTasks.count)
                            ForEach(completedTasks) { task in
                                transferTaskRow(task)
                            }
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func transferSectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func transferTaskRow(_ task: TransferTask) -> some View {
        let isActive = task.state == "running" || task.state == "pending"
        let isFailed = task.state == "failed"
        let routeLabel = task.sourceKind == "lan" ? "局域网" : "云端"
        let dirLabel = task.direction == "upload" ? "上传" : "下载"
        let totalText = ByteCountFormatter.string(fromByteCount: task.totalBytes, countStyle: .file)
        let doneText = ByteCountFormatter.string(fromByteCount: task.completedBytes, countStyle: .file)
        let badgeTint: Color = isFailed
            ? Color(hex: "#FF4D4F")
            : (isActive ? Color(hex: "#1677FF") : Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A"))

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(badgeTint.opacity(0.13))
                    Image(systemName: isFailed ? "exclamationmark.triangle.fill" : (task.direction == "upload" ? "arrow.up" : "arrow.down"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(badgeTint)
                }
                .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if isFailed, let err = task.lastError, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(hex: "#FF4D4F"))
                            .lineLimit(1)
                    } else if isActive {
                        let speedPart = TransferTask.formatSpeed(task.bytesPerSecond).map { " · \($0)" } ?? ""
                        Text("\(routeLabel)\(dirLabel) · \(doneText) / \(totalText) · \(Int((task.progress * 100).rounded()))%\(speedPart)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("\(routeLabel)\(dirLabel) · \(totalText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if isActive {
                    Button("取消") { sync.cancelTransfer(task.transferId) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if isFailed {
                    Button("重试") { sync.retryTransfer(task.transferId, syncKey: task.syncKey) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(hex: "#1677FF"))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color(hex: "#1677FF").opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            if isActive {
                SleekTransferBar(progress: task.progress, height: 3.5)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture {
            if let matched = vm.items.first(where: { $0.syncKey == task.syncKey }) {
                vm.selectedItemId = matched.id
                ui.showTransferPopover = false
            }
        }
    }
}

struct DockCreateGroupPopoverView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var ui: DockUIState
    private let palette = ["#007AFF", "#34C759", "#FF9500", "#AF52DE", "#FF2D55", "#0D9488"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("新建分组").font(.headline)
            TextField("输入分组名称", text: $ui.newGroupName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    vm.createGroup(name: ui.newGroupName, icon: ui.newGroupColor)
                    ui.newGroupName = ""
                    ui.showCreateGroupPopover = false
                }
            HStack(spacing: 8) {
                ForEach(palette, id: \.self) { color in
                    Button {
                        ui.newGroupColor = color
                    } label: {
                        Circle()
                            .fill(Color(hex: color))
                            .frame(width: 18, height: 18)
                            .overlay(
                                Circle().stroke(Color.primary.opacity(ui.newGroupColor == color ? 0.85 : 0), lineWidth: 2)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                Spacer()
                Button("取消") { ui.showCreateGroupPopover = false }
                Button("创建") {
                    vm.createGroup(name: ui.newGroupName, icon: ui.newGroupColor)
                    ui.newGroupName = ""
                    ui.showCreateGroupPopover = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(width: 240)
    }
}

struct ShortcutGuideView: View {
    private let rows = [
        ("⌘Q", "全部 / 收藏切换"), ("Tab / ⇧Tab", "切换分组"),
        ("← / →", "选择卡片"), ("↑ / ↓", "聚焦搜索 / 返回卡片"),
        ("Enter / ⌘Enter", "粘贴 / 纯文本粘贴"), ("Space", "预览详情"),
        ("⌘1…9 / ⌘0", "粘贴第 1~10 张卡片"), ("⌘C", "复制当前卡片"),
        ("⌘O / ⌘M", "外部打开 / 编辑备注"), ("⌘D / ⌘T / ⌘P", "收藏 / 置顶 / 固定窗口"),
        ("⌘N / ⌘F / ⌘,", "新建分组 / 搜索 / 偏好设置"), ("⌘⌫ / Esc", "删除 / 逐层关闭")
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("快捷键速查").font(.headline)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(row.0).font(.system(size: 12, weight: .medium, design: .monospaced))
                    Spacer()
                    Text(row.1).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

final class GroupManagerState: ObservableObject {
    @Published var draft: [ClipboardGroup] = []
    @Published var newName: String = ""
    @Published var newColor: String = "#007AFF"
    @Published var lastRemoved: (group: ClipboardGroup, index: Int)? = nil
}

@MainActor
private final class ColorDotPickerState: ObservableObject {
    @Published var open = false
}

private struct GroupColorDotPicker: View {
    @Binding var selectedHex: String
    let palette: [(hex: String, name: String)]
    @StateObject private var state = ColorDotPickerState()

    var body: some View {
        Button { state.open.toggle() } label: {
            Circle()
                .fill(Color(hex: selectedHex))
                .frame(width: 16, height: 16)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .help("选择分组颜色")
        .popover(isPresented: $state.open, arrowEdge: .bottom) {
            HStack(spacing: 8) {
                ForEach(palette, id: \.hex) { entry in
                    Button {
                        selectedHex = entry.hex
                        state.open = false
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color(hex: entry.hex))
                                .frame(width: 20, height: 20)
                            if selectedHex.caseInsensitiveCompare(entry.hex) == .orderedSame {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(entry.name)
                }
            }
            .padding(10)
        }
    }
}

struct GroupManagerView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var state = GroupManagerState()
    @Environment(\.dismiss) private var dismiss
    private let palette: [(hex: String, name: String)] = [
        ("#007AFF", "蓝色"),
        ("#34C759", "绿色"),
        ("#FF9500", "橙色"),
        ("#AF52DE", "紫色"),
        ("#FF2D55", "玫红"),
        ("#0D9488", "青色")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("管理分组").font(.headline)
                Spacer()
                Text("共 \(state.draft.count) 个")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            if let removed = state.lastRemoved {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.orange)
                    Text("已移除分组「\(removed.group.name)」，点击保存后生效（原记录会保留在历史中）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("撤销") {
                        let insertIndex = min(removed.index, state.draft.count)
                        state.draft.insert(removed.group, at: insertIndex)
                        state.lastRemoved = nil
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if state.draft.isEmpty {
                Text("暂无自定义分组，可在下方直接新建。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(state.draft.indices, id: \.self) { index in
                            HStack(spacing: 8) {
                                GroupColorDotPicker(selectedHex: $state.draft[index].icon, palette: palette)
                                TextField("分组名称", text: $state.draft[index].name)
                                    .textFieldStyle(.roundedBorder)
                                Toggle("隐藏", isOn: $state.draft[index].isHidden).toggleStyle(.checkbox)
                                Button { move(index, -1) } label: { Image(systemName: "chevron.up") }
                                    .controlSize(.small)
                                    .disabled(index == 0)
                                Button { move(index, 1) } label: { Image(systemName: "chevron.down") }
                                    .controlSize(.small)
                                    .disabled(index == state.draft.count - 1)
                                Button(role: .destructive) {
                                    let target = state.draft.remove(at: index)
                                    state.lastRemoved = (target, index)
                                } label: { Image(systemName: "trash") }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            Divider()

            HStack(spacing: 8) {
                GroupColorDotPicker(selectedHex: $state.newColor, palette: palette)
                TextField("输入新分组名称…", text: $state.newName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { appendNewDraft() }
                Button("添加分组") { appendNewDraft() }
                    .disabled(state.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    let removed = Set(vm.groups.map(\.id)).subtracting(state.draft.map(\.id))
                    for id in removed { if let group = vm.groups.first(where: { $0.id == id }) { vm.deleteGroup(group) } }
                    vm.saveGroups(state.draft)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 520)
        .onAppear {
            state.draft = vm.groups.sorted { $0.sortOrder < $1.sortOrder }
            state.lastRemoved = nil
        }
    }

    private func appendNewDraft() {
        let trimmed = state.newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let color = state.newColor
        state.draft.append(ClipboardGroup(
            id: UUID().uuidString.lowercased(),
            name: trimmed,
            icon: color,
            isHidden: false,
            sortOrder: state.draft.count
        ))
        state.newName = ""
        state.newColor = palette[state.draft.count % palette.count].hex
    }

    private func move(_ index: Int, _ offset: Int) {
        let target = index + offset
        guard state.draft.indices.contains(target) else { return }
        state.draft.swapAt(index, target)
    }
}

@MainActor
private final class CloudRecordImageState: ObservableObject {
    @Published var previewImageURL: URL?
    @Published var loadingImage = false
}

struct CloudRecordRowView: View {
    let record: DecryptedCloudRecord
    let redactSecrets: Bool
    @ObservedObject var sync: SyncEngine
    @StateObject private var imgState = CloudRecordImageState()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var typeLabel: String {
        switch record.kind {
        case "image": return "图片"
        case "files": return "文件"
        default:
            switch record.subKind {
            case "html": return "富文本"
            case "rtf": return "RTF"
            case "url": return "链接"
            default: return "文本"
            }
        }
    }

    private var typeTint: Color {
        switch record.kind {
        case "image": return Color(hex: "#0EA5E9")
        case "files": return Color(hex: "#F59E0B")
        default:
            if record.subKind == "html" || record.subKind == "rtf" { return Color(hex: "#8B5CF6") }
            return Color(hex: "#16A34A")
        }
    }

    private var displayPreview: String {
        if record.isSensitive && redactSecrets {
            return "•••• 敏感内容已脱敏 ••••"
        }
        if !record.summary.isEmpty { return record.summary }
        if let name = record.fileName, !name.isEmpty { return name }
        return record.content
    }

    private var timeText: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = iso.date(from: record.createdAt) else { return String(record.createdAt.prefix(16)) }
        let sec = Int(Date().timeIntervalSince(date))
        if sec < 60 { return "刚刚" }
        if sec < 3600 { return "\(sec / 60)分钟前" }
        if sec < 86400 { return "\(sec / 3600)小时前" }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt.string(from: date)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(typeLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeTint.opacity(0.14), in: Capsule())
                    .foregroundStyle(typeTint)

                if record.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(hex: "#F59E0B"))
                }
                if record.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(hex: "#1677FF"))
                }
                if record.isSensitive {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }

                Spacer()
                Text("#\(record.seq) · \(timeText)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            if record.kind == "image", !(record.isSensitive && redactSecrets) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                        if let url = imgState.previewImageURL {
                            AsyncDiskImage(url: url, maxPixelSize: 160, fallbackSystemName: "photo", fallbackTint: .secondary, fallbackFontSize: 16)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else if imgState.loadingImage {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 48, height: 48)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayPreview)
                            .font(.system(size: 11.5))
                            .lineLimit(2)
                        if record.sizeBytes > 0 {
                            Text(Self.byteFormatter.string(fromByteCount: record.sizeBytes))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .task(id: record.syncKey) {
                    guard imgState.previewImageURL == nil, record.imageBlobId != nil, record.imageBlobAvailable else { return }
                    imgState.loadingImage = true
                    imgState.previewImageURL = await sync.loadCloudRecordImagePreview(record)
                    imgState.loadingImage = false
                }
            } else {
                Text(displayPreview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(record.isSensitive && redactSecrets ? .secondary : .primary)
                    .lineLimit(2)
            }

            if let note = record.note, !note.isEmpty {
                Text("备注：\(note)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                Text(record.contentDeviceName.isEmpty ? "未知设备" : record.contentDeviceName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                if record.sizeBytes > 0 && record.kind != "image" {
                    Text("· \(Self.byteFormatter.string(fromByteCount: record.sizeBytes))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                if record.imageBlobId != nil && !record.imageBlobAvailable {
                    Text("· 原图未上传")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
