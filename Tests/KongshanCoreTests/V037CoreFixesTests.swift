import Darwin
import Foundation
import XCTest
@testable import KongshanCore

final class V037CoreFixesTests: XCTestCase {
    private let sampleNode = ProxyNode(
        name: "示例节点-01",
        protocolType: .shadowsocks,
        server: "203.0.113.10",
        port: 8443,
        password: "demo-password",
        method: "aes-256-gcm"
    )

    private func preparedRuleSets() -> PreparedRuleSets {
        let root = URL(fileURLWithPath: "/tmp/kongshan-v037-rulesets")
        return PreparedRuleSets(
            geositeCN: root.appending(path: "geosite-cn.srs"),
            geoipCN: root.appending(path: "geoip-cn.srs"),
            ads: nil
        )
    }

    // MARK: - B1: 自定义规则 DNS 分流

    func testCustomProxyAndDirectRulesRouteToExpectedDNSServers() throws {
        var settings = RoutingSettings.defaults
        settings.customRules = [
            CustomRouteRule(order: 0, type: .domainSuffix, value: "proxy.example.com", action: .proxy, proxyGroup: "手动选择"),
            CustomRouteRule(order: 1, type: .domain, value: "direct.example.com", action: .direct)
        ]
        let routing = RoutingConfiguration(settings: settings, ruleSets: preparedRuleSets())
        let runtime = RuntimeParameters(mixedPort: 28_001, clashPort: 28_002, secret: "demo-secret")

        let sysData = try ConfigGenerator.generate(ConfigInput(
            nodes: [sampleNode], selectedNodeID: sampleNode.id, runtime: runtime,
            routing: routing, enabledModes: [.systemProxy], outboundMode: .rule
        ))
        let sysRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: sysData) as? [String: Any])
        let sysRules = try XCTUnwrap((sysRoot["dns"] as? [String: Any])?["rules"] as? [[String: Any]])
        let sysProxy = try XCTUnwrap(sysRules.first { ($0["domain_suffix"] as? [String]) == ["proxy.example.com"] })
        let sysDirect = try XCTUnwrap(sysRules.first { ($0["domain"] as? [String]) == ["direct.example.com"] })
        XCTAssertEqual(sysProxy["server"] as? String, "dns-remote")
        XCTAssertEqual(sysDirect["server"] as? String, "dns-cn")

        let tunData = try ConfigGenerator.generate(ConfigInput(
            nodes: [sampleNode], selectedNodeID: sampleNode.id, runtime: runtime,
            routing: routing, enabledModes: [.tun], outboundMode: .rule
        ))
        let tunRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: tunData) as? [String: Any])
        let tunRules = try XCTUnwrap((tunRoot["dns"] as? [String: Any])?["rules"] as? [[String: Any]])
        let tunProxy = try XCTUnwrap(tunRules.first { ($0["domain_suffix"] as? [String]) == ["proxy.example.com"] })
        let tunDirect = try XCTUnwrap(tunRules.first { ($0["domain"] as? [String]) == ["direct.example.com"] })
        XCTAssertEqual(tunProxy["server"] as? String, "dns-fakeip")
        XCTAssertEqual(tunDirect["server"] as? String, "dns-cn")
    }

    // MARK: - B2: 卸载助手不使用 pkill -f

    func testHelperUninstallScriptUsesPgrepSingBoxInsteadOfPkillF() async throws {
        let box = ScriptCaptureBox()
        try await PrivilegedHelperInstaller.uninstall(authorizer: { script, _ in
            box.set(script)
            return ""
        })
        let capturedScript = box.get()
        XCTAssertFalse(capturedScript.contains("pkill -f"), "pkill -f 会误杀执行卸载命令的父 sh -c 进程")
        XCTAssertTrue(capturedScript.contains("pgrep -x sing-box"))
    }

    // MARK: - B7: FIFO 写入下游无读者时不永久死锁

    func testPOSIXConfigPipeWriteAbortsOnTimeoutWithoutDeadlock() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "kongshan-fifo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fifoURL = dir.appending(path: "test.fifo")
        XCTAssertEqual(mkfifo(fifoURL.path, 0o600), 0)
        let fd = open(fifoURL.path, O_RDWR | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        let largePayload = Data(repeating: 0x41, count: 256 * 1024)
        let started = Date()
        XCTAssertThrowsError(
            try POSIXConfigPipe.writeAllSynchronously(largePayload, to: fd, readerPID: 0, timeout: 0.35)
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0, "应按超时快速返回，绝不永久阻塞")
    }

    // MARK: - O1: 检测器降误报

    func testStalledConnectionDetectorSuppressesLowRatioFalsePositiveAndClearsTrackedOnDiscard() {
        var detector = StalledConnectionDetector()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        var batch: [StalledConnectionDetector.Sample] = []
        for i in 0..<93 {
            batch.append(.init(id: "ok-\(i)", outboundTag: "node-1", network: "tcp", port: 443, upload: 200, download: 500, start: t0))
        }
        for i in 0..<3 {
            batch.append(.init(id: "stall-\(i)", outboundTag: "node-1", network: "tcp", port: 443, upload: 200, download: 0, start: t0))
        }
        let lowRatio = detector.ingest(batch, at: t0.addingTimeInterval(7))
        XCTAssertTrue(lowRatio.isEmpty, "3/96 (3.1%) 低于 15% 比例阈值，不应误报节点卡住")

        // 睡眠前挂起的连接经 discardPending 后，唤醒再发数据不应按睡前 start 立刻判卡住
        var sleepDetector = StalledConnectionDetector()
        let pending = (0..<3).map {
            StalledConnectionDetector.Sample(id: "p-\($0)", outboundTag: "node-2", network: "tcp", port: 443, upload: 0, download: 0, start: t0)
        }
        _ = sleepDetector.ingest(pending, at: t0.addingTimeInterval(1))
        sleepDetector.discardPending()
        let afterWake = (0..<3).map {
            StalledConnectionDetector.Sample(id: "p-\($0)", outboundTag: "node-2", network: "tcp", port: 443, upload: 100, download: 0, start: t0.addingTimeInterval(600))
        }
        XCTAssertTrue(sleepDetector.ingest(afterWake, at: t0.addingTimeInterval(601)).isEmpty)
    }

    func testDNSStallDetectorIgnoresNonDNSContextDeadlineExceeded() {
        let nonDNS = CoreLogLine.parse(
            "[1001 5.0s] connection: open connection to api.example.com:443 using outbound/vless[node-demo]: dial tcp 203.0.113.10:443: context deadline exceeded"
        )
        let dnsStall = CoreLogLine.parse(
            "[1002 10.0s] connection: open connection to api.example.com:443 using outbound/direct[direct]: lookup api.example.com: (exchange4: context deadline exceeded)"
        )
        XCTAssertFalse(DNSStallDetector.isResolutionStall(nonDNS), "纯 TCP 建连超时不应误算 DNS 停摆")
        XCTAssertTrue(OutboundFailureDetector.isFailedAttempt(nonDNS), "非 DNS 超时应计入出站建连失败")
        XCTAssertTrue(DNSStallDetector.isResolutionStall(dnsStall))
    }

    // MARK: - O3 & O5: 解析加固与公开脱敏

    func testClashSubscriptionSkipsOddRealityShortIDAndPreservesNumericListItems() throws {
        let yaml = """
        proxies:
          - name: 123
            type: ss
            server: 203.0.113.20
            port: 8443
            cipher: aes-256-gcm
            password: demo-password
          - name: 坏短ID节点
            type: vless
            server: 203.0.113.21
            port: 443
            uuid: 11111111-2222-3333-4444-555555555555
            tls: true
            servername: example.com
            reality-opts:
              public-key: demo-public-key
              short-id: 12345
        proxy-groups:
          - name: 节点选择
            type: select
            proxies:
              - 123
              - DIRECT
        """
        let result = try ClashSubscriptionConverter.convert(yaml: yaml, sourceID: UUID())
        XCTAssertEqual(result.nodes.map(\.name), ["123"])
        XCTAssertEqual(result.policyGroups.first?.members, ["123", "DIRECT"])
        XCTAssertFalse(result.warnings.isEmpty, "奇数位 Reality short-id 应被跳过并记录警告")
    }

    func testRuleSetConverterStripsUTF8BOM() throws {
        let raw = Data("\u{FEFF}example.com\napi.example.com\n".utf8)
        let result = try ClashRuleSetConverter.convert(raw, behavior: .domain, format: .text)
        XCTAssertEqual(result.content.entryCount, 2)
        XCTAssertTrue(result.skipped.isEmpty)
    }

    func testDiagnosticRedactorHidesDoHServerNamePathAndRuleSetPath() throws {
        let full: [String: Any] = [
            "dns": [
                "servers": [
                    [
                        "tag": "dns-remote",
                        "type": "https",
                        "server": "203.0.113.53",
                        "path": "/secret-token-path",
                        "tls": ["enabled": true, "server_name": "private-doh.example.com"]
                    ]
                ]
            ],
            "route": [
                "rule_set": [
                    [
                        "tag": "sub-rs-1",
                        "type": "local",
                        "format": "binary",
                        "path": "/Users/example/Library/Application Support/kongshan/rule-sets/private-vendor-list.srs"
                    ]
                ]
            ]
        ]
        let raw = try JSONSerialization.data(withJSONObject: full)
        let redacted = try DiagnosticRedactor.shareableConfig(from: raw)
        let text = String(decoding: redacted, as: UTF8.self)
        XCTAssertFalse(text.contains("private-doh.example.com"))
        XCTAssertFalse(text.contains("secret-token-path"))
        XCTAssertFalse(text.contains("private-vendor-list"))
        XCTAssertFalse(text.contains("/Users/example"))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: redacted) as? [String: Any])
        let ruleSets = try XCTUnwrap((decoded["route"] as? [String: Any])?["rule_set"] as? [[String: Any]])
        XCTAssertEqual(ruleSets.first?["path"] as? String, "~/rule-sets/<rule-set-1>.srs")
    }
}

private final class ScriptCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func set(_ value: String) { lock.withLock { text = value } }
    func get() -> String { lock.withLock { text } }
}
