import Foundation
import KongshanCore
import XCTest
@testable import kongshan

/// 「AI 分流测试」走哪条路：代理开着必须显式经 kongshan 本地端口（测的才是 kongshan 的分流），
/// 没开就按系统网络测并如实标出来——两头弄反，结果看着正常、结论却是错的。
@MainActor
final class AIRoutingStateTests: XCTestCase {
    private func makeState(recorder: PortRecorder) -> AppState {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "kongshan-ai-\(UUID().uuidString)")
        return AppState(
            storage: Storage(rootDirectory: root),
            aiRoutingProvider: { port, onResult in
                await recorder.record(port)
                let site = AIRoutingSite.defaultSites[0]
                await onResult(0, AIRoutingSiteResult(site: site, domains: [
                    AIRoutingDomainResult(domain: "chatgpt.com", outcome: .failure("超时"), latencyMilliseconds: nil)
                ]))
            },
            automaticallyInitialize: false
        )
    }

    func testUsesLocalProxyPortWhileRunning() async {
        let recorder = PortRecorder()
        let state = makeState(recorder: recorder)
        state.setRunningForTesting(modes: [.tun])
        state.mixedPort = 36815
        await state.refreshAIRouting()
        let ports = await recorder.ports
        XCTAssertEqual(ports, [36815])
        XCTAssertTrue(state.aiRoutingViaProxy)
        XCTAssertEqual(state.aiRoutingResults["ChatGPT"]?.status, .failure)
        XCTAssertNotNil(state.aiRoutingCheckedAt)
        XCTAssertFalse(state.isTestingAIRouting)
    }

    func testFallsBackToSystemNetworkWhenProxyIsOff() async {
        let recorder = PortRecorder()
        let state = makeState(recorder: recorder)
        state.mixedPort = 36815   // 残留端口也不能用：代理没开时那个端口没人在听
        await state.refreshAIRouting()
        let ports = await recorder.ports
        XCTAssertEqual(ports, [nil])
        XCTAssertFalse(state.aiRoutingViaProxy)
    }
}

private actor PortRecorder {
    private(set) var ports: [UInt16?] = []
    func record(_ port: UInt16?) { ports.append(port) }
}
