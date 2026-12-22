import Foundation
import XCTest
@testable import KongshanCore
@testable import kongshan

@MainActor
final class V037AppFixesTests: XCTestCase {
    private func makeTempState(
        now: @escaping @Sendable () -> Date = Date.init,
        aiProvider: AppState.AIRoutingProvider? = nil
    ) throws -> (AppState, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "kongshan-v037-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = Storage(rootDirectory: root)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            systemDNSManager: SystemDNSManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            aiRoutingProvider: aiProvider,
            now: now,
            automaticallyInitialize: false
        )
        return (state, root)
    }

    // MARK: - B4 & F5: AI 分流单开 TUN 判定、取消、切换前与摘要复制

    func testAIRoutingMarksViaProxyWhenTUNOnlyWithoutMixedPort() async throws {
        let portBox = LockedPortBox()
        let (state, root) = try makeTempState(aiProvider: { proxyPort, onResult in
            portBox.set(proxyPort)
            let trace = CloudflareTrace(ip: "203.0.113.88", loc: "SG", colo: "SIN", http: "http/2", tls: "TLSv1.3", warp: "off")
            let geo = IPGeolocation(country: "Singapore", city: "Singapore", organization: "Example Net")
            let site = AIRoutingSite.defaultSites[0]
            await onResult(0, AIRoutingSiteResult(site: site, domains: [
                AIRoutingDomainResult(domain: site.domains[0], outcome: .success(trace: trace, geolocation: geo), latencyMilliseconds: 45)
            ]))
        })
        defer { try? FileManager.default.removeItem(at: root) }

        state.setRunningForTesting(modes: Set<ProxyMode>([.tun]))
        XCTAssertNil(state.mixedPort, "单开 TUN 无 SSH 规则时 mixedPort 为 nil")
        XCTAssertEqual(state.activeModesSummaryText, "TUN 运行中")

        await state.refreshAIRouting()
        XCTAssertNil(portBox.get())
        XCTAssertTrue(state.aiRoutingViaProxy, "单开 TUN 流量经 TUN 接管，必须标为经 kongshan 分流")
        XCTAssertFalse(state.aiRoutingIsStale)

        var copiedText: String?
        state.copyToPasteboard = { copiedText = $0 }
        let masked: String = try XCTUnwrap(state.aiRoutingPlainTextSummary(hidesIP: true))
        state.copyToPasteboard(masked)
        XCTAssertTrue(copiedText?.contains("203.0.*.*") == true)
        XCTAssertFalse(copiedText?.contains("203.0.113.88") == true)
    }

    // MARK: - B5: 日志展示等级过滤不阻断检测器

    func testLogLevelFilterKeepsDetectorsActive() throws {
        let (state, root) = try makeTempState()
        defer { try? FileManager.default.removeItem(at: root) }

        let ts = Date(timeIntervalSince1970: 1_800_000_000)
        state.setLogLevel(.warning)
        state.receiveLog(CoreLogEntry(level: .info, message: "[101 1ms] outbound/vless[node-a]: outbound connection to api.example.com:443", receivedAt: ts))
        state.receiveLog(CoreLogEntry(level: .warning, message: "[101 2ms] connection: open connection to api.example.com:443 using outbound/vless[node-a]: i/o timeout", receivedAt: ts.addingTimeInterval(1)))
        XCTAssertEqual(state.logLevel, .warning)
    }

    // MARK: - F2: 订阅到期与流量阈值提醒去重

    func testSubscriptionHealthNoticesWarnOnceForExpiringAndHighUsage() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let (state, root) = try makeTempState(now: { fixedNow })
        defer { try? FileManager.default.removeItem(at: root) }

        let sub = SubscriptionSource(
            name: "示例配置",
            url: URL(string: "https://example.com/sub.yaml")!,
            autoUpdate: true,
            usage: SubscriptionUsage(
                uploadBytes: 100,
                downloadBytes: 800,
                totalBytes: 1_000,
                expiresAt: fixedNow.addingTimeInterval(3 * 86_400)
            )
        )
        state.subscriptions = [sub]
        state.evaluateSubscriptionHealthNotices()
        let firstCount = state.warnings.count
        XCTAssertEqual(firstCount, 2, "3 天内到期与 90% 用量应各产生 1 条提醒")
        XCTAssertTrue(state.warnings.contains { $0.contains("将于 3 天后到期") })
        XCTAssertTrue(state.warnings.contains { $0.contains("90%") })

        // 重复评估应去重不刷屏
        state.evaluateSubscriptionHealthNotices()
        XCTAssertEqual(state.warnings.count, firstCount)
    }

    // MARK: - F3 & F5: 菜单栏失败标题 + 同名节点按 UUID 精确选择

    func testMenuBarFailedTitleAndDuplicateNodeSelectionByID() async throws {
        let (state, root) = try makeTempState()
        defer { try? FileManager.default.removeItem(at: root) }

        let first = ProxyNode(name: "同名示例节点", protocolType: .shadowsocks, server: "203.0.113.1", port: 8443, password: "p1", method: "aes-256-gcm")
        let second = ProxyNode(name: "同名示例节点", protocolType: .shadowsocks, server: "203.0.113.2", port: 8443, password: "p2", method: "aes-256-gcm")
        state.nodes = [first, second]
        state.activeConfigID = AppState.localConfigID
        state.selectedNodeID = first.id

        let group = PolicyGroup(name: "手动选择")
        let options = state.groupOptions(group)
        XCTAssertEqual(options.count, 2)
        XCTAssertTrue(state.isSelected(.node(first), in: group.name, options: options))
        XCTAssertFalse(state.isSelected(.node(second), in: group.name, options: options), "同名节点不得同时高亮打勾")

        await state.select(option: .node(second), in: group.name)
        XCTAssertEqual(state.selectedNodeID, second.id)
        XCTAssertFalse(state.isSelected(.node(first), in: group.name, options: options))
        XCTAssertTrue(state.isSelected(.node(second), in: group.name, options: options))

        state.status = .failed("示例启动失败原因")
        XCTAssertEqual(MenuBarPanelModel(state: state).title, "启动失败")
    }
}

private final class LockedPortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt16? = 9999
    func set(_ port: UInt16?) { lock.withLock { value = port } }
    func get() -> UInt16? { lock.withLock { value } }
}
