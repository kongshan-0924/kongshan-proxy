import Darwin
import Foundation
import Observation
import ServiceManagement
import XCTest
@testable import KongshanCore
@testable import kongshan

private actor FakeURLDelayTester: URLDelayTesting {
    private(set) var log: [String] = []
    private(set) var peakPerServer: [String: Int] = [:]
    private var inFlight: [String: Int] = [:]
    private let prepareError: Error?
    private let latency: Duration?

    init(prepareError: Error? = nil, latency: Duration? = nil) {
        self.prepareError = prepareError
        self.latency = latency
    }

    func prepare(nodes: [ProxyNode], resolver: String) async throws {
        log.append("prepare:\(nodes.count)")
        if let prepareError { throw prepareError }
    }

    func delay(of node: ProxyNode, testURL: URL, timeoutMilliseconds: Int) async -> DelayResult {
        inFlight[node.server, default: 0] += 1
        peakPerServer[node.server] = max(peakPerServer[node.server] ?? 0, inFlight[node.server]!)
        if let latency { try? await Task.sleep(for: latency) }
        inFlight[node.server, default: 1] -= 1
        return .success(120)
    }
    func finishSoon() async { log.append("finish") }
    func shutdown() async { log.append("shutdown") }
}

private actor CallCounter {
    private var value = 0

    func increment() -> Int {
        value += 1
        return value
    }
}

private actor StringRecorder {
    private var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }

    func snapshot() -> [String] {
        values
    }
}

private func manualNode(name: String, server: String) -> ManualHysteria2 {
    ManualHysteria2(
        name: name,
        server: server,
        port: 443,
        password: "secret",
        sni: server,
        skipCertificateVerification: false,
        obfsPassword: nil,
        uploadMbps: 20,
        downloadMbps: 100
    )
}

@MainActor
final class AppStateTests: XCTestCase {
    func testTrafficFormattingUsesNativeUnitsAndHandlesLargeValues() {
        XCTAssertEqual(AppState.formatBytes(0), "")
        XCTAssertTrue(AppState.formatBytes(5 * 1_024 * 1_024 * 1_024).contains("GB"))
        XCTAssertTrue(AppState.formatRate(1_024).hasSuffix("/s"))
    }

    func testPerAppRuleUpsertReplacesExistingProcessAndCanRemove() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )

        await state.upsertProcessRule(processName: "Game", action: .direct, proxyTarget: nil)
        XCTAssertEqual(state.processRules.count, 1)
        XCTAssertEqual(state.processRules.first?.action, .direct)

        await state.upsertProcessRule(processName: "game", action: .proxy, proxyTarget: "node-target")
        XCTAssertEqual(state.processRules.count, 1)
        XCTAssertEqual(state.processRules.first?.value, "game")
        XCTAssertEqual(state.processRules.first?.proxyGroup, "node-target")

        await state.removeProcessRule(state.processRules[0].id)
        XCTAssertTrue(state.processRules.isEmpty)
    }

    func testForcedProxyRuleNormalizesUpsertsAndCanRemove() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )

        let firstDomain = await state.upsertForcedProxyRule(type: .domainSuffix, value: "*.Example.COM.")
        let replacedDomain = await state.upsertForcedProxyRule(type: .domainSuffix, value: "example.com")
        let ip = await state.upsertForcedProxyRule(type: .ipCIDR, value: "203.0.113.8")
        XCTAssertTrue(firstDomain)
        XCTAssertTrue(replacedDomain)
        XCTAssertTrue(ip)

        XCTAssertEqual(state.forcedProxyRules.count, 2)
        XCTAssertEqual(state.forcedProxyRules.map(\.value), ["example.com", "203.0.113.8/32"])

        await state.removeForcedProxyRule(state.forcedProxyRules[0].id)
        XCTAssertEqual(state.forcedProxyRules.map(\.value), ["203.0.113.8/32"])
    }

    func testForcedProxyRuleRejectsInvalidAndLoopbackTargets() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )

        let url = await state.upsertForcedProxyRule(type: .domainSuffix, value: "https://example.com/path")
        let localhost = await state.upsertForcedProxyRule(type: .domainSuffix, value: "localhost")
        let loopbackIP = await state.upsertForcedProxyRule(type: .ipCIDR, value: "127.0.0.2")
        XCTAssertFalse(url)
        XCTAssertFalse(localhost)
        XCTAssertFalse(loopbackIP)
        XCTAssertTrue(state.forcedProxyRules.isEmpty)
        XCTAssertNotNil(state.errorMessage)
    }

    func testTestAndSelectFastestChoosesLowestSuccessfulNode() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            tcpPingProvider: { host, _, _ in .success(host == "fast.example" ? 18 : 90) },
            automaticallyInitialize: false
        )
        state.speedTestMethod = .tcpPing
        await state.addManual(manualNode(name: "慢节点", server: "slow.example"))
        await state.addManual(manualNode(name: "快节点", server: "fast.example"))

        await state.testAndSelectFastest(in: "手动选择")

        XCTAssertEqual(state.selectedNode?.name, "快节点")
        XCTAssertEqual(state.delays[state.selectedNode!.id]!, 18)
    }

    /// 网关会替目标完成握手（软路由透明代理）时不测：测出来全是网关的几毫秒，会误导用户挑节点。
    /// 真机 2026-10-07「手动网关」位置：10 个节点地址的握手全是 2～4 毫秒。
    func testTCPSpeedTestRefusesWhenGatewayInterceptsConnections() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pings = CallCounter()
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            tcpPingProvider: { _, _, _ in
                _ = await pings.increment()
                return .success(3)
            },
            gatewayInterceptionProbe: { _, _, _ in "向公网不存在的地址握手也成功了" },
            automaticallyInitialize: false
        )
        state.speedTestMethod = .tcpPing
        await state.addManual(manualNode(name: "原节点", server: "first.example"))
        await state.addManual(manualNode(name: "其他节点", server: "second.example"))
        let originalID = state.selectedNodeID

        await state.testAndSelectFastest(in: "手动选择")
        await state.testDelay(state.nodes[0])

        let count = await pings.increment() - 1
        XCTAssertEqual(count, 0, "网关接管时一个节点都不该测")
        XCTAssertEqual(state.selectedNodeID, originalID, "不能按网关的假延迟去换节点")
        XCTAssertTrue(state.delays.values.allSatisfy { $0 == nil })
        XCTAssertTrue(state.errorMessage?.contains("网关会接管连接") == true, state.errorMessage ?? "")
        XCTAssertTrue(state.errorMessage?.contains("真实延迟") == true)
    }

    func testTestAndSelectFastestKeepsSelectionWhenEveryTestFails() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            tcpPingProvider: { _, _, _ in .failure("timeout") },
            automaticallyInitialize: false
        )
        state.speedTestMethod = .tcpPing
        await state.addManual(manualNode(name: "原节点", server: "first.example"))
        await state.addManual(manualNode(name: "其他节点", server: "second.example"))
        let originalID = state.selectedNodeID

        await state.testAndSelectFastest(in: "手动选择")

        XCTAssertEqual(state.selectedNodeID, originalID)
        XCTAssertTrue(state.errorMessage?.contains("没有测延迟成功") == true)
    }

    func testTestAndSelectFastestOnlyTestsCurrentPolicyMembers() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let calls = StringRecorder()
        let source = SubscriptionSource(
            name: "policy-test",
            url: URL(string: "https://example.com/sub.yaml")!
        )
        let included = ProxyNode(
            sourceID: source.id,
            name: "组内节点",
            protocolType: .shadowsocks,
            server: "included.example",
            port: 443,
            password: "secret",
            method: "aes-128-gcm"
        )
        let excluded = ProxyNode(
            sourceID: source.id,
            name: "组外节点",
            protocolType: .shadowsocks,
            server: "excluded.example",
            port: 443,
            password: "secret",
            method: "aes-128-gcm"
        )
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            tcpPingProvider: { host, _, _ in
                await calls.append(host)
                return .success(host == "included.example" ? 20 : 200)
            },
            automaticallyInitialize: false
        )
        state.speedTestMethod = .tcpPing
        state.subscriptions = [source]
        state.nodes = [included, excluded]
        state.activeConfigID = source.id
        state.selectedNodeID = excluded.id
        state.discoveredPolicyGroups[source.id] = [
            PolicyGroup(name: "流媒体", kind: .selector, members: [included.name])
        ]

        await state.testAndSelectFastest(in: "流媒体")

        let testedHosts = await calls.snapshot()
        XCTAssertEqual(testedHosts, ["included.example"])
        XCTAssertEqual(state.selectedNodeID, excluded.id, "非主策略的选择不应改写全局主节点")
        XCTAssertEqual(state.selectedMemberName(in: "流媒体"), included.name)
        XCTAssertFalse(state.delays.keys.contains(excluded.id))
    }

    /// 订阅组里列了、却没导入成节点的名字（内核不支持 XHTTP 等）：以前显示成「策略引用」，
    /// 用户以为是另一个策略；现在单独标出，不能选，也不会被当成默认选择。
    func testGroupMembersThatWereNotImportedAreMarkedUnavailable() {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = SubscriptionSource(name: "sub", url: URL(string: "https://example.com/sub.yaml")!)
        let node = ProxyNode(
            sourceID: source.id, name: "香港", protocolType: .shadowsocks,
            server: "hk.example", port: 443, password: "secret", method: "aes-128-gcm"
        )
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )
        state.subscriptions = [source]
        state.nodes = [node]
        state.activeConfigID = source.id
        let auto = PolicyGroup(name: "自动", kind: .urltest, members: ["香港", "东京-XHTTP"])
        let main = PolicyGroup(name: "主组", kind: .selector, members: ["东京-XHTTP", "自动", "香港", "direct"])
        state.discoveredPolicyGroups[source.id] = [main, auto]

        let options = state.groupOptions(main)
        XCTAssertEqual(options.map(\.id), ["missing:东京-XHTTP", "ref:自动", node.id.uuidString, "ref:direct"])
        XCTAssertEqual(options.map(\.isAvailable), [false, true, true, true])
        XCTAssertEqual(state.selectedMemberName(in: "自动"), "香港", "默认选择要跳过用不了的成员")
    }

    func testAllDelaysPublishesResultsInBatches() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            tcpPingProvider: { _, _, _ in .success(25) },
            automaticallyInitialize: false
        )
        state.speedTestMethod = .tcpPing
        state.nodes = (0..<20).map { index in
            ProxyNode(
                name: "node-\(index)",
                protocolType: .shadowsocks,
                server: "127.0.0.1",
                port: 443,
                password: "secret",
                method: "aes-128-gcm"
            )
        }
        state.activeConfigID = AppState.localConfigID
        state.selectedNodeID = state.nodes.first?.id
        let firstBatch = ObservationCounter()
        withObservationTracking {
            _ = state.delays
        } onChange: {
            Task { @MainActor in firstBatch.set(state.delays.count) }
        }

        await state.testAllDelays()
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(state.delays.count, 20)
        XCTAssertEqual(firstBatch.value, 20, "小于发布批次时应一次性合并，不能逐节点刷新")
    }

    func testAllDelaysCanBeCancelledWithoutDispatchingRemainingNodes() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            tcpPingProvider: { _, _, _ in
                try? await Task.sleep(for: .milliseconds(200))
                return Task.isCancelled ? .failure("cancelled") : .success(25)
            },
            automaticallyInitialize: false
        )
        state.speedTestMethod = .tcpPing
        state.nodes = (0..<100).map { index in
            ProxyNode(
                name: "node-\(index)",
                protocolType: .shadowsocks,
                server: "127.0.0.1",
                port: 443,
                password: "secret",
                method: "aes-128-gcm"
            )
        }
        state.activeConfigID = AppState.localConfigID
        state.selectedNodeID = state.nodes.first?.id

        state.startAllDelayTests()
        try await waitUntil { state.isTestingAllDelays }
        state.cancelDelayTests()
        try await waitUntil { !state.isTestingAllDelays }

        XCTAssertLessThan(state.speedTestProgress.completed, 100)
        XCTAssertLessThan(state.delays.count, 100)
    }

    func testExitDiagnosticRefreshKeepsLastSuccessWhenNextRequestFails() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let attempts = CallCounter()
        let success = ExitDiagnosticsReport(
            exit: ExitIPInfo(ip: "203.0.113.8", country: "Japan", city: "Tokyo", organization: "Example ISP"),
            resolvers: [],
            dns: DNSLeakAssessment(status: .indeterminate, detail: "未取得 DNS 解析器结果"),
            checkedAt: Date(timeIntervalSince1970: 100)
        )
        let state = AppState(
            storage: Storage(rootDirectory: root),
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            exitDiagnosticsProvider: { _ in
                if await attempts.increment() == 1 { return success }
                throw URLError(.cannotConnectToHost)
            },
            automaticallyInitialize: false
        )

        await state.refreshExitDiagnostics()
        XCTAssertEqual(state.exitDiagnostics, success)
        XCTAssertNil(state.exitDiagnosticsError)

        await state.refreshExitDiagnostics()
        XCTAssertEqual(state.exitDiagnostics, success)
        XCTAssertTrue(state.exitDiagnosticsError?.contains("出口诊断失败") == true)
    }

    func testStartWithoutNodesFailsBeforeSystemProxyMutation() async {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let calls = CommandCalls()
        let storage = Storage(rootDirectory: root)
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                HTTPDownload(data: Data(), statusCode: 500)
            },
            systemProxyManager: SystemProxyManager(storage: storage) { arguments, _ in
                await calls.append(arguments)
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )

        await state.startSystemProxy()

        XCTAssertEqual(state.status, .failed("当前配置没有可用节点"))
        let commandCalls = await calls.values()
        XCTAssertTrue(commandCalls.isEmpty)
    }

    func testAddingManualNodePersistsAndSelectsFirstNode() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                HTTPDownload(data: Data(), statusCode: 500)
            },
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )

        await state.addManual(ManualHysteria2(
            name: "自建 01",
            server: "hy.example.com",
            port: 443,
            password: "secret",
            sni: "hy.example.com",
            skipCertificateVerification: false,
            obfsPassword: nil,
            uploadMbps: 20,
            downloadMbps: 100
        ))

        XCTAssertEqual(state.nodes.map(\.name), ["自建 01"])
        XCTAssertEqual(state.selectedNodeID, state.nodes.first?.id)
        XCTAssertNil(state.errorMessage)
        let persistedData = try await storage.readIfPresent(from: root.appending(path: "manual-nodes.json"))
        let persisted = try XCTUnwrap(persistedData)
        XCTAssertEqual(try JSONDecoder().decode([ProxyNode].self, from: persisted).map(\.name), ["自建 01"])
    }

    func testLoadsAndPersistsRoutingSettingsWhileOffline() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        var initial = RoutingSettings.defaults
        initial.bypassDomains = ["initial.local"]
        try await storage.writeAtomically(
            try JSONEncoder().encode(initial),
            to: root.appending(path: "rules.json")
        )
        let calls = CommandCalls()
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                HTTPDownload(data: Data(), statusCode: 500)
            },
            systemProxyManager: SystemProxyManager(storage: storage) { arguments, _ in
                await calls.append(arguments)
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )
        await state.initialize()
        XCTAssertEqual(state.routingSettings, initial)

        var updated = initial
        updated.blockAds = true
        updated.customRules = [
            CustomRouteRule(order: 0, type: .domainSuffix, value: "example.com", action: .proxy, proxyGroup: "自动选择")
        ]
        await state.applyRoutingSettings(updated)

        XCTAssertEqual(state.routingSettings, updated)
        XCTAssertEqual(state.status, .off)
        XCTAssertNil(state.errorMessage)
        let persisted = try Data(contentsOf: root.appending(path: "rules.json"))
        XCTAssertEqual(try JSONDecoder().decode(RoutingSettings.self, from: persisted), updated)
        let commandCalls = await calls.values()
        XCTAssertTrue(commandCalls.isEmpty)
    }

    func testOfflineSSHProxyTargetPersistsWithoutLeavingActiveProxyCommand() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let sshManager = RecordingSSHProxyConfigManager()
        let relay = FakeLocalTCPRelay(port: 36_815)
        let state = AppState(
            storage: storage,
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            proxyRelay: relay,
            sshProxyConfigManager: sshManager,
            automaticallyInitialize: false
        )

        let added = await state.upsertSSHProxyTarget(address: "203.0.113.10", port: 2_222)
        XCTAssertTrue(added)

        XCTAssertEqual(state.sshProxyTargets, [SSHProxyTarget(address: "203.0.113.10", port: 2_222)])
        let calls = await sshManager.values()
        XCTAssertEqual(calls.last?.targets, [])
        XCTAssertNil(calls.last?.relayPort)
        XCTAssertNil(relay.currentTarget)
        let persisted = try JSONDecoder().decode(
            RoutingSettings.self,
            from: Data(contentsOf: root.appending(path: "rules.json"))
        )
        XCTAssertEqual(persisted.sshProxyTargets, state.sshProxyTargets)
    }

    /// 用户真机 2026-11-29：有 SSH 规则、~/.ssh/config 是符号链接，开代理报「内核启动失败」。
    /// 现在写入失败只留一条告警，代理照常开起来。
    func testStartWithUnwritableSSHConfigStillRunsAndWarns() async throws {
        let sshManager = RecordingSSHProxyConfigManager(failOnNonEmpty: true)
        let fixture = try await makeRunningFixture(
            sshProxyTargets: [SSHProxyTarget(address: "203.0.113.10", port: 2_222)],
            sshProxyConfigManager: sshManager
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertNil(fixture.state.errorMessage)
        XCTAssertEqual(
            fixture.state.warnings.filter { $0.hasPrefix(AppState.sshProxyWarningPrefix) }.count, 1
        )
        let calls = await sshManager.values()
        XCTAssertTrue(calls.contains { !$0.targets.isEmpty })
    }

    func testRunningSSHProxyTargetInstallsAfterReloadAndRemovesOnStop() async throws {
        let sshManager = RecordingSSHProxyConfigManager()
        let fixture = try await makeRunningFixture(sshProxyConfigManager: sshManager)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let added = await fixture.state.upsertSSHProxyTarget(address: "203.0.113.10", port: 2_222)
        XCTAssertTrue(added)
        var calls = await sshManager.values()
        XCTAssertEqual(calls.last?.targets, [SSHProxyTarget(address: "203.0.113.10", port: 2_222)])
        XCTAssertEqual(calls.last?.relayPort, fixture.relayPort)

        await fixture.state.stop()

        calls = await sshManager.values()
        XCTAssertEqual(calls.last?.targets, [])
        XCTAssertNil(calls.last?.relayPort)
        XCTAssertEqual(fixture.state.status, .off)
    }

    /// SSH 规则写不进 ~/.ssh/config（如它是指向 dotfiles 的符号链接）只告警：规则照存、代理不动。
    /// 2026-11-29 前是整次分流应用回滚，用户在链接下连规则都加不上。
    func testTUNSSHProxyConfigFailureOnlyWarnsAndKeepsRuntime() async throws {
        let sshManager = RecordingSSHProxyConfigManager(failOnNonEmpty: true)
        let fixture = try await makeModeFixture(
            initialMode: .tun,
            sshProxyConfigManager: sshManager
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let added = await fixture.state.upsertSSHProxyTarget(address: "203.0.113.10", port: 2_222)

        XCTAssertTrue(added)
        XCTAssertEqual(fixture.state.sshProxyTargets, [SSHProxyTarget(address: "203.0.113.10", port: 2_222)])
        XCTAssertTrue(fixture.state.warnings.contains { $0.hasPrefix(AppState.sshProxyWarningPrefix) })
        XCTAssertNil(fixture.state.errorMessage)
        XCTAssertEqual(fixture.state.status, .on)
        let tunIsActive = await fixture.privileged.isActive()
        let userCorePID = await fixture.core.currentPID
        XCTAssertTrue(tunIsActive)
        XCTAssertNil(userCorePID)
    }

    func testRunningRoutingUpdateReusesRuntimeAndKeepsSystemProxyEnabled() async throws {
        let fixture = try await makeRunningFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertEqual(fixture.state.status, .on)

        var updated = RoutingSettings.defaults
        updated.bypassDomains.append("intranet.example")
        updated.customRules = [
            CustomRouteRule(order: 0, type: .processName, value: "backup", action: .proxy, proxyGroup: "手动选择")
        ]
        let startedAt = ContinuousClock.now
        await fixture.state.applyRoutingSettings(updated)
        let elapsed = startedAt.duration(to: .now)
        print("M2 hot restart measured: \(elapsed)")

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.routingSettings, updated)
        XCTAssertEqual(fixture.state.mixedPort, fixture.relayPort)
        XCTAssertNil(fixture.state.errorMessage)
        XCTAssertLessThan(elapsed, .seconds(2))
        try await ClashAPIClient(
            controller: URL(string: "http://127.0.0.1:\(fixture.runtime.clashPort)")!,
            secret: fixture.runtime.secret
        ).health()
        let commands = await fixture.network.arguments
        XCTAssertEqual(commands.filter { $0.first == "-setwebproxy" }.count, 1)
        XCTAssertTrue(commands.contains(
            ["-setproxybypassdomains", "Wi-Fi"] + updated.systemProxyBypassEntries
        ))
        XCTAssertEqual(
            try JSONDecoder().decode(
                RoutingSettings.self,
                from: Data(contentsOf: fixture.root.appending(path: "rules.json"))
            ),
            updated
        )
        await fixture.state.stop()
        XCTAssertEqual(fixture.state.status, .off)
    }

    func testSystemProxyUsesRelayPortWhileCoreUsesPrivateBackendPort() async throws {
        let fixture = try await makeRunningFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertNotEqual(fixture.relayPort, fixture.runtime.mixedPort)
        XCTAssertEqual(fixture.state.mixedPort, fixture.relayPort)
        XCTAssertEqual(fixture.relay.currentTarget, fixture.runtime.mixedPort)

        let commands = await fixture.network.arguments
        XCTAssertTrue(commands.contains(["-setwebproxy", "Wi-Fi", "127.0.0.1", "\(fixture.relayPort)"]))
        XCTAssertFalse(commands.contains(["-setwebproxy", "Wi-Fi", "127.0.0.1", "\(fixture.runtime.mixedPort)"]))

        let snapshot = try JSONSerialization.jsonObject(
            with: Data(contentsOf: fixture.root.appending(path: "config.json"))
        ) as? [String: Any]
        let inbound = try XCTUnwrap((snapshot?["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(inbound["listen_port"] as? Int, Int(fixture.runtime.mixedPort))
        XCTAssertNotEqual(inbound["listen_port"] as? Int, Int(fixture.relayPort))

        await fixture.state.stop()
        XCTAssertNil(fixture.relay.currentTarget)
    }

    func testCoreHealthFailureRestartsOldConfigurationAndKeepsProxyOn() async throws {
        let fixture = try await makeRunningFixture(healthFailures: [2])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = fixture.state.routingSettings
        var updated = original
        updated.bypassDomains = ["new.local"]
        updated.bypassCIDRs = []

        await fixture.state.applyRoutingSettings(updated)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.routingSettings, original)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧配置") == true)
        let healthCalls = await fixture.health.callCount
        XCTAssertEqual(healthCalls, 3)
        try await ClashAPIClient(
            controller: URL(string: "http://127.0.0.1:\(fixture.runtime.clashPort)")!,
            secret: fixture.runtime.secret
        ).health()
        let commands = await fixture.network.arguments
        XCTAssertFalse(commands.contains(
            ["-setproxybypassdomains", "Wi-Fi"] + RoutingSettings.mandatoryProxyBypass + ["new.local"]
        ))
        await fixture.state.stop()
    }

    func testBypassFailureRestartsOldCoreAndKeepsOldRules() async throws {
        let fixture = try await makeRunningFixture(
            failOnceFor: ["-setproxybypassdomains", "Wi-Fi"]
                + RoutingSettings.mandatoryProxyBypass + ["new.local"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = fixture.state.routingSettings
        var updated = original
        updated.bypassDomains = ["new.local"]
        updated.bypassCIDRs = []

        await fixture.state.applyRoutingSettings(updated)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.routingSettings, original)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧配置") == true)
        let commands = await fixture.network.arguments
        XCTAssertTrue(commands.contains(
            ["-setproxybypassdomains", "Wi-Fi"] + RoutingSettings.mandatoryProxyBypass + ["new.local"]
        ))
        XCTAssertTrue(commands.contains(
            ["-setproxybypassdomains", "Wi-Fi"] + original.systemProxyBypassEntries
        ))
        let healthCalls = await fixture.health.callCount
        XCTAssertEqual(healthCalls, 3)
        await fixture.state.stop()
    }

    func testFailureToRestoreOldCoreRestoresSystemProxyAndMarksFailed() async throws {
        let sshManager = RecordingSSHProxyConfigManager()
        let sshTarget = SSHProxyTarget(address: "203.0.113.10", port: 2_222)
        let fixture = try await makeRunningFixture(
            healthFailures: [2, 3],
            sshProxyTargets: [sshTarget],
            sshProxyConfigManager: sshManager
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var updated = fixture.state.routingSettings
        updated.bypassDomains = ["new.local"]
        updated.bypassCIDRs = []

        await fixture.state.applyRoutingSettings(updated)

        if case .failed = fixture.state.status {
            // Expected terminal state.
        } else {
            XCTFail("Expected failed state, got \(fixture.state.status)")
        }
        XCTAssertNil(fixture.state.mixedPort)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appending(path: "proxy-recovery.json").path))
        let isRunning = await fixture.core.isRunning
        XCTAssertFalse(isRunning)
        let sshCalls = await sshManager.values()
        XCTAssertEqual(sshCalls.last?.targets, [])
        XCTAssertNil(sshCalls.last?.relayPort)
    }

    func testOldSettingsDefaultToSystemModeAndNewModePersists() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        try await storage.writeAtomically(
            Data(#"{"selectedNodeID":null,"testURL":"http://example.com/generate_204"}"#.utf8),
            to: root.appending(path: "settings.json")
        )
        let privileged = FakePrivilegedLauncher(root: root)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: privileged,
            automaticallyInitialize: false
        )

        await state.initialize()

        XCTAssertEqual(state.preferredMode, .systemProxy)
        XCTAssertNil(state.activeMode)
        XCTAssertEqual(state.tunSettings, .defaults)
        XCTAssertEqual(state.subscriptionUpdateSettings, .defaults)
        await state.switchMode(to: .tun)
        XCTAssertEqual(state.preferredMode, .tun)
        XCTAssertEqual(state.status, .off)

        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "settings.json")))
                as? [String: Any]
        )
        XCTAssertEqual(persisted["preferredMode"] as? String, "tun")
        XCTAssertEqual((persisted["tunSettings"] as? [String: Any])?["strictRoute"] as? Bool, false)
        XCTAssertEqual(
            (persisted["subscriptionUpdateSettings"] as? [String: Any])?["intervalHours"] as? Int,
            24
        )

        let reloaded = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: privileged,
            automaticallyInitialize: false
        )
        await reloaded.initialize()
        XCTAssertEqual(reloaded.preferredMode, .tun)
        XCTAssertEqual(reloaded.tunSettings, .defaults)
        XCTAssertEqual(reloaded.subscriptionUpdateSettings, .defaults)
    }

    func testSwitchSystemProxyToTUNFullyStopsOldTakeoverFirst() async throws {
        let fixture = try await makeModeFixture(initialMode: .systemProxy)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertEqual(fixture.state.activeMode, .systemProxy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.proxyRecoveryURL.path))

        await fixture.state.switchMode(to: .tun)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.preferredMode, .tun)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.proxyRecoveryURL.path))
        let tunIsActive = await fixture.privileged.isActive()
        let userCoreIsRunning = await fixture.core.isRunning
        XCTAssertTrue(tunIsActive)
        XCTAssertFalse(userCoreIsRunning)
        let configs = await fixture.privileged.startedConfigs()
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(configs.last)) as? [String: Any])
        let inbound = try XCTUnwrap((root["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(inbound["type"] as? String, "tun")
        let events = await fixture.events.values()
        let violations = await fixture.events.invariantViolations()
        XCTAssertEqual(events, [.systemEnable, .systemRestore, .tunStart])
        XCTAssertTrue(violations.isEmpty)
    }

    func testSwitchTUNToSystemProxyStopsRootBeforeNetworkSetup() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertEqual(fixture.state.activeMode, .tun)
        let initiallyActive = await fixture.privileged.isActive()
        XCTAssertTrue(initiallyActive)

        await fixture.state.switchMode(to: .systemProxy)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.preferredMode, .systemProxy)
        XCTAssertEqual(fixture.state.activeMode, .systemProxy)
        let tunIsActive = await fixture.privileged.isActive()
        let userCoreIsRunning = await fixture.core.isRunning
        XCTAssertFalse(tunIsActive)
        XCTAssertTrue(userCoreIsRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.proxyRecoveryURL.path))
        let events = await fixture.events.values()
        let violations = await fixture.events.invariantViolations()
        XCTAssertEqual(events, [.tunStart, .tunStop, .systemEnable])
        XCTAssertTrue(violations.isEmpty)
        await fixture.state.stop()
    }

    func testNewModeFailureLeavesBothTakeoversOff() async throws {
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            tunStartError: ModeTestError.startFailed
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await fixture.state.switchMode(to: .tun)

        if case .failed = fixture.state.status {
            // Expected terminal state.
        } else {
            XCTFail("Expected failed state, got \(fixture.state.status)")
        }
        XCTAssertEqual(fixture.state.preferredMode, .tun)
        XCTAssertNil(fixture.state.activeMode)
        let tunIsActive = await fixture.privileged.isActive()
        let userCoreIsRunning = await fixture.core.isRunning
        XCTAssertFalse(tunIsActive)
        XCTAssertFalse(userCoreIsRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.proxyRecoveryURL.path))
        let events = await fixture.events.values()
        XCTAssertEqual(events, [.systemEnable, .systemRestore, .tunStart])
    }

    func testInitializeAndTerminationSurfaceTUNRecoveryFailures() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let recoveryFailure = FakePrivilegedLauncher(
            root: root,
            recoverError: ModeTestError.recoveryFailed
        )
        let failedInitialization = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: recoveryFailure,
            automaticallyInitialize: false
        )

        await failedInitialization.initialize()

        XCTAssertFalse(failedInitialization.isReady)
        if case .failed = failedInitialization.status {
            // Expected recovery failure.
        } else {
            XCTFail("Expected failed initialization")
        }

        let sshManager = RecordingSSHProxyConfigManager()
        let sshTarget = SSHProxyTarget(address: "203.0.113.10", port: 2_222)
        let fixture = try await makeModeFixture(
            initialMode: .tun,
            tunStopError: ModeTestError.stopFailed,
            sshProxyTargets: [sshTarget],
            sshProxyConfigManager: sshManager
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let canTerminate = await fixture.state.prepareForTermination()
        XCTAssertFalse(canTerminate)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        let tunIsActive = await fixture.privileged.isActive()
        XCTAssertTrue(tunIsActive)
        let sshCalls = await sshManager.values()
        XCTAssertEqual(sshCalls.last?.targets, [sshTarget])
        XCTAssertNotNil(sshCalls.last?.relayPort)
    }

    func testTUNRoutingUpdateReusesRuntimeAndNeverCallsNetworkSetup() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let initialConfigs = await fixture.privileged.attemptedConfigs()
        let initialConfig = try XCTUnwrap(initialConfigs.last)
        let initialRuntime = try clashRuntime(from: initialConfig)
        let networkCallsBefore = await fixture.network.arguments.count
        var updated = fixture.state.routingSettings
        // 跳过 TUN 是独立列表，route_exclude_address 只跟它走
        updated.bypassCIDRs = ["172.31.0.0/16"]
        updated.tunExcludeCIDRs = ["10.20.0.0/16", "192.168.50.0/24"]

        await fixture.state.applyRoutingSettings(updated)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertEqual(fixture.state.routingSettings, updated)
        let configs = await fixture.privileged.attemptedConfigs()
        XCTAssertEqual(configs.count, 2)
        let updatedConfig = try XCTUnwrap(configs.last)
        XCTAssertEqual(try clashRuntime(from: updatedConfig).controller, initialRuntime.controller)
        XCTAssertEqual(try clashRuntime(from: updatedConfig).secret, initialRuntime.secret)
        XCTAssertEqual(
            try tunRouteExclusions(from: updatedConfig),
            ["10.20.0.0/16", "192.168.50.0/24"]
        )
        let networkCallsAfter = await fixture.network.arguments.count
        let events = await fixture.events.values()
        XCTAssertEqual(networkCallsAfter, networkCallsBefore)
        XCTAssertEqual(events, [.tunStart, .tunStop, .tunStart])
    }

    func testTUNRoutingStartFailureRestoresOldRootConfiguration() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun, tunStartFailureCalls: [2])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let oldSettings = fixture.state.routingSettings
        var updated = oldSettings
        updated.bypassCIDRs = ["10.88.0.0/16"]

        await fixture.state.applyRoutingSettings(updated)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertEqual(fixture.state.routingSettings, oldSettings)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧 TUN 配置") == true)
        let tunIsActive = await fixture.privileged.isActive()
        let attempts = await fixture.privileged.attemptedConfigs()
        let networkArguments = await fixture.network.arguments
        XCTAssertTrue(tunIsActive)
        XCTAssertEqual(attempts.count, 3)
        guard attempts.count == 3 else { return }
        XCTAssertEqual(attempts[0], attempts[2])
        XCTAssertNotEqual(attempts[0], attempts[1])
        // TUN 流程只允许出现 DNS 接管相关命令，绝不允许改系统代理。
        XCTAssertTrue(networkArguments.allSatisfy(Self.isDNSTakeoverCommand))
    }

    func testTUNRoutingDoubleStartFailureLeavesNoTakeoverOrRuntime() async throws {
        let sshManager = RecordingSSHProxyConfigManager()
        let sshTarget = SSHProxyTarget(address: "203.0.113.10", port: 2_222)
        let fixture = try await makeModeFixture(
            initialMode: .tun,
            tunStartFailureCalls: [2, 3],
            sshProxyTargets: [sshTarget],
            sshProxyConfigManager: sshManager
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var updated = fixture.state.routingSettings
        updated.bypassCIDRs = ["10.99.0.0/16"]

        await fixture.state.applyRoutingSettings(updated)

        if case .failed = fixture.state.status {
            // Expected terminal failure.
        } else {
            XCTFail("Expected failed state, got \(fixture.state.status)")
        }
        XCTAssertNil(fixture.state.activeMode)
        XCTAssertNil(fixture.state.mixedPort)
        let tunIsActive = await fixture.privileged.isActive()
        let coreIsRunning = await fixture.core.isRunning
        let networkArguments = await fixture.network.arguments
        XCTAssertFalse(tunIsActive)
        XCTAssertFalse(coreIsRunning)
        let sshCalls = await sshManager.values()
        XCTAssertEqual(sshCalls.last?.targets, [])
        XCTAssertNil(sshCalls.last?.relayPort)
        // TUN 流程只允许出现 DNS 接管相关命令，绝不允许改系统代理。
        XCTAssertTrue(networkArguments.allSatisfy(Self.isDNSTakeoverCommand))
    }

    func testOfflineTUNSettingsPersistWithoutStartingTakeover() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let privileged = FakePrivilegedLauncher(root: root)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: privileged,
            automaticallyInitialize: false
        )
        var settings = TunSettings.defaults
        settings.strictRoute = true

        await state.applyTunSettings(settings)

        XCTAssertEqual(state.tunSettings, settings)
        XCTAssertEqual(state.status, .off)
        let attempts = await privileged.attemptedConfigs()
        XCTAssertTrue(attempts.isEmpty)
        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "settings.json")))
                as? [String: Any]
        )
        XCTAssertEqual((persisted["tunSettings"] as? [String: Any])?["strictRoute"] as? Bool, true)
    }

    func testActiveTUNStrictRouteUpdateUsesPrivilegedTransaction() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var settings = fixture.state.tunSettings
        settings.strictRoute = true

        await fixture.state.applyTunSettings(settings)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertEqual(fixture.state.tunSettings, settings)
        let attempts = await fixture.privileged.attemptedConfigs()
        let networkArguments = await fixture.network.arguments
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(try tunStrictRoute(from: try XCTUnwrap(attempts.last)), true)
        // TUN 流程只允许出现 DNS 接管相关命令，绝不允许改系统代理。
        XCTAssertTrue(networkArguments.allSatisfy(Self.isDNSTakeoverCommand))
    }

    func testActiveTUNStrictRouteFailureRestoresOldConfiguration() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun, tunStartFailureCalls: [2])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let oldSettings = fixture.state.tunSettings
        var requested = oldSettings
        requested.strictRoute = true

        await fixture.state.applyTunSettings(requested)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertEqual(fixture.state.tunSettings, oldSettings)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧 TUN 配置") == true)
        let attempts = await fixture.privileged.attemptedConfigs()
        XCTAssertEqual(attempts.count, 3)
        guard attempts.count == 3 else { return }
        XCTAssertEqual(attempts[0], attempts[2])
        XCTAssertEqual(try tunStrictRoute(from: attempts[1]), true)
    }

    func testOldSettingsDefaultDNSAndOfflineCustomDNSPersists() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        try await storage.writeAtomically(
            Data(#"{"selectedNodeID":null,"testURL":"http://example.com/generate_204"}"#.utf8),
            to: root.appending(path: "settings.json")
        )
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: FakePrivilegedLauncher(root: root),
            automaticallyInitialize: false
        )

        await state.initialize()
        XCTAssertEqual(state.dnsSettings, .defaults)

        let custom = customDNSSettings
        await state.applyDNSSettings(custom)

        XCTAssertEqual(state.status, .off)
        XCTAssertEqual(state.dnsSettings, custom)
        XCTAssertNil(state.errorMessage)
        let data = try Data(contentsOf: root.appending(path: "settings.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let persisted = try XCTUnwrap(object["dnsSettings"] as? [String: Any])
        XCTAssertEqual(persisted["domesticDoH"] as? String, custom.domesticDNS)
        XCTAssertEqual(persisted["remoteDoH"] as? String, custom.remoteDoH)
    }

    func testActiveSystemDNSUpdateRestartsCoreWithoutReenablingProxy() async throws {
        let fixture = try await makeRunningFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let networkCallsBefore = await fixture.network.arguments

        await fixture.state.applyDNSSettings(customDNSSettings)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .systemProxy)
        XCTAssertEqual(fixture.state.dnsSettings, customDNSSettings)
        XCTAssertNil(fixture.state.errorMessage)
        let config = try Data(contentsOf: fixture.root.appending(path: "config.json"))
        XCTAssertEqual(try dnsURLs(from: config), customDNSSettings)
        let networkCallsAfter = await fixture.network.arguments
        XCTAssertEqual(
            networkCallsAfter.filter { $0.first == "-setwebproxy" }.count,
            networkCallsBefore.filter { $0.first == "-setwebproxy" }.count
        )
        let healthCalls = await fixture.health.callCount
        XCTAssertEqual(healthCalls, 2)
        await fixture.state.stop()
    }

    /// DNS / TUN 设置与分流热重载共用一把锁。持锁期间进来的分流请求必须由持锁者接着跑完：
    /// 此前 DNS 应用结束只放锁、不管排队的请求，改规则的调用方永远 await 不返回。
    func testRoutingApplyQueuedBehindDNSApplyCompletes() async throws {
        let fixture = try await makeRunningFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        final class Box: @unchecked Sendable { var routed: Bool? }
        let box = Box()

        let dns = Task { await fixture.state.applyDNSSettings(customDNSSettings) }
        try await waitUntil { fixture.state.isApplyingRouting }
        var updated = fixture.state.routingSettings
        updated.bypassDomains = ["queued.local"]
        updated.bypassCIDRs = []
        let routing = Task { box.routed = await fixture.state.applyRoutingSettings(updated) }

        await dns.value
        try await waitUntil { box.routed != nil }
        await routing.value
        XCTAssertEqual(box.routed, true)
        XCTAssertEqual(fixture.state.routingSettings.bypassDomains, ["queued.local"])
        XCTAssertEqual(fixture.state.dnsSettings, customDNSSettings)
        XCTAssertFalse(fixture.state.isApplyingRouting)
        await fixture.state.stop()
    }

    func testActiveSystemDNSHealthFailureRestoresOldConfiguration() async throws {
        let fixture = try await makeRunningFixture(healthFailures: [2])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = fixture.state.dnsSettings

        await fixture.state.applyDNSSettings(customDNSSettings)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.dnsSettings, original)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧配置") == true)
        let healthCalls = await fixture.health.callCount
        XCTAssertEqual(healthCalls, 3)
        try await ClashAPIClient(
            controller: URL(string: "http://127.0.0.1:\(fixture.runtime.clashPort)")!,
            secret: fixture.runtime.secret
        ).health()
        await fixture.state.stop()
    }

    func testActiveTUNDNSUpdateUsesPrivilegedTransaction() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let networkCallsBefore = await fixture.network.arguments.count

        await fixture.state.applyDNSSettings(customDNSSettings)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertEqual(fixture.state.dnsSettings, customDNSSettings)
        XCTAssertNil(fixture.state.errorMessage)
        let attempts = await fixture.privileged.attemptedConfigs()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(try dnsURLs(from: try XCTUnwrap(attempts.last)), customDNSSettings)
        let networkCallsAfter = await fixture.network.arguments.count
        XCTAssertEqual(networkCallsAfter, networkCallsBefore)
    }

    func testActiveTUNDNSFailureRestoresOldConfiguration() async throws {
        let fixture = try await makeModeFixture(initialMode: .tun, tunStartFailureCalls: [2])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = fixture.state.dnsSettings

        await fixture.state.applyDNSSettings(customDNSSettings)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeMode, .tun)
        XCTAssertEqual(fixture.state.dnsSettings, original)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧 TUN 配置") == true)
        let attempts = await fixture.privileged.attemptedConfigs()
        XCTAssertEqual(attempts.count, 3)
        guard attempts.count == 3 else { return }
        XCTAssertEqual(attempts[0], attempts[2])
        XCTAssertEqual(try dnsURLs(from: attempts[1]), customDNSSettings)
    }

    /// 图表每四秒发布一个点，速率数字每两秒发布；原始流仍每秒采样，
    /// 会话累计量不会因此漏记。
    func testDashboardMonitoringKeepsSixtyPointsAndIsIdempotent() async throws {
        // 250 个样本 → 下标 0、3、7…247 入图共 63 点 → 截到 60 点。
        let streams = DashboardStreamFixture(sampleCount: 250)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.state.startDashboardMonitoring()
        fixture.state.startDashboardMonitoring()
        // 60 点在第 240 个样本左右就凑齐了，此时流里还有约 10 个缓冲样本没被消费；
        // 只等点数会让断言和剩余样本的消费赛跑（xctest 单独重跑时稳定复现）。
        // 必须等到速率到达最后一个样本 249，曲线截断后的序列才是确定的。
        try await waitUntil {
            fixture.state.trafficHistory.count == 60 && fixture.state.activeConnectionCount == 2
                && fixture.state.uploadRate == 249
        }

        // 最后一个样本是 249，速率发布仍要到达它。
        XCTAssertEqual(fixture.state.uploadRate, 249)
        XCTAssertEqual(fixture.state.downloadRate, 498)
        XCTAssertEqual(fixture.state.trafficHistory.first?.upload, 11)
        XCTAssertEqual(fixture.state.trafficHistory.last?.download, 494)
        let uploads = fixture.state.trafficHistory.map(\.upload)
        XCTAssertEqual(uploads, Array(stride(from: Int64(11), through: 247, by: 4)))
        XCTAssertEqual(fixture.state.coreMemory, 4_194_304)
        XCTAssertNotNil(fixture.state.runtimeStartedAt)
        XCTAssertEqual(streams.requestCount(path: "/traffic"), 1)
        XCTAssertEqual(streams.requestCount(path: "/connections"), 1)

        fixture.state.stopDashboardMonitoring()
        try await waitUntil { streams.terminationCount == 2 }
        await fixture.state.stop()
    }

    func testMenuAndDashboardShareOneMonitorUntilLastConsumerLeaves() async throws {
        let streams = DashboardStreamFixture(sampleCount: 3)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // 流量流两方共用一条；`/connections` 按仪表盘是否在屏换档（只剩菜单栏 5 秒、仪表盘在 1 秒），
        // 换档就是收掉旧订阅、按新间隔重订。
        func connectionIntervals() -> [String?] {
            streams.requests.filter { $0.url?.path == "/connections" }.map { request in
                request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
                    .queryItems?.first { $0.name == "interval" }?.value
            }
        }
        fixture.state.startMenuBarMonitoring()
        try await waitUntil { connectionIntervals() == ["5000"] }
        fixture.state.startDashboardMonitoring()
        try await waitUntil { connectionIntervals() == ["5000", "1000"] && streams.terminationCount == 1 }
        XCTAssertEqual(streams.requestCount(path: "/traffic"), 1)

        fixture.state.stopDashboardMonitoring()
        try await waitUntil { connectionIntervals() == ["5000", "1000", "5000"] && streams.terminationCount == 2 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(streams.requestCount(path: "/traffic"), 1, "菜单栏还在，流量流不能被收掉")
        XCTAssertEqual(streams.terminationCount, 2)

        fixture.state.stopMenuBarMonitoring()
        try await waitUntil { streams.terminationCount == 4 }
        await fixture.state.stop()
    }

    func testDashboardMonitoringDoesNothingWhileProxyIsOff() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let streams = DashboardStreamFixture(sampleCount: 1)
        let storage = Storage(rootDirectory: root)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            },
            automaticallyInitialize: false
        )

        state.startDashboardMonitoring()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(streams.requests.isEmpty)
        XCTAssertTrue(state.trafficHistory.isEmpty)
    }

    func testDashboardStreamFailureWarnsAndProxyStopCancelsRemainingStream() async throws {
        let streams = DashboardStreamFixture(sampleCount: 0, failTraffic: true)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.state.startDashboardMonitoring()
        try await waitUntil {
            fixture.state.warnings.contains { $0.contains("流量推送已断开") }
        }
        XCTAssertEqual(fixture.state.status, .on)

        await fixture.state.stop()

        XCTAssertEqual(fixture.state.status, .off)
        // 三条：/traffic（已失败）、/connections、以及常开的 /logs。
        // 停内核必须把它们全收掉，一条不留。
        try await waitUntil { streams.terminationCount == 3 }
    }

    func testLogMonitoringKeepsTwoThousandEntriesAndIsIdempotent() async throws {
        let streams = LogStreamFixture(sampleCount: 2_005)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.state.startLogMonitoring()
        fixture.state.startLogMonitoring()
        try await waitUntil { fixture.state.liveLogs.count == 2_000 }

        XCTAssertEqual(fixture.state.liveLogs.first?.entry.message, "message-5")
        XCTAssertEqual(fixture.state.liveLogs.last?.entry.message, "message-2004")
        XCTAssertEqual(streams.requestCount(level: "info"), 1)

        fixture.state.clearLiveLogs()
        XCTAssertTrue(fixture.state.liveLogs.isEmpty)

        // 关掉日志页**不再断流**：这条流是 DNS 停摆与出站失败两个检测器的唯一输入，
        // 跟着页面开关等于检测器几乎全程失明（真机 2026-09-02 因此丢掉一次 100% 建连失败的证据）。
        fixture.state.stopLogMonitoring()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(streams.terminationCount, 0, "关页面不该掐断检测器的输入")

        await fixture.state.stop()
        try await waitUntil { streams.terminationCount == 1 }
    }

    /// 日志行是**成批**并入 `liveLogs` 的，不是逐行。
    ///
    /// 逐行 append 时 `@Observable` 每行失效一次整棵视图图，而内核忙起来一秒能推几十行
    /// → 一秒几十次全量重排，且正好发生在用户盯着日志页的时候。攒批不丢行，只是最多
    /// 晚 200ms 显示。
    ///
    /// 判据：**第一次通知过后列表里已经有一大批行**。逐行 append 的话这个值恒为 1。
    /// 这样只需订阅一次就能定性，不必去数总通知次数（那要反复重订，反而不稳）。
    func testLogEntriesAreFlushedInBatchesInsteadOfPerLine() async throws {
        let lineCount = 300
        let streams = LogStreamFixture(sampleCount: lineCount)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // onChange 在写入**之前**回调，所以要跳到下一个主线程节拍再读批量大小。
        let firstBatch = ObservationCounter()
        let state = fixture.state
        withObservationTracking {
            _ = state.liveLogs
        } onChange: {
            Task { @MainActor in firstBatch.set(state.liveLogs.count) }
        }

        fixture.state.startLogMonitoring()
        try await waitUntil { fixture.state.liveLogs.count == lineCount }
        try await waitUntil { firstBatch.value > 0 }

        // 一行都不能少，顺序也不能乱。
        XCTAssertEqual(fixture.state.liveLogs.first?.entry.message, "message-0")
        XCTAssertEqual(fixture.state.liveLogs.last?.entry.message, "message-\(lineCount - 1)")
        XCTAssertGreaterThan(
            firstBatch.value,
            1,
            "第一次通知后只有 \(firstBatch.value) 行，说明退回了逐行 append"
        )

        fixture.state.stopLogMonitoring()
        await fixture.state.stop()
    }

    /// 清空之后，尚未并入的行不能在下一次 flush 时"复活"。
    func testClearingLogsDropsPendingEntries() async throws {
        let streams = LogStreamFixture(sampleCount: 50)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.state.startLogMonitoring()
        try await waitUntil { !fixture.state.liveLogs.isEmpty }

        fixture.state.clearLiveLogs()
        XCTAssertTrue(fixture.state.liveLogs.isEmpty)
        // 等够一个 flush 周期：若 pending 没被丢弃，这里就会冒出旧行。
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(fixture.state.liveLogs.isEmpty, "清空后待发的旧行不该复活")

        fixture.state.stopLogMonitoring()
        await fixture.state.stop()
    }

    func testChangingLogLevelCancelsOldStreamBeforeStartingNewOne() async throws {
        let streams = LogStreamFixture(sampleCount: 0)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.state.startLogMonitoring()
        try await waitUntil { streams.requestCount(level: "info") == 1 }

        // v0.3.7：切换日志页展示等级不再降级内核日志流（避免故障检测器失明），只在 UI 侧过滤显示。
        fixture.state.setLogLevel(.warning)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(fixture.state.logLevel, .warning)
        XCTAssertEqual(streams.terminationCount, 0)
        XCTAssertEqual(streams.requestCount(level: "info"), 1)
        XCTAssertEqual(streams.requestCount(level: "warn"), 0)

        fixture.state.stopLogMonitoring()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(streams.terminationCount, 0)
        await fixture.state.stop()
        try await waitUntil { streams.terminationCount == 1 }
    }

    func testLogMonitoringDoesNothingWhileProxyIsOff() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let streams = LogStreamFixture(sampleCount: 1)
        let storage = Storage(rootDirectory: root)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            },
            automaticallyInitialize: false
        )

        state.startLogMonitoring()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(streams.requests.isEmpty)
        XCTAssertTrue(state.liveLogs.isEmpty)
    }

    func testLogStreamFailureWarnsWithoutStoppingProxy() async throws {
        let streams = LogStreamFixture(sampleCount: 0, fails: true)
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(
                    controller: controller,
                    secret: secret,
                    streamFactory: streams.stream(for:)
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.state.startLogMonitoring()
        try await waitUntil {
            fixture.state.warnings.contains { $0.contains("内核日志推送已断开") }
        }

        XCTAssertEqual(fixture.state.status, .on)
        await fixture.state.stop()
    }

    func testSubscriptionUpdateSettingsPersistWhileOffline() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            automaticallyInitialize: false
        )
        let settings = SubscriptionUpdateSettings(enabled: false, intervalHours: 12)

        await state.setSubscriptionUpdateSettings(settings)

        XCTAssertEqual(state.subscriptionUpdateSettings, settings)
        XCTAssertNil(state.nextSubscriptionUpdateAt)
        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "settings.json")))
                as? [String: Any]
        )
        XCTAssertEqual(
            (persisted["subscriptionUpdateSettings"] as? [String: Any])?["enabled"] as? Bool,
            false
        )
        XCTAssertEqual(
            (persisted["subscriptionUpdateSettings"] as? [String: Any])?["intervalHours"] as? Int,
            12
        )
    }

    func testOverdueSubscriptionRefreshUpdatesNodesAndReschedulesOneShot() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let now = Date(timeIntervalSince1970: 20_000)
        let scheduler = SubscriptionUpdateScheduler(
            now: { now },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        let notifications = FakeNotificationSender()
        let updatedYAML = Self.updatedSubscriptionYAML
        let source = SubscriptionSource(
            name: "airport",
            url: URL(string: "https://example.com/sub.yaml")!,
            lastUpdatedAt: now.addingTimeInterval(-7_200)
        )
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                HTTPDownload(data: Data(updatedYAML.utf8), statusCode: 200)
            },
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            subscriptionUpdateScheduler: scheduler,
            notificationSender: notifications,
            now: { now },
            automaticallyInitialize: false
        )
        state.subscriptions = [source]
        state.nodes = [ProxyNode(
            sourceID: source.id,
            name: "old",
            protocolType: .shadowsocks,
            server: "1.1.1.1",
            port: 443,
            password: "old",
            method: "aes-128-gcm"
        )]
        state.activeConfigID = source.id

        await state.setSubscriptionUpdateSettings(
            SubscriptionUpdateSettings(enabled: true, intervalHours: 1)
        )
        try await waitUntil {
            state.nodes.map(\.name) == ["updated"]
                && state.subscriptions.first?.lastUpdatedAt == now
                && state.nextSubscriptionUpdateAt == now.addingTimeInterval(3_600)
        }

        let notificationCount = await notifications.count
        XCTAssertEqual(notificationCount, 0)
        await scheduler.cancel()
    }

    func testScheduledCacheFallbackKeepsNodesAndNotificationDenialOnlyWarns() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        let now = Date(timeIntervalSince1970: 20_000)
        let lastSuccess = now.addingTimeInterval(-7_200)
        let scheduler = SubscriptionUpdateScheduler(now: { now })
        let notifications = FakeNotificationSender(error: FakeNotificationError.denied)
        let source = SubscriptionSource(
            name: "airport",
            url: URL(string: "https://example.com/sub.yaml")!,
            lastUpdatedAt: lastSuccess
        )
        try Data(Self.cachedSubscriptionYAML.utf8).write(to: storage.cacheURL(for: source))
        let oldNode = ProxyNode(
            sourceID: source.id,
            name: "cached",
            protocolType: .shadowsocks,
            server: "1.1.1.1",
            port: 443,
            password: "cached",
            method: "aes-128-gcm"
        )
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                HTTPDownload(data: Data(), statusCode: 503)
            },
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            subscriptionUpdateScheduler: scheduler,
            notificationSender: notifications,
            now: { now },
            automaticallyInitialize: false
        )
        state.subscriptions = [source]
        state.nodes = [oldNode]
        state.activeConfigID = source.id

        await state.setSubscriptionUpdateSettings(
            SubscriptionUpdateSettings(enabled: true, intervalHours: 1)
        )
        try await waitUntil {
            state.warnings.contains { $0.contains("通知未发送") }
        }

        XCTAssertEqual(state.nodes, [oldNode])
        XCTAssertEqual(state.subscriptions.first?.lastUpdatedAt, lastSuccess)
        XCTAssertTrue(state.warnings.contains { $0.contains("继续使用缓存") })
        let notificationCount = await notifications.count
        XCTAssertEqual(notificationCount, 1)
        await scheduler.cancel()
    }

    func testInactiveSubscriptionChangesDoNotRestartRunningCore() async throws {
        let responses = SubscriptionResponses([
            """
            proxies:
              - {name: inactive-a, type: ss, server: 2.2.2.2, port: 443, cipher: aes-128-gcm, password: first}
            """,
            """
            proxies:
              - {name: inactive-b, type: ss, server: 3.3.3.3, port: 443, cipher: aes-128-gcm, password: second}
            """
        ])
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            subscriptionLoader: { _ in
                let yaml = await responses.next()
                return HTTPDownload(data: Data(yaml.utf8), statusCode: 200)
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let initialPID = await fixture.core.currentPID

        await fixture.state.importSubscription(
            url: URL(string: "https://example.com/inactive.yaml")!,
            name: "inactive"
        )
        let sourceID = try XCTUnwrap(fixture.state.subscriptions.first?.id)
        XCTAssertEqual(fixture.state.activeConfigID, AppState.localConfigID)
        let afterImportPID = await fixture.core.currentPID
        XCTAssertEqual(afterImportPID, initialPID)

        await fixture.state.refreshSubscription(id: sourceID)
        XCTAssertEqual(fixture.state.nodes.filter { $0.sourceID == sourceID }.map(\.name), ["inactive-b"])
        let afterRefreshPID = await fixture.core.currentPID
        XCTAssertEqual(afterRefreshPID, initialPID)

        await fixture.state.setActiveConfig(sourceID)
        let activeSubscriptionPID = await fixture.core.currentPID
        XCTAssertNotEqual(activeSubscriptionPID, initialPID, "切换到变化后的配置仍必须重启内核")
        await fixture.state.stop()
    }

    func testActiveConfigSwitchRollsUIAndPersistenceBackWhenCoreReloadFails() async throws {
        let fixture = try await makeRunningFixture(healthFailures: [2])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let oldConfigID = try XCTUnwrap(fixture.state.activeConfigID)
        let oldNodeID = try XCTUnwrap(fixture.state.selectedNodeID)
        let source = SubscriptionSource(
            name: "reload-failure",
            url: URL(string: "https://example.com/reload-failure.yaml")!
        )
        let newNode = ProxyNode(
            sourceID: source.id,
            name: "new-node",
            protocolType: .shadowsocks,
            server: "127.0.0.1",
            port: 9,
            password: "secret",
            method: "aes-128-gcm"
        )
        fixture.state.subscriptions = [source]
        fixture.state.nodes.append(newNode)

        await fixture.state.setActiveConfig(source.id)

        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertEqual(fixture.state.activeConfigID, oldConfigID)
        XCTAssertEqual(fixture.state.selectedNodeID, oldNodeID)
        XCTAssertTrue(fixture.state.errorMessage?.contains("已恢复旧配置") == true)
        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: fixture.root.appending(path: "settings.json"))
            ) as? [String: Any]
        )
        XCTAssertEqual(persisted["activeConfigID"] as? String, oldConfigID.uuidString)
        await fixture.state.stop()
    }

    func testLoginItemManagerMapsEverySystemStatus() {
        XCTAssertEqual(LoginItemManager.map(.notRegistered), .notRegistered)
        XCTAssertEqual(LoginItemManager.map(.enabled), .enabled)
        XCTAssertEqual(LoginItemManager.map(.requiresApproval), .requiresApproval)
        // 系统的 .notFound 不是错误：ad-hoc 签名的 App 在第一次 register() 之前
        // 系统本来就查不到它。必须映射成「可注册」而不是与「不是应用包」混为一谈——
        // 混了以后界面会禁掉开关并显示「应用包不可用」，用户被永久挡在功能之外。
        XCTAssertEqual(LoginItemManager.map(.notFound), .notRegisteredYet)
        XCTAssertNotEqual(LoginItemManager.map(.notFound), .unsupported)
    }

    /// 只有真的不是 `.app` 包时才报「不可用」。
    func testNonBundleEnvironmentReportsUnsupported() async {
        let manager = LoginItemManager(isApplicationBundle: { false })
        let status = await manager.currentStatus()
        XCTAssertEqual(status, .unsupported)
    }

    func testInitializeOnlyReadsLoginItemStatusWithoutRegistering() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let loginItems = FakeLoginItemManager(status: .enabled)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            loginItemManager: loginItems,
            automaticallyInitialize: false
        )

        await state.initialize()

        XCTAssertEqual(state.loginItemStatus, .enabled)
        let reads = await loginItems.statusReadCount
        let requests = await loginItems.setRequests
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(requests.isEmpty)
    }

    func testUserCanEnableAndDisableLoginItem() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let loginItems = FakeLoginItemManager(status: .notRegistered)
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            loginItemManager: loginItems,
            automaticallyInitialize: false
        )

        await state.setLaunchAtLoginEnabled(true)
        XCTAssertEqual(state.loginItemStatus, .enabled)
        await state.setLaunchAtLoginEnabled(false)
        XCTAssertEqual(state.loginItemStatus, .notRegistered)
        let requests = await loginItems.setRequests
        XCTAssertEqual(requests, [true, false])
        XCTAssertNil(state.errorMessage)
    }

    func testRequiresApprovalOnlyOpensSettingsAndNeverRetriesRegistration() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let loginItems = FakeLoginItemManager(
            status: .notRegistered,
            enableResult: .requiresApproval
        )
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            loginItemManager: loginItems,
            automaticallyInitialize: false
        )

        await state.setLaunchAtLoginEnabled(true)
        await state.refreshLoginItemStatus()
        await state.openLoginItemSystemSettings()

        XCTAssertEqual(state.loginItemStatus, .requiresApproval)
        let requests = await loginItems.setRequests
        let opens = await loginItems.openSettingsCount
        XCTAssertEqual(requests, [true])
        XCTAssertEqual(opens, 1)
    }

    func testLoginItemRegistrationFailureKeepsActualStatusAndShowsReadableError() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let loginItems = FakeLoginItemManager(
            status: .notRegistered,
            setError: FakeLoginItemError.denied
        )
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            loginItemManager: loginItems,
            automaticallyInitialize: false
        )

        await state.setLaunchAtLoginEnabled(true)

        XCTAssertEqual(state.loginItemStatus, .notRegistered)
        XCTAssertTrue(state.errorMessage?.contains("开机自启") == true)
        let requests = await loginItems.setRequests
        XCTAssertEqual(requests, [true])
    }

    func testDefaultNotificationServiceRejectsNonApplicationTestHost() async {
        do {
            try await NotificationService().send(title: "test", body: "must not send")
            XCTFail("Expected notification host protection")
        } catch NotificationServiceError.unavailableHost {
            // Expected: XCTest must never access the real notification center.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testUnexpectedSystemCoreExitRestartsWithoutRewritingProxyAndStopDoesNotRestart() async throws {
        let notifications = FakeNotificationSender()
        let fixture = try await makeRunningFixture(notificationSender: notifications)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let startedPID = await fixture.core.currentPID
        let initialPID = try XCTUnwrap(startedPID)
        let initialNetworkCalls = await fixture.network.arguments

        XCTAssertEqual(Darwin.kill(initialPID, SIGKILL), 0)
        try await waitUntilAsync {
            guard let currentPID = await fixture.core.currentPID else { return false }
            return currentPID != initialPID && fixture.state.status == .on
        }

        let restartedNetworkCalls = await fixture.network.arguments
        let restartHealthCount = await fixture.health.callCount
        let restartNotificationCount = await notifications.count
        XCTAssertEqual(restartedNetworkCalls, initialNetworkCalls)
        XCTAssertEqual(restartHealthCount, 2)
        XCTAssertEqual(restartNotificationCount, 0)

        await fixture.state.stop()
        try await Task.sleep(for: .milliseconds(150))
        let stoppedPID = await fixture.core.currentPID
        let stoppedHealthCount = await fixture.health.callCount
        XCTAssertEqual(fixture.state.status, .off)
        XCTAssertNil(stoppedPID)
        XCTAssertEqual(stoppedHealthCount, 2)
    }

    /// 真实延迟测延迟走独立的测延迟内核：没开接管时不再把主内核拉起来（旧做法会让整页进入忙碌态），
    /// 测完让测延迟内核空闲后自停，App 退出时一并收掉。
    func testURLDelayTestUsesIsolatedKernelWithoutStartingMainCore() async throws {
        let tester = FakeURLDelayTester()
        let fixture = try await makeRunningFixture(urlDelayTester: tester)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.state.stop()
        XCTAssertEqual(fixture.state.speedTestMethod, .urlTest, "默认测真实延迟")

        await fixture.state.testAllDelays()
        await fixture.state.testDelay(fixture.state.nodes[0])

        let mainPID = await fixture.core.currentPID
        XCTAssertNil(mainPID, "测延迟不能拉起主内核")
        XCTAssertEqual(fixture.state.status, .off)
        XCTAssertEqual(fixture.state.delays[fixture.state.nodes[0].id], 120)
        let log = await tester.log
        XCTAssertEqual(log, ["prepare:1", "finish", "prepare:1", "finish"], "单测与全测都按全部节点准备，测完交回空闲自停")

        _ = await fixture.state.prepareForTermination()
        let afterQuit = await tester.log
        XCTAssertEqual(afterQuit.last, "shutdown")
    }

    /// 中转机场的几百个节点只有几个入口：同一台服务器同时最多测 2 个，否则被限流成假超时（iMac 10-30 实测）。
    func testURLDelayTestLimitsConcurrencyPerServer() async throws {
        let tester = FakeURLDelayTester(latency: .milliseconds(20))
        let fixture = try await makeRunningFixture(urlDelayTester: tester)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.state.stop()
        let template = fixture.state.nodes[0]
        fixture.state.nodes = (0..<30).map { index in
            var node = template
            node.id = UUID()
            node.name = "节点 \(index)"
            node.server = index < 20 ? "relay.example" : "other-\(index).example"
            return node
        }

        await fixture.state.testAllDelays()

        let peak = await tester.peakPerServer
        XCTAssertEqual(peak["relay.example"], AppState.urlTestPerServerConcurrency)
        XCTAssertEqual(fixture.state.delays.count, 30)
    }

    func testURLDelayTestReportsKernelStartFailure() async throws {
        let tester = FakeURLDelayTester(prepareError: DelayTestKernelError.startFailed("FATAL decode config"))
        let fixture = try await makeRunningFixture(urlDelayTester: tester)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.state.stop()

        await fixture.state.testAllDelays()

        XCTAssertTrue(fixture.state.errorMessage?.contains("测延迟内核没能启动") == true, fixture.state.errorMessage ?? "")
        XCTAssertTrue(fixture.state.delays.isEmpty)
        XCTAssertFalse(fixture.state.isTestingAllDelays)
    }

    func testSystemCrashRestartFailureRestoresProxyAndNotifies() async throws {
        let notifications = FakeNotificationSender()
        let fixture = try await makeRunningFixture(
            healthFailures: [2],
            notificationSender: notifications
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let startedPID = await fixture.core.currentPID
        let initialPID = try XCTUnwrap(startedPID)

        XCTAssertEqual(Darwin.kill(initialPID, SIGKILL), 0)
        try await waitUntilAsync {
            if case .failed = fixture.state.status { return await notifications.count == 1 }
            return false
        }

        let stoppedPID = await fixture.core.currentPID
        let notificationCount = await notifications.count
        XCTAssertNil(fixture.state.activeMode)
        XCTAssertNil(stoppedPID)
        XCTAssertEqual(notificationCount, 1)
        let networkCalls = await fixture.network.arguments
        XCTAssertTrue(networkCalls.contains(["-setwebproxystate", "Wi-Fi", "off"]))
    }

    func testTUNRestartsThreeTimesThenFourthCrashCleansUpAndNotifies() async throws {
        let monitor = FakeProcessExitMonitor()
        let notifications = FakeNotificationSender()
        let fixture = try await makeModeFixture(
            initialMode: .tun,
            processExitMonitor: monitor,
            notificationSender: notifications
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        for expectedStartCount in 2...4 {
            await monitor.fireCurrent()
            try await waitUntilAsync {
                await fixture.privileged.startedConfigs().count == expectedStartCount
                    && fixture.state.status == .on
            }
        }

        await monitor.fireCurrent()
        try await waitUntilAsync {
            if case .failed = fixture.state.status { return true }
            return false
        }

        let tunActive = await fixture.privileged.isActive()
        let startedConfigCount = await fixture.privileged.startedConfigs().count
        let notificationCount = await notifications.count
        XCTAssertNil(fixture.state.activeMode)
        XCTAssertFalse(tunActive)
        XCTAssertEqual(startedConfigCount, 4)
        XCTAssertEqual(notificationCount, 1)
    }

    // MARK: - 订阅规则集（RULE-SET）

    /// 只用 example 域名的订阅夹具：两份 rule-providers（classical 含进程条件、domain 通配）、
    /// GEOIP 与 MATCH，结构仿照真实机场订阅。
    private nonisolated static let ruleSetSubscriptionYAML = """
    proxies:
      - {name: rs-node, type: ss, server: 127.0.0.1, port: 9, cipher: aes-128-gcm, password: secret}
    proxy-groups:
      - {name: 节点选择, type: select, proxies: [rs-node, DIRECT]}
      - {name: AI, type: select, proxies: [节点选择, rs-node]}
      - {name: 全球直连, type: select, proxies: [DIRECT, 节点选择]}
      - {name: 漏网之鱼, type: select, proxies: [节点选择, DIRECT]}
    rule-providers:
      ai: {type: http, behavior: classical, format: yaml, url: "https://rules.example.com/ai.yaml", interval: 43200}
      direct: {type: http, behavior: domain, format: yaml, url: "https://rules.example.com/direct.yaml", interval: 43200}
    rules:
      - RULE-SET,ai,AI
      - RULE-SET,direct,全球直连
      - GEOIP,CN,全球直连
      - MATCH,漏网之鱼
    """

    private nonisolated static let ruleSetBodies = [
        "/ai.yaml": "payload:\n  - DOMAIN-SUFFIX,ai.example\n  - PROCESS-NAME,AIHelper\n",
        "/direct.yaml": "payload:\n  - '+.direct.example'\n"
    ]

    /// 改订阅链接：新链接下载成功才替换（同一个订阅 ID，节点换成新内容）；新链接不可用时什么都不动。
    /// 2026-11-12 用户反馈：链接变了只能新增一份配置。
    func testUpdateSubscriptionURLReplacesOnlyAfterNewLinkWorks() async throws {
        let yaml: [String: String] = [
            "/old.yaml": "proxies:\n  - {name: old-node, type: ss, server: old.example.com, port: 443, cipher: aes-128-gcm, password: a}\n",
            "/new.yaml": "proxies:\n  - {name: new-node, type: ss, server: new.example.com, port: 443, cipher: aes-128-gcm, password: b}\n"
        ]
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            subscriptionLoader: { url in
                guard let body = yaml[url.path] else { return HTTPDownload(data: Data(), statusCode: 500) }
                return HTTPDownload(data: Data(body.utf8), statusCode: 200)
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let state = fixture.state
        await state.importSubscription(url: URL(string: "https://sub.example.com/old.yaml")!, name: "机场")
        let id = try XCTUnwrap(state.subscriptions.first?.id)
        XCTAssertEqual(state.nodes.filter { $0.sourceID == id }.map(\.name), ["old-node"])

        // 新链接可用：链接、节点一起换，订阅 ID 与名称不变，并已写盘。
        await state.updateSubscriptionURL(id: id, to: URL(string: "https://sub.example.com/new.yaml")!)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.subscriptions.count, 1)
        XCTAssertEqual(state.subscriptions.first?.id, id)
        XCTAssertEqual(state.subscriptions.first?.name, "机场")
        XCTAssertEqual(state.subscriptions.first?.url.path, "/new.yaml")
        XCTAssertEqual(state.nodes.filter { $0.sourceID == id }.map(\.name), ["new-node"])
        let saved = try String(contentsOf: fixture.root.appending(path: "subscriptions.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains("new.yaml"), "新链接要写盘")
        XCTAssertFalse(saved.contains("old.yaml"))

        // 新链接不可用（服务会退回旧缓存）：链接与节点保持原样，报错说明未修改。
        await state.updateSubscriptionURL(id: id, to: URL(string: "https://sub.example.com/broken.yaml")!)
        XCTAssertEqual(state.subscriptions.first?.url.path, "/new.yaml")
        XCTAssertEqual(state.nodes.filter { $0.sourceID == id }.map(\.name), ["new-node"])
        XCTAssertTrue(state.errorMessage?.contains("未修改") == true, state.errorMessage ?? "无报错")

        // 不是 http / https 的链接直接拒绝，不发请求。
        await state.updateSubscriptionURL(id: id, to: URL(string: "ftp://sub.example.com/x.yaml")!)
        XCTAssertEqual(state.subscriptions.first?.url.path, "/new.yaml")
        XCTAssertNotNil(state.errorMessage)
    }

    /// 关掉代理后设置页「内核」要显示内置内核版本，不能回到「—」（2026-11-12 用户截图）。
    func testCoreVersionFallsBackToBundledVersionAfterStop() async throws {
        let fixture = try await makeModeFixture(initialMode: .systemProxy)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let state = fixture.state
        await state.loadBundledCoreVersionIfNeeded()
        let bundled = state.coreVersion
        XCTAssertNotEqual(bundled, "—", "测试内核应能读出版本")
        XCTAssertFalse(bundled.hasPrefix("sing-box"), "只存版本号：\(bundled)")
        await state.stop()
        XCTAssertEqual(state.coreVersion, bundled, "关代理后回落到内置内核版本")
        XCTAssertEqual(AppState.normalizedCoreVersion("sing-box 1.14.4-xhttp"), "1.14.4-xhttp")
    }

    private func ruleSetFixture(
        initialMode: ProxyMode, server: RuleSetFakeServer, subscriptionOnline: OnlineSwitch? = nil
    ) async throws -> (fixture: ModeFixture, sourceID: UUID) {
        let binary = singBoxURL
        let fixture = try await makeModeFixture(
            initialMode: initialMode,
            subscriptionLoader: { _ in
                if let subscriptionOnline, !subscriptionOnline.isOn { throw URLError(.notConnectedToInternet) }
                return HTTPDownload(data: Data(Self.ruleSetSubscriptionYAML.utf8), statusCode: 200)
            },
            subscriptionRuleSetService: { storage in
                SubscriptionRuleSetService(
                    storage: storage,
                    downloader: { url, _ in try await server.download(url) },
                    compiler: SubscriptionRuleSetService.coreCompiler(binaryURL: binary)
                )
            }
        )
        await fixture.state.importSubscription(url: URL(string: "https://example.com/rs.yaml")!, name: "rs")
        return (fixture, try XCTUnwrap(fixture.state.subscriptions.first?.id))
    }

    private func waitLonger(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("等待超时", file: file, line: line)
    }

    /// 核心体验：规则集还没下载时，配置里是同路径的空占位，内核照常启动；下载完成后原地替换，
    /// **不重启内核**。MATCH 成为兜底出口。
    func testSubscriptionRuleSetsStartAsPlaceholdersAndLoadWithoutRestart() async throws {
        let server = RuleSetFakeServer(bodies: Self.ruleSetBodies)
        server.hold()
        let (fixture, sourceID) = try await ruleSetFixture(initialMode: .tun, server: server)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertEqual(fixture.state.discoveredRuleProviders[sourceID]?.map(\.name), ["ai", "direct"])
        XCTAssertEqual(fixture.state.discoveredMatchTargets[sourceID], "漏网之鱼")

        await fixture.state.setActiveConfig(sourceID)
        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertTrue(fixture.state.isDownloadingActiveRuleSets)
        let configs = await fixture.privileged.startedConfigs()
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(configs.last)) as? [String: Any])
        let route = try XCTUnwrap(config["route"] as? [String: Any])
        XCTAssertEqual(route["final"] as? String, "漏网之鱼", "订阅的 MATCH 是兜底出口")
        let declared = try XCTUnwrap(route["rule_set"] as? [[String: Any]])
        var paths: [String: String] = [:]
        for definition in declared {
            if let tag = definition["tag"] as? String, let path = definition["path"] as? String { paths[tag] = path }
        }
        for tag in ["sub-ai", "sub-ai:dns", "sub-direct", "sub-direct:dns"] {
            XCTAssertNotNil(paths[tag], "\(tag) 要写进配置（未下载时是占位）")
        }
        let aiFile = URL(fileURLWithPath: try XCTUnwrap(paths["sub-ai"]))
        let placeholder = try Data(contentsOf: aiFile)
        XCTAssertLessThan(placeholder.count, 64, "还没下载时是空规则集占位")

        server.release()
        try await waitLonger { fixture.state.activeSubscriptionRuleSets.count == 2 }
        XCTAssertFalse(fixture.state.isDownloadingActiveRuleSets)
        XCTAssertEqual(fixture.state.activeSubscriptionRuleSets["ai"]?.entryCount, 2)
        let after = await fixture.privileged.startedConfigs()
        XCTAssertEqual(after.count, configs.count, "下载完成不重启内核：内核自己重载被原子替换的文件")
        XCTAssertGreaterThan(try Data(contentsOf: aiFile).count, placeholder.count, "占位已被原地替换为正式内容")
        await fixture.state.stop()
    }

    /// 命中测试按已下载的规则集内容判定（含单独成条的进程条件），没命中的走 MATCH。
    func testRouteTestJudgesDownloadedRuleSetsAndMatchTarget() async throws {
        let server = RuleSetFakeServer(bodies: Self.ruleSetBodies)
        let (fixture, sourceID) = try await ruleSetFixture(initialMode: .systemProxy, server: server)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await waitLonger { fixture.state.subscriptionRuleSetCache[sourceID]?.count == 2 }
        await fixture.state.setActiveConfig(sourceID)

        let ai = await fixture.state.testRoute(domain: "chat.ai.example", ip: nil, processName: nil)
        XCTAssertEqual(ai.source, .subscription)
        XCTAssertEqual(ai.target, "AI")
        XCTAssertTrue(ai.matchedValue.contains("规则集 ai"), ai.matchedValue)
        let process = await fixture.state.testRoute(domain: nil, ip: nil, processName: "AIHelper")
        XCTAssertEqual(process.target, "AI")
        let direct = await fixture.state.testRoute(domain: "www.direct.example", ip: nil, processName: nil)
        XCTAssertEqual(direct.target, "全球直连")
        let other = await fixture.state.testRoute(domain: "unlisted.example.org", ip: nil, processName: nil)
        XCTAssertEqual(other.source, .final)
        XCTAssertEqual(other.target, "漏网之鱼")
        XCTAssertEqual(other.matchedValue, "MATCH")
        await fixture.state.stop()
    }

    /// 删除订阅时它的规则集目录一并清掉；重启后已下载的规则集从磁盘读回、不再联网。
    func testRuleSetsSurviveRelaunchAndAreRemovedWithSubscription() async throws {
        let server = RuleSetFakeServer(bodies: Self.ruleSetBodies)
        let (fixture, sourceID) = try await ruleSetFixture(initialMode: .systemProxy, server: server)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await waitLonger { fixture.state.subscriptionRuleSetCache[sourceID]?.count == 2 }
        await fixture.state.setActiveConfig(sourceID)
        await fixture.state.stop()
        let requestsBeforeRelaunch = server.requestCount

        let storage = Storage(rootDirectory: fixture.root)
        let binary = singBoxURL
        let reloaded = AppState(
            storage: storage,
            subscriptionRuleSetService: SubscriptionRuleSetService(
                storage: storage,
                downloader: { url, _ in try await server.download(url) },
                compiler: SubscriptionRuleSetService.coreCompiler(binaryURL: binary)
            ),
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: FakePrivilegedLauncher(root: fixture.root),
            automaticallyInitialize: false
        )
        await reloaded.initialize()
        XCTAssertEqual(reloaded.activeConfigID, sourceID)
        XCTAssertEqual(reloaded.discoveredRuleProviders[sourceID]?.map(\.name), ["ai", "direct"])
        XCTAssertEqual(reloaded.activeMatchTarget, "漏网之鱼")
        XCTAssertEqual(reloaded.activeSubscriptionRuleSets.count, 2)
        XCTAssertFalse(reloaded.isDownloadingActiveRuleSets)
        XCTAssertEqual(server.requestCount, requestsBeforeRelaunch, "有缓存的启动不联网")

        let directory = fixture.root.appending(path: "rule-sets/subscription/\(sourceID.uuidString.lowercased())")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        await reloaded.removeSubscription(id: sourceID)
        XCTAssertNil(reloaded.discoveredRuleProviders[sourceID])
        XCTAssertNil(reloaded.subscriptionRuleSetCache[sourceID])
        try await waitLonger { !FileManager.default.fileExists(atPath: directory.path) }
    }

    /// 下载失败：没有缓存的保持空占位并告警，内核照常运行；之后恢复了，手动更新即可补上。
    /// 导入时的预下载属于还没生效的配置，失败不报（用不上）；切过去后补下仍失败才报。
    func testFailedRuleSetDownloadWarnsAndRecoversOnManualUpdate() async throws {
        let server = RuleSetFakeServer(bodies: Self.ruleSetBodies)
        server.fail("/ai.yaml")
        let (fixture, sourceID) = try await ruleSetFixture(initialMode: .systemProxy, server: server)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await waitLonger { fixture.state.subscriptionRuleSetCache[sourceID]?.count == 1 }
        XCTAssertFalse(fixture.state.warnings.contains { $0.contains("规则集「ai」") }, "没生效的配置不报：\(fixture.state.warnings)")
        await fixture.state.setActiveConfig(sourceID)
        XCTAssertEqual(fixture.state.status, .on, "缺一份规则集不该拖垮启动")
        try await waitLonger { fixture.state.warnings.contains { $0.contains("规则集「ai」") } }

        server.recover("/ai.yaml")
        await fixture.state.updateSubscriptionRuleSetsNow()
        XCTAssertEqual(fixture.state.activeSubscriptionRuleSets.count, 2)
        XCTAssertNil(fixture.state.errorMessage)
        await fixture.state.stop()
    }

    /// 订阅本身没刷下来（离线）时不连带下规则集——那只会多出一串同样原因的失败；
    /// 后来订阅与规则集都恢复了，两类旧的失败告警自动清掉，不留在日志里误导人。
    func testSubscriptionFallbackSkipsRuleSetsAndRecoveryClearsWarnings() async throws {
        let server = RuleSetFakeServer(bodies: Self.ruleSetBodies)
        server.fail("/ai.yaml")
        server.fail("/direct.yaml")
        let online = OnlineSwitch()
        let (fixture, sourceID) = try await ruleSetFixture(
            initialMode: .systemProxy, server: server, subscriptionOnline: online
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await waitLonger { server.requestCount == 2 && !fixture.state.ruleSetDownloadingSources.contains(sourceID) }
        // 规则集只为生效中的配置下载、报错；切过去后补下仍失败才报。
        await fixture.state.setActiveConfig(sourceID)
        try await waitLonger { fixture.state.warnings.contains { $0.hasPrefix("订阅「rs」：") } }
        // 等切换带起的补下全部结束、请求数稳定下来。
        var settled = server.requestCount
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if !fixture.state.ruleSetDownloadingSources.contains(sourceID), server.requestCount == settled { break }
            settled = server.requestCount
        }
        XCTAssertEqual(
            fixture.state.warnings.filter { $0.hasPrefix("订阅「rs」：") }.count, 1,
            "同一原因的规则集失败合成一条：\(fixture.state.warnings)"
        )

        online.isOn = false
        let reloadsBefore = fixture.state.runtimeEvents.filter { $0.title == "当前配置已应用" }.count
        await fixture.state.refreshSubscription(id: sourceID)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.requestCount, settled, "订阅退回缓存时不该连带去下规则集")
        XCTAssertEqual(
            fixture.state.runtimeEvents.filter { $0.title == "当前配置已应用" }.count, reloadsBefore,
            "内容没变（只是策略组又发了新 ID）不该重载内核、断开全部连接"
        )
        XCTAssertTrue(fixture.state.warnings.contains { $0.hasPrefix("订阅「rs」更新失败，继续使用缓存") })

        online.isOn = true
        server.recover("/ai.yaml")
        server.recover("/direct.yaml")
        await fixture.state.refreshSubscription(id: sourceID)
        try await waitLonger { fixture.state.subscriptionRuleSetCache[sourceID]?.count == 2 }
        XCTAssertFalse(
            fixture.state.warnings.contains { $0.hasPrefix("订阅「rs」") },
            "恢复后两类旧失败告警都要清掉：\(fixture.state.warnings)"
        )
        await fixture.state.stop()
    }

    /// 没在用的订阅刷新时不下载它的规则集，也不报规则集失败。真机 2026-10-06：没在用的「空山」订阅
    /// 每次刷新都去下 4 份规则集、经节点下载失败、报 4 条警告——那些规则集根本用不上。
    func testRefreshingInactiveSubscriptionSkipsItsRuleSets() async throws {
        let server = RuleSetFakeServer(bodies: Self.ruleSetBodies)
        server.fail("/ai.yaml")
        server.fail("/direct.yaml")
        let (fixture, sourceID) = try await ruleSetFixture(initialMode: .systemProxy, server: server)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await waitLonger { server.requestCount == 2 && !fixture.state.ruleSetDownloadingSources.contains(sourceID) }
        XCTAssertNotEqual(fixture.state.activeConfigID, sourceID, "夹具里它不是生效配置")

        await fixture.state.refreshSubscription(id: sourceID)
        await fixture.state.refreshSubscriptions()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.requestCount, 2, "没在用的订阅刷新时不下规则集")
        XCTAssertFalse(fixture.state.warnings.contains { $0.hasPrefix("订阅「rs」：") }, "\(fixture.state.warnings)")
    }

    /// 定时更新触发时没网（睡眠中的暗唤醒、刚醒 Wi-Fi 未连上）：不去撞离线失败、不告警、
    /// 不发通知，5 分钟后再看（2026-09-19 真机：一夜攒下订阅离线失败与「通知未发送」）。
    func testScheduledRefreshWaitsQuietlyWhileOffline() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let now = Date(timeIntervalSince1970: 20_000)
        let scheduler = SubscriptionUpdateScheduler(
            now: { now },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        let notifications = FakeNotificationSender()
        let loads = LoadCounter()
        let updatedYAML = Self.updatedSubscriptionYAML
        let source = SubscriptionSource(
            name: "airport",
            url: URL(string: "https://example.com/sub.yaml")!,
            lastUpdatedAt: now.addingTimeInterval(-7_200)
        )
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                await loads.increment()
                return HTTPDownload(data: Data(updatedYAML.utf8), statusCode: 200)
            },
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            subscriptionUpdateScheduler: scheduler,
            notificationSender: notifications,
            networkAvailability: { false },
            now: { now },
            automaticallyInitialize: false
        )
        state.subscriptions = [source]

        await state.setSubscriptionUpdateSettings(SubscriptionUpdateSettings(enabled: true, intervalHours: 1))
        try await waitUntil { state.nextSubscriptionUpdateAt == now.addingTimeInterval(5 * 60) }
        let loadCount = await loads.count
        let notificationCount = await notifications.count
        XCTAssertEqual(loadCount, 0, "没网时不该发起订阅下载")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertTrue(state.warnings.isEmpty, "\(state.warnings)")
        await scheduler.cancel()
    }

    /// 局域网共享只用设置里的端口；被占用时**不悄悄换端口**（别的设备存的就是它），
    /// 而是停下并说明原因；换一个端口后恢复。
    func testLANSharingUsesConfiguredPortAndReportsConflictInsteadOfSwitching() async throws {
        let fixture = try await makeRunningFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.relay.setLANStartError(LocalTCPRelayError.portInUse(7890))
        await fixture.state.applyLANSharing(LANSharingSettings(enabled: true, port: 7890, allowedCIDRs: []))
        XCTAssertNil(fixture.state.lanSharingBoundPort)
        XCTAssertEqual(fixture.state.lanSharingFailure?.contains("端口 7890 已被其他程序占用"), true)
        XCTAssertFalse(fixture.state.warnings.contains { $0.contains("已改用") })

        fixture.relay.setLANStartError(nil)
        await fixture.state.applyLANSharing(LANSharingSettings(enabled: true, port: 7891, allowedCIDRs: []))
        XCTAssertEqual(fixture.state.lanSharingBoundPort, 7891)
        XCTAssertNil(fixture.state.lanSharingFailure)
        XCTAssertEqual(fixture.relay.lanPortsRequested, [7890, 7891])
        await fixture.state.stop()
    }

    private static let updatedSubscriptionYAML = """
    proxies:
      - {name: updated, type: ss, server: 2.2.2.2, port: 443, cipher: aes-128-gcm, password: updated}
    """

    private static let cachedSubscriptionYAML = """
    proxies:
      - {name: cached, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: cached}
    """

    /// TUN 生命周期允许出现的 networksetup 命令：系统 DNS 接管三件套。
    /// 任何系统代理命令（-setwebproxy 等）出现在纯 TUN 流程里都是违规。
    private static func isDNSTakeoverCommand(_ arguments: [String]) -> Bool {
        ["-listallnetworkservices", "-getdnsservers", "-setdnsservers"].contains(arguments.first)
    }

    private func makeRunningFixture(
        failOnceFor: [String]? = nil,
        healthFailures: Set<Int> = [],
        processExitMonitor: (any ProcessExitMonitoring)? = nil,
        notificationSender: (any NotificationSending)? = nil,
        lanResolverProbe: AppState.LANResolverProbing? = nil,
        sshProxyTargets: [SSHProxyTarget] = [],
        sshProxyConfigManager: (any SSHProxyConfigManaging)? = nil,
        urlDelayTester: (any URLDelayTesting)? = nil
    ) async throws -> RunningFixture {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = Storage(rootDirectory: root)
        let ruleSetData = try await compiledRuleSet(in: root)
        let network = AppNetworkSetupRecorder(
            recoveryURL: root.appending(path: "proxy-recovery.json"),
            failOnceFor: failOnceFor
        )
        let runtime = try runtimeParameters()
        var relayPort = try RuntimeSecrets.availableHighPort()
        while relayPort == runtime.mixedPort { relayPort = try RuntimeSecrets.availableHighPort() }
        let core = SingBoxProcess(binaryURL: singBoxURL)
        let health = HealthGate(failures: healthFailures)
        let relay = FakeLocalTCPRelay(port: relayPort)
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in
                HTTPDownload(data: Data(), statusCode: 500)
            },
            ruleSetService: RuleSetService(
                storage: storage,
                binaryURL: singBoxURL,
                loader: { _ in HTTPDownload(data: ruleSetData, statusCode: 200) }
            ),
            systemProxyManager: SystemProxyManager(storage: storage, runner: network.run(arguments:timeout:)),
            systemDNSManager: SystemDNSManager(storage: storage, runner: network.run(arguments:timeout:)),
            singBoxProcess: core,
            processExitMonitor: processExitMonitor,
            notificationSender: notificationSender,
            proxyRelay: relay,
            sshProxyConfigManager: sshProxyConfigManager,
            runtimeFactory: { _ in runtime },
            healthVerifier: health.verify(client:),
            urlDelayTester: urlDelayTester,
            lanResolverProbe: lanResolverProbe,
            automaticallyInitialize: false
        )
        state.nodes = [ProxyNode(
            name: "local-test",
            protocolType: .shadowsocks,
            server: "127.0.0.1",
            port: 9,
            password: "secret",
            method: "aes-128-gcm"
        )]
        state.selectedNodeID = state.nodes[0].id
        state.activeConfigID = AppState.localConfigID
        state.routingSettings.sshProxyTargets = sshProxyTargets
        await state.startSystemProxy()
        return RunningFixture(
            root: root,
            state: state,
            core: core,
            network: network,
            health: health,
            runtime: runtime,
            relayPort: relayPort,
            relay: relay
        )
    }

    /// 连接页和仪表盘订阅的是同一个 `/connections` 端点。两条流各跑一遍 JSON 解析，
    /// 就是把 120~160 条连接的 payload 每秒解析两次——真机 2026-09-04 连接页开着时
    /// CPU 均值 3~7.7%、主线程只占 48%，另一半正是这份重复解析。
    /// 连接页开着时必须只有**一条** `/connections` 订阅，且总量由它兼供。
    func testConnectionsPageServesTotalsFromASingleConnectionsSubscription() async throws {
        let streams = ConnectionsFeedFixture()
        let fixture = try await makeModeFixture(
            initialMode: .systemProxy,
            clashClientFactory: { controller, secret in
                ClashAPIClient(controller: controller, secret: secret, streamFactory: streams.stream(for:))
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // 先开连接页，再开仪表盘：仪表盘不得另开一条 /connections。
        fixture.state.startConnectionsMonitoring()
        try await waitUntil { fixture.state.connections.count == 2 }
        fixture.state.startDashboardMonitoring()
        try await waitUntil { fixture.state.sessionTotal > 0 }

        XCTAssertEqual(
            streams.requestCount(path: "/connections"), 1,
            "连接页开着时同一份 payload 不许被两条流各解析一遍"
        )
        XCTAssertEqual(fixture.state.sessionTotal, 3_000, "总量必须由连接页那条流兼供")
        XCTAssertEqual(fixture.state.activeConnectionCount, 2)

        // 页面关掉后，总量的供给要交还给仪表盘那条订阅，否则会话累计流量就没人喂了。
        fixture.state.stopConnectionsMonitoring()
        try await waitUntil { streams.requestCount(path: "/connections") == 2 }
        fixture.state.stopDashboardMonitoring()
    }

    private func makeModeFixture(
        initialMode: ProxyMode,
        tunStartError: Error? = nil,
        tunStopError: Error? = nil,
        tunStartFailureCalls: Set<Int> = [],
        clashClientFactory: AppState.ClashClientFactory? = nil,
        processExitMonitor: (any ProcessExitMonitoring)? = nil,
        notificationSender: (any NotificationSending)? = nil,
        lanResolverProbe: AppState.LANResolverProbing? = nil,
        sshProxyTargets: [SSHProxyTarget] = [],
        sshProxyConfigManager: (any SSHProxyConfigManaging)? = nil,
        subscriptionLoader: @escaping SubscriptionService.Loader = { _ in
            HTTPDownload(data: Data(), statusCode: 500)
        },
        subscriptionRuleSetService: ((Storage) -> SubscriptionRuleSetService)? = nil
    ) async throws -> ModeFixture {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = Storage(rootDirectory: root)
        let ruleSetData = try await compiledRuleSet(in: root)
        let events = TakeoverEvents()
        let markerURL = root.appending(path: "fake-tun-active")
        let proxyRecoveryURL = root.appending(path: "proxy-recovery.json")
        let network = AppNetworkSetupRecorder(
            recoveryURL: proxyRecoveryURL,
            tunMarkerURL: markerURL,
            takeoverEvents: events
        )
        let runtime = try runtimeParameters()
        var relayPort = try RuntimeSecrets.availableHighPort()
        while relayPort == runtime.mixedPort { relayPort = try RuntimeSecrets.availableHighPort() }
        let core = SingBoxProcess(binaryURL: try safeCoreExecutable(in: root))
        let privileged = FakePrivilegedLauncher(
            root: root,
            markerURL: markerURL,
            proxyRecoveryURL: proxyRecoveryURL,
            events: events,
            startError: tunStartError,
            stopError: tunStopError,
            startFailureCalls: tunStartFailureCalls
        )
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage, loader: subscriptionLoader),
            ruleSetService: RuleSetService(
                storage: storage,
                binaryURL: singBoxURL,
                loader: { _ in HTTPDownload(data: ruleSetData, statusCode: 200) }
            ),
            subscriptionRuleSetService: subscriptionRuleSetService?(storage),
            systemProxyManager: SystemProxyManager(storage: storage, runner: network.run(arguments:timeout:)),
            systemDNSManager: SystemDNSManager(storage: storage, runner: network.run(arguments:timeout:)),
            singBoxProcess: core,
            processExitMonitor: processExitMonitor,
            notificationSender: notificationSender,
            privilegedLauncher: privileged,
            proxyRelay: FakeLocalTCPRelay(port: relayPort),
            sshProxyConfigManager: sshProxyConfigManager,
            runtimeFactory: { _ in runtime },
            healthVerifier: { _ in },
            clashClientFactory: clashClientFactory,
            lanResolverProbe: lanResolverProbe,
            automaticallyInitialize: false
        )
        state.nodes = [ProxyNode(
            name: "mode-test",
            protocolType: .shadowsocks,
            server: "127.0.0.1",
            port: 9,
            password: "secret",
            method: "aes-128-gcm"
        )]
        state.selectedNodeID = state.nodes[0].id
        state.activeConfigID = AppState.localConfigID
        state.routingSettings.sshProxyTargets = sshProxyTargets
        if initialMode != .systemProxy {
            await state.switchMode(to: initialMode)
        }
        await state.startSystemProxy()
        XCTAssertEqual(state.status, .on)
        return ModeFixture(
            root: root,
            state: state,
            core: core,
            privileged: privileged,
            network: network,
            events: events,
            proxyRecoveryURL: proxyRecoveryURL
        )
    }

    /// 内核起来就报致命错误退出时，报错要带上内核自己的那一行，不能只说「控制接口未就绪」。
    /// 2026-11-12 别人的 MacBook Air 上就是这样：截图只有「Could not connect to the server.」，
    /// 要回了内核日志才看到 too many open files。
    func testStartFailureNamesKernelFatalError() async throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let ruleSetData = try await compiledRuleSet(in: root)
        let network = AppNetworkSetupRecorder(recoveryURL: root.appending(path: "proxy-recovery.json"))
        let runtime = try runtimeParameters()
        var relayPort = try RuntimeSecrets.availableHighPort()
        while relayPort == runtime.mixedPort { relayPort = try RuntimeSecrets.availableHighPort() }
        let store = KernelLogStore(directory: root.appending(path: "logs"))
        let fatal = "FATAL[0000] start service: start inbound: start inbound/mixed[mixed-in]: "
            + "listen tcp 127.0.0.1:\(runtime.mixedPort): socket: too many open files"
        let core = SingBoxProcess(binaryURL: try fatalCoreExecutable(in: root, line: fatal), logStore: store)
        let state = AppState(
            storage: storage,
            subscriptionService: SubscriptionService(storage: storage) { _ in HTTPDownload(data: Data(), statusCode: 500) },
            ruleSetService: RuleSetService(
                storage: storage, binaryURL: singBoxURL,
                loader: { _ in HTTPDownload(data: ruleSetData, statusCode: 200) }
            ),
            systemProxyManager: SystemProxyManager(storage: storage, runner: network.run(arguments:timeout:)),
            systemDNSManager: SystemDNSManager(storage: storage, runner: network.run(arguments:timeout:)),
            singBoxProcess: core,
            kernelLogStore: store,
            proxyRelay: FakeLocalTCPRelay(port: relayPort),
            runtimeFactory: { _ in runtime },
            automaticallyInitialize: false
        )
        state.nodes = [ProxyNode(name: "fatal-test", protocolType: .shadowsocks, server: "127.0.0.1", port: 9,
                                 password: "secret", method: "aes-128-gcm")]
        state.selectedNodeID = state.nodes[0].id
        state.activeConfigID = AppState.localConfigID
        await state.startSystemProxy()

        XCTAssertNotEqual(state.status, .on)
        let message = try XCTUnwrap(state.errorMessage)
        XCTAssertTrue(message.contains("控制接口未就绪"), message)
        XCTAssertTrue(message.contains("内核报错：start service: start inbound"), message)
        XCTAssertTrue(message.contains("too many open files"), message)
        XCTAssertFalse(message.contains("FATAL["), "前缀要去掉：\(message)")
    }

    /// 配置校验通过、一运行就在 stderr 报一行致命错误并退出的假内核。
    private func fatalCoreExecutable(in root: URL, line: String) throws -> URL {
        let url = root.appending(path: "fatal-test-core")
        let script = """
        #!/bin/sh
        trap 'exit 0' INT TERM
        /bin/cat >/dev/null
        if [ "$1" = "check" ]; then exit 0; fi
        if [ "$1" = "run" ]; then echo '\(line)' >&2; exit 1; fi
        exit 64
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: url.path)
        return url
    }

    private func safeCoreExecutable(in root: URL) throws -> URL {
        let url = root.appending(path: "safe-test-core")
        let script = """
        #!/bin/sh
        # 停内核时 SIGINT 可能落在 sh 还在等 cat 读完配置的那一刻：sh 等子进程正常退出后会忽略这次
        # SIGINT 继续 exec tail，而 tail 换了可执行路径，SingBoxProcess 的 SIGTERM / SIGKILL 兜底按路径核对
        # 不会补杀，测试就永远卡在 waitUntilExit（2026-11-09 在 M5 上复现，快机器才容易撞上）。显式 trap 立刻退出。
        trap 'exit 0' INT TERM
        if [ "$1" = "check" ]; then
          /bin/cat >/dev/null
          exit 0
        fi
        if [ "$1" = "run" ]; then
          /bin/cat >/dev/null
          exec /usr/bin/tail -f /dev/null
        fi
        exit 64
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: url.path
        )
        return url
    }

    private func clashRuntime(from config: Data) throws -> (controller: String, secret: String) {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: config) as? [String: Any])
        let experimental = try XCTUnwrap(root["experimental"] as? [String: Any])
        let clash = try XCTUnwrap(experimental["clash_api"] as? [String: Any])
        return (
            try XCTUnwrap(clash["external_controller"] as? String),
            try XCTUnwrap(clash["secret"] as? String)
        )
    }

    private func tunRouteExclusions(from config: Data) throws -> [String] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: config) as? [String: Any])
        let inbound = try XCTUnwrap((root["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(inbound["type"] as? String, "tun")
        return try XCTUnwrap(inbound["route_exclude_address"] as? [String])
    }

    private func tunStrictRoute(from config: Data) throws -> Bool {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: config) as? [String: Any])
        let inbound = try XCTUnwrap((root["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(inbound["type"] as? String, "tun")
        return try XCTUnwrap(inbound["strict_route"] as? Bool)
    }

    private var customDNSSettings: DNSSettings {
        DNSSettings(
            domesticDNS: "https://1.1.1.1/domestic-query",
            remoteDoH: "https://9.9.9.9/remote-query"
        )
    }

    private func dnsURLs(from config: Data) throws -> DNSSettings {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: config) as? [String: Any])
        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        let domestic = try XCTUnwrap(servers.first { $0["tag"] as? String == "dns-cn" })
        let remote = try XCTUnwrap(servers.first { $0["tag"] as? String == "dns-remote" })

        func url(from server: [String: Any]) throws -> String {
            let host = try XCTUnwrap(server["server"] as? String)
            let path = try XCTUnwrap(server["path"] as? String)
            let port = server["server_port"] as? Int
            return "https://\(host)\(port.map { ":\($0)" } ?? "")\(path)"
        }
        return try DNSSettings(domesticDNS: url(from: domestic), remoteDoH: url(from: remote))
    }

    /// 系统代理公开 relay 端口必须跨启动稳定；sing-box mixed 后端不能复用这个公开端口。
    func testMixedPortPersistsAndIsFedBackOnNextLaunch() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()

        let runtime = try runtimeParameters()
        var relayPort = try RuntimeSecrets.availableHighPort()
        while relayPort == runtime.mixedPort { relayPort = try RuntimeSecrets.availableHighPort() }
        let runtimeRecorder = PreferredPortRecorder()
        let relayRecorder = PreferredPortRecorder()
        let privileged = FakePrivilegedLauncher(root: root)

        func makeState() -> AppState {
            AppState(
                storage: storage,
                systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                    ProcessResult(exitCode: 0, stdout: "", stderr: "")
                },
                // 内核起不来无所谓：runtimeFactory 在配置校验之前就被调用过了。
                singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
                privilegedLauncher: privileged,
                proxyRelay: FakeLocalTCPRelay(port: relayPort, preferredRecorder: relayRecorder),
                runtimeFactory: { preferred in
                    runtimeRecorder.record(preferred)
                    return runtime
                },
                automaticallyInitialize: false
            )
        }

        func prepare(_ state: AppState) {
            state.nodes = [ProxyNode(
                name: "local-test",
                protocolType: .shadowsocks,
                server: "127.0.0.1",
                port: 9,
                password: "placeholder",
                method: "aes-128-gcm"
            )]
            state.selectedNodeID = state.nodes[0].id
            state.activeConfigID = AppState.localConfigID
        }

        let first = makeState()
        await first.initialize()
        prepare(first)
        await first.startSystemProxy()

        XCTAssertEqual(relayRecorder.values, [nil])
        XCTAssertEqual(runtimeRecorder.values, [nil])

        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "settings.json")))
                as? [String: Any]
        )
        XCTAssertNil(persisted["mixedPort"])
        XCTAssertEqual(persisted["proxyRelayPort"] as? Int, Int(relayPort))

        let second = makeState()
        await second.initialize()
        prepare(second)
        await second.startSystemProxy()

        XCTAssertEqual(relayRecorder.values, [nil, relayPort])
        XCTAssertEqual(runtimeRecorder.values, [nil, nil])
    }

    /// 端口真的换掉时必须说一声。换端口意味着系统代理设置也跟着变，缓存了旧端口的客户端
    /// 会重连一次——不给提示，用户只看到"某个 App 又开始转圈"，完全无从判断原因。
    /// 首次分配（原本就没有历史端口）不算"换"，不该冒出这条提示。
    func testWarnsWhenPreferredMixedPortHasToChange() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()

        let runtime = try runtimeParameters()
        var firstPort = try RuntimeSecrets.availableHighPort()
        while firstPort == runtime.mixedPort { firstPort = try RuntimeSecrets.availableHighPort() }
        var secondPort = try RuntimeSecrets.availableHighPort()
        while secondPort == firstPort || secondPort == runtime.mixedPort {
            secondPort = try RuntimeSecrets.availableHighPort()
        }
        let relayHandout = RelayPortHandout(values: [firstPort, secondPort])
        let privileged = FakePrivilegedLauncher(root: root)

        func makeState() -> AppState {
            AppState(
                storage: storage,
                systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                    ProcessResult(exitCode: 0, stdout: "", stderr: "")
                },
                singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
                privilegedLauncher: privileged,
                proxyRelay: FakeLocalTCPRelay(port: relayHandout.next()),
                runtimeFactory: { _ in runtime },
                automaticallyInitialize: false
            )
        }

        func prepare(_ state: AppState) {
            state.nodes = [ProxyNode(
                name: "local-test",
                protocolType: .shadowsocks,
                server: "127.0.0.1",
                port: 9,
                password: "placeholder",
                method: "aes-128-gcm"
            )]
            state.selectedNodeID = state.nodes[0].id
            state.activeConfigID = AppState.localConfigID
        }

        let initial = makeState()
        await initial.initialize()
        prepare(initial)
        await initial.startSystemProxy()
        XCTAssertFalse(
            initial.warnings.contains { $0.contains("被占用") },
            "首次分配端口不算「换端口」，不该提示"
        )

        let relaunched = makeState()
        await relaunched.initialize()
        prepare(relaunched)
        await relaunched.startSystemProxy()

        let notice = try XCTUnwrap(
            relaunched.warnings.first { $0.contains("被占用") },
            "端口被迫改变时必须给出可诊断的提示"
        )
        XCTAssertTrue(notice.contains("\(firstPort)"))
        XCTAssertTrue(notice.contains("\(secondPort)"))
    }

    /// `@Observable` 的写入不做等值判断：赋一模一样的值也会通知观察者、失效整棵视图图。
    /// 连接页在代理未运行时是一条 1.5 秒的空转循环，原实现每轮都无条件 `connections = []`，
    /// 于是空闲状态下每 1.5 秒白白重排一整个窗口。实机代价：后台空闲烧 50% CPU 持续
    /// 178 秒，栈里 96 层 `_layoutSubtreeWithOldSize`，业务帧一个都没有。
    func testIdleConnectionsMonitoringDoesNotNotifyObservers() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: FakePrivilegedLauncher(root: root),
            automaticallyInitialize: false
        )
        await state.initialize()
        XCTAssertEqual(state.status, .off)

        let invalidated = expectation(description: "connections 被重新赋值")
        invalidated.isInverted = true
        withObservationTracking {
            _ = state.connections
        } onChange: {
            invalidated.fulfill()
        }

        state.startConnectionsMonitoring()
        defer { state.stopConnectionsMonitoring() }
        // 空转循环是 1.5 秒一轮，等够两轮。
        await fulfillment(of: [invalidated], timeout: 3.4)
        XCTAssertTrue(state.connections.isEmpty)
    }

    func testOldSettingsWithoutMixedPortStillLoad() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        // 旧版设置文件没有 mixedPort 字段，解码不能失败（失败等于整份设置被丢弃）。
        try await storage.writeAtomically(
            Data(#"{"selectedNodeID":null,"testURL":"http://example.com/generate_204","preferredMode":"tun"}"#.utf8),
            to: root.appending(path: "settings.json")
        )
        let state = AppState(
            storage: storage,
            systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                ProcessResult(exitCode: 0, stdout: "", stderr: "")
            },
            singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
            privilegedLauncher: FakePrivilegedLauncher(root: root),
            automaticallyInitialize: false
        )

        await state.initialize()

        XCTAssertEqual(state.preferredMode, .tun)
    }

    private func compiledRuleSet(in directory: URL) async throws -> Data {
        let source = directory.appending(path: "source.json")
        let output = directory.appending(path: "compiled.srs")
        try Data(#"{"version":3,"rules":[{"domain_suffix":["example.com"]}]}"#.utf8).write(to: source)
        let result = try await ProcessRunner.run(
            executable: singBoxURL,
            arguments: ["rule-set", "compile", source.path, "-o", output.path],
            timeout: 10
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        return try Data(contentsOf: output)
    }

    private func runtimeParameters() throws -> RuntimeParameters {
        let mixed = try RuntimeSecrets.availableHighPort()
        var clash = try RuntimeSecrets.availableHighPort()
        while clash == mixed { clash = try RuntimeSecrets.availableHighPort() }
        return RuntimeParameters(mixedPort: mixed, clashPort: clash, secret: try RuntimeSecrets.secret())
    }

    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    private func waitUntilAsync(
        _ condition: () async -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for async condition", file: file, line: line)
    }

    private var singBoxURL: URL {
        TestPaths.vendoredKernel
    }


    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "kongshan-app-state-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }
}

@MainActor
private struct RunningFixture {
    let root: URL
    let state: AppState
    let core: SingBoxProcess
    let network: AppNetworkSetupRecorder
    let health: HealthGate
    let runtime: RuntimeParameters
    let relayPort: UInt16
    let relay: FakeLocalTCPRelay
}

/// 订阅下载源的在线 / 离线开关。
private final class OnlineSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private actor LoadCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

/// 订阅规则集的假下载源：按路径返回内容，可整体扣住（模拟慢网络）、可让某个路径失败。
private final class RuleSetFakeServer: @unchecked Sendable {
    private let lock = NSLock()
    private let bodies: [String: String]
    private var failing: Set<String> = []
    private var held = false
    private var requests = 0

    init(bodies: [String: String]) { self.bodies = bodies }

    var requestCount: Int { lock.withLock { requests } }
    func hold() { lock.withLock { held = true } }
    func release() { lock.withLock { held = false } }
    func fail(_ path: String) { lock.withLock { _ = failing.insert(path) } }
    func recover(_ path: String) { lock.withLock { _ = failing.remove(path) } }

    func download(_ url: URL) async throws -> Data {
        while lock.withLock({ held }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try lock.withLock {
            requests += 1
            if failing.contains(url.path) { throw URLError(.timedOut) }
            guard let body = bodies[url.path] else { throw URLError(.fileDoesNotExist) }
            return Data(body.utf8)
        }
    }
}

@MainActor
private struct ModeFixture {
    let root: URL
    let state: AppState
    let core: SingBoxProcess
    let privileged: FakePrivilegedLauncher
    let network: AppNetworkSetupRecorder
    let events: TakeoverEvents
    let proxyRecoveryURL: URL
}

private actor CommandCalls {
    private var arguments: [[String]] = []

    func append(_ value: [String]) {
        arguments.append(value)
    }

    func values() -> [[String]] {
        arguments
    }
}

private actor AppNetworkSetupRecorder {
    private let recoveryURL: URL
    private let tunMarkerURL: URL?
    private let takeoverEvents: TakeoverEvents?
    private var failOnceFor: [String]?
    private var recordedEnable = false
    private var recordedRestore = false
    private(set) var arguments: [[String]] = []

    init(
        recoveryURL: URL,
        failOnceFor: [String]? = nil,
        tunMarkerURL: URL? = nil,
        takeoverEvents: TakeoverEvents? = nil
    ) {
        self.recoveryURL = recoveryURL
        self.failOnceFor = failOnceFor
        self.tunMarkerURL = tunMarkerURL
        self.takeoverEvents = takeoverEvents
    }

    func run(arguments: [String], timeout: TimeInterval) async -> ProcessResult {
        self.arguments.append(arguments)
        if arguments.first == "-setwebproxy", !recordedEnable {
            recordedEnable = true
            if let tunMarkerURL, FileManager.default.fileExists(atPath: tunMarkerURL.path) {
                await takeoverEvents?.recordViolation("system proxy enabled while TUN marker exists")
            }
            await takeoverEvents?.append(.systemEnable)
        }
        if arguments.starts(with: ["-setwebproxystate", "Wi-Fi", "off"]), !recordedRestore {
            recordedRestore = true
            await takeoverEvents?.append(.systemRestore)
        }
        if failOnceFor == arguments {
            failOnceFor = nil
            return ProcessResult(exitCode: 7, stdout: "", stderr: "simulated")
        }
        return ProcessResult(exitCode: 0, stdout: output(for: arguments), stderr: "")
    }

    private func output(for arguments: [String]) -> String {
        switch arguments.first {
        case "-listallnetworkservices":
            "An asterisk (*) denotes that a network service is disabled.\nWi-Fi\n"
        case "-getwebproxy", "-getsecurewebproxy", "-getsocksfirewallproxy":
            "Enabled: No\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
        case "-getproxybypassdomains":
            "localhost\n*.local\n"
        default:
            ""
        }
    }
}

private enum TakeoverEvent: Equatable, Sendable {
    case systemEnable
    case systemRestore
    case tunStart
    case tunStop
}

private actor TakeoverEvents {
    private var events: [TakeoverEvent] = []
    private var violations: [String] = []

    func append(_ event: TakeoverEvent) { events.append(event) }
    func recordViolation(_ message: String) { violations.append(message) }
    func values() -> [TakeoverEvent] { events }
    func invariantViolations() -> [String] { violations }
}

private actor FakePrivilegedLauncher: PrivilegedLaunching {
    private let markerURL: URL
    private let proxyRecoveryURL: URL
    private let events: TakeoverEvents?
    private let startError: Error?
    private let stopError: Error?
    private let recoverError: Error?
    private let startFailureCalls: Set<Int>
    private var active = false
    private var configs: [Data] = []
    private var startCallCount = 0
    private var recoverCallCount = 0

    init(
        root: URL,
        markerURL: URL? = nil,
        proxyRecoveryURL: URL? = nil,
        events: TakeoverEvents? = nil,
        startError: Error? = nil,
        stopError: Error? = nil,
        recoverError: Error? = nil,
        startFailureCalls: Set<Int> = []
    ) {
        self.markerURL = markerURL ?? root.appending(path: "fake-tun-active")
        self.proxyRecoveryURL = proxyRecoveryURL ?? root.appending(path: "proxy-recovery.json")
        self.events = events
        self.startError = startError
        self.stopError = stopError
        self.recoverError = recoverError
        self.startFailureCalls = startFailureCalls
    }

    func start(config: Data) async throws -> PrivilegedProcessRecord {
        startCallCount += 1
        await events?.append(.tunStart)
        if FileManager.default.fileExists(atPath: proxyRecoveryURL.path) {
            await events?.recordViolation("TUN started while system proxy recovery exists")
        }
        configs.append(config)
        if let startError { throw startError }
        if startFailureCalls.contains(startCallCount) { throw ModeTestError.startFailed }
        active = true
        try Data().write(to: markerURL)
        return PrivilegedProcessRecord(
            pid: 4321,
            binaryPath: "/fake/sing-box",
            launchedAt: Date(timeIntervalSince1970: 1)
        )
    }

    func stop() async throws {
        await events?.append(.tunStop)
        if let stopError { throw stopError }
        active = false
        try? FileManager.default.removeItem(at: markerURL)
    }

    func recoverIfNeeded() async throws {
        recoverCallCount += 1
        if let recoverError { throw recoverError }
        active = false
        try? FileManager.default.removeItem(at: markerURL)
    }

    func isActive() -> Bool { active }
    func startedConfigs() -> [Data] { configs }
    func attemptedConfigs() -> [Data] { configs }
    func recoveryCount() -> Int { recoverCallCount }
}

private actor FakeProcessExitMonitor: ProcessExitMonitoring {
    private var monitoredPID: Int32?
    private var handler: (@Sendable (Int32) -> Void)?
    private(set) var cancellationCount = 0

    func monitor(
        pid: Int32,
        handler: @escaping @Sendable (Int32) -> Void
    ) throws {
        monitoredPID = pid
        self.handler = handler
    }

    func cancel() {
        monitoredPID = nil
        handler = nil
        cancellationCount += 1
    }

    func fireCurrent() {
        guard let monitoredPID, let handler else { return }
        handler(monitoredPID)
    }
}

private enum ModeTestError: Error {
    case startFailed
    case stopFailed
    case recoveryFailed
}

private enum DashboardStreamError: Error {
    case disconnected
}

private final class DashboardStreamFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let sampleCount: Int
    private let failTraffic: Bool
    private var storedRequests: [URLRequest] = []
    private var storedTerminationCount = 0

    init(sampleCount: Int, failTraffic: Bool = false) {
        self.sampleCount = sampleCount
        self.failTraffic = failTraffic
    }

    var requests: [URLRequest] {
        lock.withLock { storedRequests }
    }

    var terminationCount: Int {
        lock.withLock { storedTerminationCount }
    }

    func requestCount(path: String) -> Int {
        requests.filter { $0.url?.path == path }.count
    }

    func stream(for request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        lock.withLock { storedRequests.append(request) }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                lock.withLock { storedTerminationCount += 1 }
            }
            switch request.url?.path {
            case "/traffic":
                if failTraffic {
                    continuation.finish(throwing: DashboardStreamError.disconnected)
                } else {
                    for index in 0..<sampleCount {
                        continuation.yield(Data("{\"up\":\(index),\"down\":\(index * 2)}".utf8))
                    }
                }
            case "/connections":
                continuation.yield(Data(
                    #"{"downloadTotal":0,"uploadTotal":0,"connections":[{},{}],"memory":4194304}"#.utf8
                ))
            case "/logs":
                // 日志流现在常开（检测器的唯一输入），仪表盘用例里必须把它当作正常存在的一条流：
                // 保持打开、不产数据，这样 terminationCount 只反映仪表盘自己的两条。
                break
            default:
                continuation.finish(throwing: DashboardStreamError.disconnected)
            }
        }
    }
}

private final class LogStreamFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let sampleCount: Int
    private let fails: Bool
    private var storedRequests: [URLRequest] = []
    private var storedTerminationCount = 0

    init(sampleCount: Int, fails: Bool = false) {
        self.sampleCount = sampleCount
        self.fails = fails
    }

    var requests: [URLRequest] {
        lock.withLock { storedRequests }
    }

    var terminationCount: Int {
        lock.withLock { storedTerminationCount }
    }

    func requestCount(level: String) -> Int {
        requests.filter { request in
            guard let url = request.url,
                  url.path == "/logs",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return false
            }
            return components.queryItems?.contains(URLQueryItem(name: "level", value: level)) == true
        }.count
    }

    func stream(for request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        lock.withLock { storedRequests.append(request) }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                lock.withLock { storedTerminationCount += 1 }
            }
            guard request.url?.path == "/logs" else {
                continuation.finish(throwing: DashboardStreamError.disconnected)
                return
            }
            if fails {
                continuation.finish(throwing: DashboardStreamError.disconnected)
                return
            }
            for index in 0..<sampleCount {
                continuation.yield(Data(
                    "{\"type\":\"info\",\"payload\":\"message-\(index)\"}".utf8
                ))
            }
        }
    }
}

private actor HealthGate {
    private let failures: Set<Int>
    private(set) var callCount = 0

    init(failures: Set<Int>) {
        self.failures = failures
    }

    func verify(client: ClashAPIClient) async throws {
        callCount += 1
        if failures.contains(callCount) { throw HealthError.simulated }
        var lastError: Error?
        for attempt in 0..<30 {
            do {
                try await client.health()
                return
            } catch {
                lastError = error
                if attempt < 29 { try await Task.sleep(for: .milliseconds(100)) }
            }
        }
        throw lastError ?? HealthError.simulated
    }

    private enum HealthError: Error {
        case simulated
    }
}

private enum FakeNotificationError: Error {
    case denied
}

private actor FakeNotificationSender: NotificationSending {
    private let error: Error?
    private(set) var count = 0

    init(error: Error? = nil) {
        self.error = error
    }

    func send(title: String, body: String) async throws {
        count += 1
        if let error { throw error }
    }
}

private enum FakeLoginItemError: Error {
    case denied
}

private actor FakeLoginItemManager: LoginItemManaging {
    private var storedStatus: LoginItemStatus
    private let enableResult: LoginItemStatus?
    private let setError: Error?
    private(set) var statusReadCount = 0
    private(set) var setRequests: [Bool] = []
    private(set) var openSettingsCount = 0

    init(
        status: LoginItemStatus,
        enableResult: LoginItemStatus? = nil,
        setError: Error? = nil
    ) {
        storedStatus = status
        self.enableResult = enableResult
        self.setError = setError
    }

    func currentStatus() -> LoginItemStatus {
        statusReadCount += 1
        return storedStatus
    }

    func setEnabled(_ enabled: Bool) throws -> LoginItemStatus {
        setRequests.append(enabled)
        if let setError { throw setError }
        storedStatus = enabled ? (enableResult ?? .enabled) : .notRegistered
        return storedStatus
    }

    func openSystemSettings() {
        openSettingsCount += 1
    }
}

@MainActor
extension AppStateTests {
    func testDiagnosticExportRedactsConfigCredentialsAndRuntimeSecret() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "kongshan-diagnostics-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        let node = ProxyNode(
            name: "test",
            protocolType: .shadowsocks,
            server: "example.com",
            port: 443,
            password: "node-secret",
            method: "aes-128-gcm"
        )
        let fullConfig = try ConfigGenerator.generate(ConfigInput(
            nodes: [node],
            selectedNodeID: node.id,
            runtime: RuntimeParameters(mixedPort: 51_080, clashPort: 51_909, secret: "runtime-secret")
        ))
        try await storage.writeAtomically(fullConfig, to: root.appending(path: "config.json"))

        let state = AppState(storage: storage, automaticallyInitialize: false)
        let text = try await state.exportDiagnostics()

        XCTAssertTrue(text.contains("kongshan 脱敏诊断"))
        XCTAssertTrue(text.contains("<redacted>"))
        XCTAssertFalse(text.contains("node-secret"))
        XCTAssertFalse(text.contains("runtime-secret"))
    }

    /// 规则集路径在用户目录下。配置段是 JSONSerialization 的输出（`/` 转义成 `\/`），
    /// 按原形替换用户目录换不掉——两版导出都曾带出 `\/Users\/<用户名>`。
    func testDiagnosticExportHidesHomeDirectoryInsideJSON() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "kongshan-diagnostics-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        let ruleSetPath = NSHomeDirectory() + "/Library/Application Support/kongshan/rule-sets/geosite-cn.srs"
        let config: [String: Any] = [
            "outbounds": [["type": "direct", "tag": "direct"]],
            "route": ["rule_set": [["tag": "geosite-cn", "type": "local", "format": "binary", "path": ruleSetPath]]]
        ]
        try await storage.writeAtomically(
            try JSONSerialization.data(withJSONObject: config),
            to: root.appending(path: "config.json")
        )
        let userName = URL(fileURLWithPath: NSHomeDirectory()).lastPathComponent
        let state = AppState(storage: storage, automaticallyInitialize: false)

        for forSharing in [false, true] {
            let text = try await state.exportDiagnostics(forSharing: forSharing)
            XCTAssertTrue(text.contains("rule-sets"), "前提：规则集路径在导出里")
            XCTAssertFalse(text.contains("\\/\(userName)\\/"), "forSharing=\(forSharing) 带出了用户名")
            XCTAssertFalse(text.contains("/\(userName)/"), "forSharing=\(forSharing) 带出了用户名")
        }
    }

    /// 可公开分享版：不带内核日志（逐条访问目标），节点地址与名字都换掉。
    func testShareableDiagnosticExportDropsLogsAddressesAndNames() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "kongshan-diagnostics-share-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        try await storage.prepare()
        let node = ProxyNode(name: "家宽 (someone)", protocolType: .shadowsocks, server: "198.51.100.23", port: 443,
                             password: "node-secret", method: "aes-128-gcm")
        try await storage.writeAtomically(try ConfigGenerator.generate(ConfigInput(
            nodes: [node], selectedNodeID: node.id,
            runtime: RuntimeParameters(mixedPort: 51_080, clashPort: 51_909, secret: "runtime-secret")
        )), to: root.appending(path: "config.json"))
        let logs = root.appending(path: "logs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data("INFO [1 2ms] outbound/direct[direct]: outbound connection to visited-site.example:443\n".utf8)
            .write(to: logs.appending(path: "sing-box.log"))

        let state = AppState(storage: storage, kernelLogStore: KernelLogStore(directory: logs), automaticallyInitialize: false)
        state.nodes = [node]
        state.recordRuntimeEvent(level: .warning, title: "节点建连失败偏多", detail: "家宽 (someone) 连 198.51.100.23:443 失败")

        let full = try await state.exportDiagnostics()
        XCTAssertTrue(full.contains("visited-site.example"), "前提：完整版带内核日志")

        let text = try await state.exportDiagnostics(forSharing: true)
        XCTAssertTrue(text.contains("可公开分享版"))
        for leaked in ["visited-site.example", "198.51.100.23", "someone", "node-secret", "runtime-secret"] {
            XCTAssertFalse(text.contains(leaked), "不该出现：\(leaked)")
        }
        XCTAssertTrue(text.contains("节点#1"), "名字换成编号，事件仍看得懂是哪个节点")
    }

}

/// 记录 `@Observable` 通知发生时的观测值。onChange 在任意线程回调，故加锁。
private final class ObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int { lock.withLock { storage } }

    /// 只记第一次：后续通知会盖掉我们想验证的那个"首批大小"。
    func set(_ value: Int) {
        lock.withLock { if storage == 0 { storage = value } }
    }
}

private actor SubscriptionResponses {
    private var values: [String]

    init(_ values: [String]) {
        self.values = values
    }

    func next() -> String {
        values.isEmpty ? "" : values.removeFirst()
    }
}

/// 记录 runtimeFactory 每次拿到的 preferred 端口。工厂闭包是 @Sendable，故自带锁。
/// 按调用顺序发放 `RuntimeParameters`，发完后一直给最后一份。
/// 用来模拟"上次的端口这次拿不到了"。工厂闭包是 @Sendable，故自带锁。
private final class RuntimeHandout: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [RuntimeParameters]
    private var index = 0

    init(values: [RuntimeParameters]) {
        precondition(!values.isEmpty)
        self.values = values
    }

    func next() -> RuntimeParameters {
        lock.withLock {
            let value = values[min(index, values.count - 1)]
            index += 1
            return value
        }
    }
}

private final class PreferredPortRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UInt16?] = []

    var values: [UInt16?] {
        lock.withLock { storage }
    }

    func record(_ port: UInt16?) {
        lock.withLock { storage.append(port) }
    }
}

private final class RelayPortHandout: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [UInt16]
    private var index = 0

    init(values: [UInt16]) {
        precondition(!values.isEmpty)
        self.values = values
    }

    func next() -> UInt16 {
        lock.withLock {
            let value = values[min(index, values.count - 1)]
            index += 1
            return value
        }
    }
}

private final class FakeLocalTCPRelay: LocalTCPRelaying, @unchecked Sendable {
    private let port: UInt16
    private let preferredRecorder: PreferredPortRecorder?
    private let lock = NSLock()
    private var target: UInt16?

    init(port: UInt16, preferredRecorder: PreferredPortRecorder? = nil) {
        self.port = port
        self.preferredRecorder = preferredRecorder
    }

    var currentTarget: UInt16? { lock.withLock { target } }
    /// 回归用：局域网入口是否在跑，以及生效的来源策略。
    private(set) var lanSharingActive = false
    private(set) var lanPolicy = LANPeerPolicy()
    private var clients: [LANClientStats] = []
    private var lanStartError: Error?
    private var requestedLANPorts: [UInt16] = []

    func setLANStartError(_ error: Error?) { lock.withLock { lanStartError = error } }
    var lanPortsRequested: [UInt16] { lock.withLock { requestedLANPorts } }

    func start(preferredPort: UInt16?) async throws -> UInt16 {
        preferredRecorder?.record(preferredPort)
        return port
    }

    func startLANSharing(port: UInt16, policy: LANPeerPolicy) async throws -> UInt16 {
        try lock.withLock {
            requestedLANPorts.append(port)
            if let lanStartError { throw lanStartError }
            lanSharingActive = true
            lanPolicy = policy
        }
        return port
    }

    func stopLANSharing() {
        lock.withLock { lanSharingActive = false }
    }

    func lanClients() -> [LANClientStats] { lock.withLock { clients } }

    /// 回归用：注入一批客户端用量。
    func setClients(_ value: [LANClientStats]) { lock.withLock { clients = value } }

    func setTarget(port: UInt16?) {
        lock.withLock { target = port }
    }

    func stop() {
        setTarget(port: nil)
    }
}

private actor RecordingSSHProxyConfigManager: SSHProxyConfigManaging {
    struct Call: Sendable {
        let targets: [SSHProxyTarget]
        let relayPort: UInt16?
    }

    private var calls: [Call] = []
    private let failOnNonEmpty: Bool

    init(failOnNonEmpty: Bool = false) {
        self.failOnNonEmpty = failOnNonEmpty
    }

    func apply(targets: [SSHProxyTarget], relayPort: UInt16?) async throws {
        calls.append(Call(targets: targets, relayPort: relayPort))
        if failOnNonEmpty, !targets.isEmpty {
            throw SSHProxyConfigError.missingRelayPort
        }
    }

    func values() -> [Call] { calls }
}

// MARK: - 内网 DNS 分流在 AppState 层的贯通

/// 配置生成层已有测试保证 `dns-lan` 的存在与规则顺序；这里补的是 AppState 这一环：
/// 探测结果要真的进到快照，并且**系统代理的绕过表也要带上内网域名**——
/// 系统代理模式下 DNS 归 OS 管，内核只从 CONNECT 里拿到域名，不绕过就会拿内网域名
/// 去问经代理的公共 DoH。
extension AppStateTests {
    func testLANProbeFeedsSnapshotAndSystemProxyBypass() async throws {
        let fixture = try await makeRunningFixture(
            lanResolverProbe: { excluded in
                // TUN 自身地址必须已被排除后再交给探测器。
                XCTAssertTrue(excluded.contains("172.19.0.1"))
                return LANResolverSnapshot(
                    servers: ["10.0.0.53"],
                    searchDomains: ["corp.example.com"]
                )
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(fixture.state.lanResolverSnapshot.servers, ["10.0.0.53"])
        XCTAssertEqual(fixture.state.lanResolverSnapshot.searchDomains, ["corp.example.com"])

        let recorded = await fixture.network.arguments
        let bypass = try XCTUnwrap(recorded.first { $0.first == "-setproxybypassdomains" })
        XCTAssertTrue(bypass.contains("*.corp.example.com"), "绕过表缺通配形式：\(bypass)")
        XCTAssertTrue(bypass.contains("corp.example.com"), "macOS 的 *.x 不匹配 x 本身，裸后缀也要给：\(bypass)")
        // 用户原有的绕过项不能被顶掉。
        XCTAssertTrue(bypass.contains("127.0.0.1"))

        await fixture.state.stop()
    }

    func testNetworkChangeReprobesLANDNSAndReloadsTUN() async throws {
        let responses = LANResolverResponses([
            LANResolverSnapshot(servers: ["10.0.0.53"], searchDomains: ["old.corp.example"]),
            LANResolverSnapshot(servers: ["10.0.0.53"], searchDomains: ["new.corp.example"])
        ])
        let fixture = try await makeModeFixture(
            initialMode: .tun,
            processExitMonitor: FakeProcessExitMonitor(),
            lanResolverProbe: { excluded in
                XCTAssertTrue(excluded.contains("172.19.0.1"))
                return await responses.next()
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = await fixture.privileged.startedConfigs()
        XCTAssertEqual(before.count, 1)

        await fixture.state.reassertTakeoversAfterNetworkChange(identityChangedForTesting: true)

        let configs = await fixture.privileged.startedConfigs()
        XCTAssertEqual(configs.count, 2)
        XCTAssertEqual(fixture.state.lanResolverSnapshot.servers, ["10.0.0.53"])
        let latest = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(configs.last)) as? [String: Any])
        let dns = try XCTUnwrap(latest["dns"] as? [String: Any])
        let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        let lan = try XCTUnwrap(servers.first { $0["tag"] as? String == "dns-lan" })
        XCTAssertEqual(lan["server"] as? String, "10.0.0.53")
        XCTAssertTrue(fixture.state.runtimeEvents.contains { $0.title == "物理网络已变更" })
        XCTAssertTrue(fixture.state.runtimeEvents.contains {
            $0.title == "网络变化已重载" && $0.previousPID != nil && $0.currentPID != nil
        })
        await fixture.state.stop()
    }

    func testNetworkChangeRestartsSystemCoreToRefreshDoHTransport() async throws {
        let fixture = try await makeRunningFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let previousPIDValue = await fixture.core.currentPID
        let previousPID = try XCTUnwrap(previousPIDValue)

        await fixture.state.reassertTakeoversAfterNetworkChange(identityChangedForTesting: true)

        let currentPIDValue = await fixture.core.currentPID
        let currentPID = try XCTUnwrap(currentPIDValue)
        XCTAssertNotEqual(currentPID, previousPID)
        XCTAssertEqual(fixture.state.status, .on)
        XCTAssertTrue(fixture.state.runtimeEvents.contains {
            $0.title == "网络变化已应用" && $0.currentPID == currentPID
        })
        await fixture.state.stop()
    }

    func testRuntimeEventsAreBoundedPersistedAndClearable() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(rootDirectory: root)
        let privileged = FakePrivilegedLauncher(root: root)
        func makeState() -> AppState {
            AppState(
                storage: storage,
                systemProxyManager: SystemProxyManager(storage: storage) { _, _ in
                    ProcessResult(exitCode: 0, stdout: "", stderr: "")
                },
                systemDNSManager: SystemDNSManager(storage: storage) { _, _ in
                    ProcessResult(exitCode: 0, stdout: "", stderr: "")
                },
                singBoxProcess: SingBoxProcess(binaryURL: URL(fileURLWithPath: "/usr/bin/false")),
                privilegedLauncher: privileged,
                automaticallyInitialize: false
            )
        }
        let state = makeState()
        await state.initialize()

        for index in 0..<205 {
            state.recordRuntimeEvent(title: "event-\(index)")
        }
        XCTAssertEqual(state.runtimeEvents.count, 200)
        XCTAssertEqual(state.runtimeEvents.first?.title, "event-5")
        try await Task.sleep(for: .milliseconds(350))

        let reloaded = makeState()
        await reloaded.initialize()
        XCTAssertEqual(reloaded.runtimeEvents.count, 200)
        XCTAssertEqual(reloaded.runtimeEvents.last?.title, "event-204")

        reloaded.clearRuntimeEvents()
        try await Task.sleep(for: .milliseconds(350))
        let stored = try Data(contentsOf: root.appending(path: "runtime-events.json"))
        XCTAssertTrue(try JSONDecoder().decode([RuntimeEvent].self, from: stored).isEmpty)
    }
}

private actor LANResolverResponses {
    private var values: [LANResolverSnapshot]

    init(_ values: [LANResolverSnapshot]) {
        self.values = values
    }

    func next() -> LANResolverSnapshot {
        guard values.count > 1 else { return values.first ?? .empty }
        return values.removeFirst()
    }
}

/// 全局 IPv6 判定。
///
/// 真机事故：用户开 TUN 后微信发不出图片。日志里全是
/// `dial tcp [240e:...]:80: connect: no route to host`——微信 CDN 有 AAAA 记录，
/// 应用优先走 IPv6，而物理链路到不了全局 IPv6。
///
/// 本该由 `stripIPv6()` 兜住，但判定把 ULA（`fd7e:...`，路由器普遍下发）当成了全局地址，
/// 于是 TUN 照配 IPv6，应用照试 IPv6，全数失败。
extension AppStateTests {
    func testLinkLocalIsNotGloballyRoutable() {
        XCTAssertFalse(AppState.isGloballyRoutableIPv6(0xfe, 0x80), "fe80::/10 链路本地")
        XCTAssertFalse(AppState.isGloballyRoutableIPv6(0xfe, 0xbf))
    }

    /// 事故根因：ULA 不是全局地址。
    func testUniqueLocalIsNotGloballyRoutable() {
        XCTAssertFalse(AppState.isGloballyRoutableIPv6(0xfd, 0x7e), "fd7e:: 是路由器下发的 ULA")
        XCTAssertFalse(AppState.isGloballyRoutableIPv6(0xfc, 0x00), "fc00::/7 整段都是 ULA")
        XCTAssertFalse(AppState.isGloballyRoutableIPv6(0xfd, 0xff))
    }

    func testSiteLocalIsNotGloballyRoutable() {
        XCTAssertFalse(AppState.isGloballyRoutableIPv6(0xfe, 0xc0), "fec0::/10 已废弃")
    }

    func testGlobalUnicastIsRoutable() {
        XCTAssertTrue(AppState.isGloballyRoutableIPv6(0x24, 0x0e), "240e:: 电信全局段")
        XCTAssertTrue(AppState.isGloballyRoutableIPv6(0x20, 0x01), "2001:: 全局单播")
        XCTAssertTrue(AppState.isGloballyRoutableIPv6(0x26, 0x20))
    }
}


/// `/connections` 推送一份带总量的 payload 后保持流不结束，模拟内核持续推送。
private final class ConnectionsFeedFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequests: [URLRequest] = []

    func requestCount(path: String) -> Int {
        lock.withLock { storedRequests.filter { $0.url?.path == path }.count }
    }

    func stream(for request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        lock.withLock { storedRequests.append(request) }
        return AsyncThrowingStream { continuation in
            switch request.url?.path {
            case "/connections":
                continuation.yield(Data(#"""
                {"downloadTotal":2000,"uploadTotal":1000,"memory":4194304,"connections":[                {"id":"a","upload":10,"download":20,"start":"2026-09-04T09:00:00Z","rule":"final",                "chains":["direct"],"metadata":{"host":"a.example","destinationPort":"443","network":"tcp"}},                {"id":"b","upload":30,"download":40,"start":"2026-09-04T09:00:00Z","rule":"final",                "chains":["direct"],"metadata":{"host":"b.example","destinationPort":"443","network":"tcp"}}]}
                """#.utf8))
                // 不 finish：模拟内核持续推送，避免流结束触发重订。
            case "/traffic":
                continuation.yield(Data(#"{"up":1,"down":2}"#.utf8))
            default:
                continuation.finish()
            }
        }
    }
}
