import AppKit
import SwiftUI

// MARK: - 5. 多端同步（顶部空间卡 + 3 大清晰区块 + 独立配对/云端弹窗）

extension SettingsView {
    @ViewBuilder var syncSections: some View {
        let spaceTitle = sync.activeSpaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的同步空间" : sync.activeSpaceName
        let hubConfigured = vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // Top Hero Card: 当前同步空间
        Section("当前同步空间") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    SettingsBadgeIcon(
                        systemName: vm.settings.syncEnabled ? "wifi" : "wifi.slash",
                        color: vm.settings.syncEnabled ? .blue : .gray,
                        size: 38
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(spaceTitle)
                                .font(.system(size: 15, weight: .semibold))
                            Text("Epoch #\(sync.activeKeyEpoch)")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.12), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                        HStack(spacing: 6) {
                            Text(sync.activeSpaceId)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Button {
                                vm.clipboard.copyIgnoringCapture(sync.activeSpaceId)
                                ui.copiedSpaceId = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { ui.copiedSpaceId = false }
                            } label: {
                                Label(ui.copiedSpaceId ? "已复制" : "复制", systemImage: ui.copiedSpaceId ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(ui.copiedSpaceId ? .green : .accentColor)
                        }
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    StatusPill(
                        text: !vm.settings.syncEnabled
                            ? "同步已关闭"
                            : (!vm.settings.lanEnabled ? "局域网已关闭" : "局域网 \(sync.lanPeers.count) 台在线"),
                        color: !vm.settings.syncEnabled || !vm.settings.lanEnabled
                            ? .secondary
                            : (sync.lanPeers.isEmpty ? .blue : .green)
                    )
                    StatusPill(
                        text: !hubConfigured ? "Go Hub 未配置" : {
                            switch sync.hubConnectionState {
                            case .connected: return "Go Hub 已连接"
                            case .connecting: return "Go Hub 连接中"
                            case .disconnected: return "Go Hub 重连中"
                            }
                        }(),
                        color: !hubConfigured ? .secondary : {
                            switch sync.hubConnectionState {
                            case .connected: return .green
                            case .connecting: return .blue
                            case .disconnected: return .orange
                            }
                        }()
                    )
                    Spacer()
                }

                Text("本机 ID \(sync.localDeviceId.prefix(8)) · 端口 \(String(sync.localLanPort)) · TLS \(sync.localTLSSPKIPin.prefix(12))…")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)

            LabeledContent {
                HStack(spacing: 6) {
                    TextField("", text: $ui.spaceNameInput, prompt: Text("我的同步空间"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                        .onSubmit { commitSpaceName() }
                    Button("保存") { commitSpaceName() }
                        .controlSize(.small)
                        .disabled(ui.spaceNameInput.trimmingCharacters(in: .whitespacesAndNewlines) == spaceTitle)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步空间名称")
                    Text("用于识别当前同步空间，新设备配对时同步下发")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent {
                HStack(spacing: 6) {
                    TextField("", text: $ui.deviceNameInput, prompt: Text(Host.current().localizedName ?? "Mac"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                        .onSubmit { commitDeviceName() }
                    Button("保存") { commitDeviceName() }
                        .controlSize(.small)
                        .disabled(ui.deviceNameInput.trimmingCharacters(in: .whitespacesAndNewlines) == vm.settings.resolvedDeviceName)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本机设备名称")
                    Text("用于局域网发现、配对确认与条目来源展示")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        // Inline incoming pair request banner (if active)
        if let incoming = sync.incomingPairRequest, incoming.comparisonCode != "------" {
            Section("收到局域网加入申请") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("「\(incoming.deviceName)」（\(SyncEngine.formatPlatformName(incoming.platform))）请求加入当前同步空间")
                        .font(.system(size: 13.5, weight: .semibold))
                    HStack(spacing: 10) {
                        Text("核对双方 6 位安全码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(SyncEngine.formatSASCode(incoming.comparisonCode))
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                        Spacer()
                        Button("拒绝", role: .destructive) { sync.rejectIncomingPairRequest() }
                        Button("同意加入") { sync.approveIncomingPairRequest() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.vertical, 4)
            }
        }

        // Block 1: 同步总控与局域网设备
        Section("同步总控与局域网设备") {
            Toggle(isOn: $vm.settings.syncEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用多端同步")
                    Text("纯局域网模式下无需配置 Go Hub 即可完整使用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: $vm.settings.lanEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用局域网直连")
                    Text("同一 Wi‑Fi / 热点下通过 mTLS 满速直传大文件与图片")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!vm.settings.syncEnabled)

            Toggle("远端同步自动写入剪贴板", isOn: $vm.settings.autoWriteClipboard)
                .disabled(!vm.settings.syncEnabled)

            Toggle(isOn: $vm.settings.syncSensitive) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("允许同步敏感内容")
                    Text(
                        vm.settings.collectSecrets
                            ? "默认关闭以保护密码、私钥等敏感文本不出本机；开启后不追溯历史敏感条目"
                            : "当前已在「采集与隐私」中关闭收录敏感内容，仅在手动标记或开启收录后生效"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .disabled(!vm.settings.syncEnabled)

            // 配对操作栏
            LabeledContent("添加设备 / 配对") {
                HStack(spacing: 8) {
                    Button {
                        ui.pairingSheetTab = .showQR
                        ui.showPairingSheet = true
                    } label: {
                        Label("出示本机二维码", systemImage: "qrcode")
                    }
                    .controlSize(.small)
                    .disabled(!vm.settings.syncEnabled || !vm.settings.lanEnabled)

                    Button {
                        ui.pairingSheetTab = .join
                        ui.showPairingSheet = true
                    } label: {
                        Label("扫码或输入配对码加入", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!vm.settings.syncEnabled || !vm.settings.lanEnabled)
                }
            }

            // 已配对设备列表
            let paired = sync.pairedDevices(includeRevoked: true)
            if paired.isEmpty {
                Text("暂无已配对设备，点击上方「出示本机二维码」或「扫码或输入配对码加入」完成配对")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(paired, id: \.deviceId) { peer in
                    let livePeer = sync.lanPeers.first(where: { $0.deviceId == peer.deviceId })
                    let online = livePeer != nil && !peer.isActivelyRevoked
                    let hostText = livePeer?.lanHost ?? peer.lanHost
                    let portValue = livePeer?.lanPort ?? peer.lanPort
                    HStack(spacing: 10) {
                        Image(systemName: platformSymbol(peer.platform))
                            .font(.system(size: 15))
                            .foregroundStyle(peer.isActivelyRevoked ? .red : (online ? .green : .secondary))
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(peer.deviceName)
                                    .font(.system(size: 13, weight: .medium))
                                StatusPill(
                                    text: peer.isActivelyRevoked ? "已撤销" : (online ? "在线" : "离线"),
                                    color: peer.isActivelyRevoked ? .red : (online ? .green : .secondary)
                                )
                            }
                            HStack(spacing: 6) {
                                Text(SyncEngine.formatPlatformName(peer.platform))
                                if let host = hostText, !host.isEmpty, let p = portValue, p > 0 {
                                    Text("· \(host):\(String(p))")
                                        .font(.system(size: 11, design: .monospaced))
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !peer.isActivelyRevoked {
                            Button("重连") {
                                sync.reconnectPeer(peer.deviceId)
                                ui.peerActionIsError = false
                                ui.peerActionFeedback = "已触发重连 \(peer.deviceName)"
                            }
                            .controlSize(.small)
                            .disabled(!vm.settings.syncEnabled || !vm.settings.lanEnabled)

                            Button("撤销", role: .destructive) {
                                do {
                                    try sync.revokePeer(peer.deviceId)
                                    ui.peerActionIsError = false
                                    ui.peerActionFeedback = "已撤销「\(peer.deviceName)」，建议在下方轮换空间密钥以彻底隔离历史密钥"
                                } catch {
                                    ui.peerActionIsError = true
                                    ui.peerActionFeedback = "撤销失败：\(error.localizedDescription)"
                                }
                            }
                            .controlSize(.small)
                        } else {
                            Button("重新批准") {
                                do {
                                    try sync.restorePeer(peer.deviceId)
                                    ui.peerActionIsError = false
                                    ui.peerActionFeedback = "已恢复「\(peer.deviceName)」的同步权限"
                                } catch {
                                    ui.peerActionIsError = true
                                    ui.peerActionFeedback = "恢复失败：\(error.localizedDescription)"
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            if !ui.peerActionFeedback.isEmpty {
                Text(ui.peerActionFeedback)
                    .font(.caption)
                    .foregroundStyle(ui.peerActionIsError ? .red : .secondary)
            }

            // 附近未配对设备（保持与二维码导入一致的空间冲突确认）
            let unpairedNearby = sync.nearbyDevices.filter { !$0.isSameSpace }
            if !unpairedNearby.isEmpty {
                ForEach(unpairedNearby) { dev in
                    HStack(spacing: 10) {
                        Image(systemName: platformSymbol(dev.platform))
                            .font(.system(size: 15))
                            .foregroundStyle(.blue)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(dev.deviceName)
                                    .font(.system(size: 13, weight: .medium))
                                StatusPill(text: "附近新设备", color: .blue)
                            }
                            Text("\(SyncEngine.formatPlatformName(dev.platform)) · 端口 \(String(dev.port))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("加入…") {
                            sync.requestJoinNearbyDevice(dev, replaceExistingSpace: false)
                            ui.pairingSheetTab = .join
                            ui.showPairingSheet = true
                        }
                        .controlSize(.small)
                        .disabled(sync.joinAttempt?.state == .pending)
                    }
                }
            }
        }

        // Block 2: 自建 Go Hub（跨公网与离线中转）
        Section {
            Toggle(isOn: $vm.settings.cloudEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用自建 Go Hub")
                    Text("跨公网与离线中转，全部内容在离开本机前完成端到端加密")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!vm.settings.syncEnabled)

            if vm.settings.cloudEnabled {
                LabeledContent("Hub 地址") {
                    TextField("", text: $ui.hubUrlInput, prompt: Text("https://sync.example.com"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 340)
                        .onSubmit { commitHubConfigAndReconnect() }
                }

                LabeledContent("访问凭证") {
                    HStack(spacing: 6) {
                        TextField("", text: $ui.accessKeyInput, prompt: Text("输入 hub_token（加密保存至本机密钥库）"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: 290)
                            .onSubmit { commitHubConfigAndReconnect() }
                        Button {
                            vm.clipboard.copyIgnoringCapture(ui.accessKeyInput)
                            ui.copiedHubToken = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { ui.copiedHubToken = false }
                        } label: {
                            Image(systemName: ui.copiedHubToken ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(ui.copiedHubToken ? .green : .secondary)
                        }
                        .controlSize(.small)
                        .disabled(ui.accessKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help(ui.copiedHubToken ? "已复制访问凭证" : "复制访问凭证（不收录到剪贴板历史）")
                    }
                }

                LabeledContent {
                    TextField("", text: $ui.hubCertPinInput, prompt: Text("可选：自签 Hub 的 SPKI 指纹（正规域名证书留空）"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(maxWidth: 340)
                        .onSubmit { commitHubConfigAndReconnect() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("证书指纹")
                        Text("正规域名证书留空")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button(ui.hubTesting ? "正在测试…" : "保存并测试连接") {
                        commitHubConfigAndReconnect()
                        ui.hubTesting = true
                        ui.hubTestFeedback = "正在校验 Hub Protocol v3 与当前空间凭证…"
                        Task {
                            do {
                                let result = try await sync.testHubCredentials()
                                let health = result.health
                                let formatter = ByteCountFormatter()
                                let used = formatter.string(fromByteCount: result.devices.hubStatus.usedBytes)
                                let maxBytes = formatter.string(fromByteCount: max(health.quota.maxBytes, result.devices.hubStatus.maxBytes))
                                let verPart = health.serverVersion.flatMap { $0.isEmpty ? nil : "服务端 v\($0)" } ?? "协议 v\(health.protocolVersion)"
                                ui.hubTestFeedback = "连接成功：\(verPart) · 已登记设备 \(result.devices.devices.count) 台 · 已用 \(used) / \(maxBytes)"
                            } catch {
                                ui.hubTestFeedback = "连接失败：\(error.localizedDescription)"
                            }
                            ui.hubTesting = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(
                        !vm.settings.syncEnabled
                            || ui.hubTesting
                            || ui.hubUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || ui.accessKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )

                    if ui.hubTesting { ProgressView().controlSize(.small) }

                    Button("查看云端记录与设备…") {
                        ui.showCloudInspectorSheet = true
                    }
                    .controlSize(.small)
                    .disabled(!hubConfigured)

                    Spacer()

                    if hubConfigured || sync.hubConnected {
                        Button("断开 Hub") {
                            vm.settings.cloudEnabled = false
                            vm.saveSettings()
                            sync.reconnectHubOnly()
                            ui.hubTestFeedback = "已断开 Go Hub（局域网直连保持在线）"
                        }
                        .controlSize(.small)
                    }
                }

                if !ui.hubTestFeedback.isEmpty {
                    Text(ui.hubTestFeedback)
                        .font(.caption)
                        .foregroundStyle(ui.hubTestFeedback.hasPrefix("连接成功") ? .green : .secondary)
                        .textSelection(.enabled)
                }
            }

            LabeledContent {
                NumericSettingField(
                    value: $vm.settings.autoUploadMaxMB,
                    range: 0...500,
                    unit: "MB",
                    zeroLabel: "不自动"
                )
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动上传阈值")
                    Text("超过阈值的大文件需手动点击上传")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!vm.settings.syncEnabled)

            LabeledContent {
                NumericSettingField(
                    value: $vm.settings.autoDownloadMaxMB,
                    range: 0...1000,
                    unit: "MB",
                    zeroLabel: "不自动"
                )
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动下载阈值")
                    Text("超过阈值的文件卡片点击后再按需下载")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!vm.settings.syncEnabled)
        } header: {
            Text("自建 Go Hub（跨公网与离线中转）")
        }

        // Block 3: 安全与危险操作（底部独立隔离）
        Section("安全与危险操作") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("轮换空间密钥（Epoch #\(sync.activeKeyEpoch)）")
                        Text("生成全新端到端加密密钥并执行 Epoch Cutover；离线设备上线后自动补发")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(ui.rotationBusy ? "正在轮换…" : "轮换密钥…", role: .destructive) {
                        ui.showKeyRotationConfirmation = true
                    }
                    .controlSize(.small)
                    .disabled(ui.rotationBusy)
                }
                if !ui.rotationFeedback.isEmpty {
                    Text(ui.rotationFeedback)
                        .font(.caption)
                        .foregroundStyle(ui.rotationFeedback.contains("失败") ? .red : .secondary)
                        .textSelection(.enabled)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("清空云端空间数据")
                        Text("物理删除 Go Hub 上当前空间的全部密文记录与附件，本地历史不受影响")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(ui.resetCloudSpaceBusy ? "正在清空…" : "清空云端数据…", role: .destructive) {
                        ui.showResetCloudSpaceConfirmation = true
                    }
                    .controlSize(.small)
                    .disabled(ui.resetCloudSpaceBusy || vm.settings.hubUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !ui.resetCloudSpaceFeedback.isEmpty {
                    Text(ui.resetCloudSpaceFeedback)
                        .font(.caption)
                        .foregroundStyle(ui.resetCloudSpaceFeedback.contains("失败") ? .red : .green)
                        .textSelection(.enabled)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("离开当前同步空间")
                        Text("断开全部已配对设备并创建全新独立空间，本机剪贴板历史完整保留")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(ui.leaveSpaceBusy ? "正在离开…" : "离开空间…", role: .destructive) {
                        ui.showLeaveSpaceConfirmation = true
                    }
                    .controlSize(.small)
                    .disabled(ui.leaveSpaceBusy)
                }
                if !ui.leaveSpaceFeedback.isEmpty {
                    Text(ui.leaveSpaceFeedback)
                        .font(.caption)
                        .foregroundStyle(ui.leaveSpaceFeedback.contains("失败") ? .red : .green)
                }
            }
        }
    }

    func commitSpaceName() {
        let trimmed = String(ui.spaceNameInput.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let effective = trimmed.isEmpty ? "我的同步空间" : trimmed
        sync.updateSpaceName(effective)
        ui.spaceNameInput = sync.activeSpaceName
    }

    func commitDeviceName() {
        let trimmed = ui.deviceNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostDefault = Host.current().localizedName ?? "Mac"
        vm.settings.customDeviceName = (trimmed.isEmpty || trimmed == hostDefault) ? "" : trimmed
        ui.deviceNameInput = vm.settings.resolvedDeviceName
        vm.saveSettings()
    }

    func commitHubConfigAndReconnect() {
        let trimmedUrl = ui.hubUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = ui.accessKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPin = ui.hubCertPinInput.trimmingCharacters(in: .whitespacesAndNewlines)
        ui.hubUrlInput = trimmedUrl
        ui.accessKeyInput = trimmedToken
        ui.hubCertPinInput = trimmedPin
        // 先写入 vault.enc，确保 saveSettings -> applySettings() 触发 connectHub 时即使用最新凭证
        sync.updateHubToken(trimmedToken)
        vm.settings.hubUrl = trimmedUrl
        vm.settings.hubTlsSpkiPin = trimmedPin.isEmpty ? nil : trimmedPin
        vm.saveSettings()
        // 正交重连：仅重连 Go Hub，绝不中断局域网服务与 mDNS 发现
        sync.reconnectHubOnly()
    }
}
