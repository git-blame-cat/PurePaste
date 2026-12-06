import AppKit
import Foundation
import Network

@MainActor
final class LocalNetworkPermissionProbe: ObservableObject {
    enum Status: Equatable {
        case unknown
        case checking
        case granted
        case denied
        case unavailable(String)

        var title: String {
            switch self {
            case .unknown: "尚未检测"
            case .checking: "检测中…"
            case .granted: "已授权"
            case .denied: "未授权"
            case .unavailable(let reason): "暂不可用：\(reason)"
            }
        }

        var granted: Bool { self == .granted }
    }

    @Published private(set) var status: Status = .unknown
    private var browser: NWBrowser?
    private var generation: UInt64 = 0

    func refresh() {
        generation &+= 1
        let current = generation
        browser?.cancel()
        browser = nil
        status = .checking

        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let probe = NWBrowser(for: .bonjour(type: "_purepaste._tcp", domain: nil), using: parameters)
        browser = probe
        probe.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                switch state {
                case .ready:
                    self.status = .granted
                    self.stopProbe()
                case .waiting(let error), .failed(let error):
                    self.status = Self.isPolicyDenied(error) ? .denied : .unavailable(error.localizedDescription)
                    self.stopProbe()
                case .cancelled:
                    break
                default:
                    self.status = .checking
                }
            }
        }
        probe.start(queue: .global(qos: .utility))
    }

    private func stopProbe() {
        browser?.cancel()
        browser = nil
    }

    func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") else { return }
        NSWorkspace.shared.open(url)
    }

    isolated deinit {
        browser?.cancel()
    }

    private nonisolated static func isPolicyDenied(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code): return code == .EPERM || code == .EACCES
        case .dns(let code): return code == -65_570
        default: return error.localizedDescription.localizedCaseInsensitiveContains("policy")
        }
    }
}
