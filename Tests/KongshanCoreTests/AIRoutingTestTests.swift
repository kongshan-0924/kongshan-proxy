import Foundation
import XCTest
@testable import KongshanCore

final class AIRoutingTestTests: XCTestCase {
    private let traceBody = """
    fl=963f68
    h=chatgpt.com
    ip=203.0.113.37
    ts=1796615306.000
    visit_scheme=https
    colo=SIN
    http=http/2
    loc=SG
    tls=TLSv1.3
    sni=plaintext
    warp=off
    """

    func testParsesCloudflareTrace() throws {
        let trace = try XCTUnwrap(CloudflareTrace.parse(traceBody))
        XCTAssertEqual(trace, CloudflareTrace(ip: "203.0.113.37", loc: "SG", colo: "SIN",
                                              http: "http/2", tls: "TLSv1.3", warp: "off"))
    }

    /// 被劫持到登录页、错误页时返回的是 HTML，没有 ip 字段：不能当成功。
    func testNonTraceBodyIsRejected() {
        XCTAssertNil(CloudflareTrace.parse("<html><body>Just a moment...</body></html>"))
        XCTAssertNil(CloudflareTrace.parse(""))
    }

    func testGeolocationDecodesIPSBAndFallsBackToISP() throws {
        let full = try JSONDecoder().decode(IPGeolocation.self, from: Data(#"""
        {"organization":"Example Networks","isp":"Example ISP","city":"Singapore","country":"Singapore","asn":64500}
        """#.utf8))
        XCTAssertEqual(full.summary, "Singapore / Singapore / Example Networks")
        // 没有 organization 时用 isp；没有城市就省掉那一段。
        let partial = try JSONDecoder().decode(IPGeolocation.self, from: Data(#"""
        {"isp":"Example ISP","country":"Japan"}
        """#.utf8))
        XCTAssertEqual(partial.summary, "Japan / Example ISP")
    }

    func testRunReportsEverySiteAndLooksUpEachIPOnce() async throws {
        let recorder = RequestRecorder()
        let sites = [
            AIRoutingSite(name: "A", domains: ["a.example"]),
            AIRoutingSite(name: "B", domains: ["b1.example", "b2.example"]),
            AIRoutingSite(name: "C", domains: ["c.example"])
        ]
        let body = traceBody
        let collector = ResultCollector()
        await AIRoutingTester.run(sites: sites, loader: { request in
            let url = try XCTUnwrap(request.url)
            await recorder.record(url)
            switch url.host() {
            case "api.ip.sb":
                return (Data(#"{"country":"Singapore","city":"Singapore","organization":"Example Networks"}"#.utf8), 200)
            case "c.example":
                throw URLError(.timedOut)
            case "b2.example":
                return (Data(), 403)
            default:
                XCTAssertEqual(url.path(), "/cdn-cgi/trace")
                return (Data(body.utf8), 200)
            }
        }, onResult: { index, result in
            await collector.add(index, result)
        })

        let results = await collector.results
        XCTAssertEqual(results.count, 3, "每个站点都要回调一次")
        XCTAssertEqual(results[0]?.status, .success)
        XCTAssertEqual(results[1]?.status, .partial, "两个域名一通一不通")
        XCTAssertEqual(results[1]?.domains.map(\.domain), ["b1.example", "b2.example"], "子域名保持原顺序")
        XCTAssertEqual(results[1]?.domains[1].outcome, .failure("HTTP 403"))
        XCTAssertEqual(results[2]?.status, .failure)
        XCTAssertEqual(results[2]?.domains[0].outcome, .failure("超时"))
        guard case let .success(trace, geolocation) = results[0]?.domains[0].outcome else {
            return XCTFail("A 应当成功")
        }
        XCTAssertEqual(trace.ip, "203.0.113.37")
        XCTAssertEqual(geolocation?.summary, "Singapore / Singapore / Example Networks")
        XCTAssertNotNil(results[0]?.domains[0].latencyMilliseconds)
        let geoRequests = await recorder.urls.filter { $0.host() == "api.ip.sb" }
        XCTAssertEqual(geoRequests.map(\.path), ["/geoip/203.0.113.37"], "同一出口 IP 只查一次归属地")
    }

    /// 归属地查不到不影响结论：trace 已经说明了出口。
    func testGeolocationFailureStillCountsAsSuccess() async {
        let body = traceBody
        let collector = ResultCollector()
        await AIRoutingTester.run(sites: [AIRoutingSite(name: "A", domains: ["a.example"])], loader: { request in
            if request.url?.host() == "api.ip.sb" { throw URLError(.cannotConnectToHost) }
            return (Data(body.utf8), 200)
        }, onResult: { index, result in await collector.add(index, result) })
        let result = await collector.results[0]
        XCTAssertEqual(result?.status, .success)
        guard case let .success(_, geolocation) = result?.domains[0].outcome else { return XCTFail() }
        XCTAssertNil(geolocation)
    }

    func testSessionUsesLocalProxyOnlyWhenPortGiven() {
        let proxied = AIRoutingTester.session(proxyPort: 36815)
        let dictionary = proxied.configuration.connectionProxyDictionary ?? [:]
        XCTAssertEqual(dictionary[kCFNetworkProxiesHTTPSProxy as String] as? String, "127.0.0.1")
        XCTAssertEqual(dictionary[kCFNetworkProxiesHTTPSPort as String] as? Int, 36815)
        XCTAssertEqual(dictionary[kCFNetworkProxiesHTTPPort as String] as? Int, 36815)
        XCTAssertNil(AIRoutingTester.session(proxyPort: nil).configuration.connectionProxyDictionary?[kCFNetworkProxiesHTTPSProxy as String])
    }

    /// 真实联网：只在设了 KONGSHAN_LIVE=1 时跑，打印每个站点的出口与 trace。
    /// KONGSHAN_LIVE_PROXY_PORT 给了就经那个本地代理端口（HTTP CONNECT）测，验证 kongshan 走的那条路。
    func testLiveRun() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["KONGSHAN_LIVE"] == nil)
        let port = env["KONGSHAN_LIVE_PROXY_PORT"].flatMap(UInt16.init)
        let session = AIRoutingTester.session(proxyPort: port)
        let collector = ResultCollector()
        await AIRoutingTester.run(loader: AIRoutingTester.loader(session: session)) { index, result in
            await collector.add(index, result)
        }
        let results = await collector.results
        for index in results.keys.sorted() {
            guard let result = results[index] else { continue }
            for domain in result.domains {
                switch domain.outcome {
                case let .success(trace, geo):
                    print("LIVE \(domain.domain) ip=\(trace.ip) loc=\(trace.loc ?? "-") colo=\(trace.colo ?? "-") "
                        + "\(trace.http ?? "-") \(trace.tls ?? "-") warp=\(trace.warp ?? "-") "
                        + "\(domain.latencyMilliseconds ?? -1)ms geo=\(geo?.summary ?? "nil")")
                case let .failure(reason):
                    print("LIVE \(domain.domain) 失败：\(reason)")
                }
            }
        }
        XCTAssertEqual(results.count, AIRoutingSite.defaultSites.count)
    }

    func testDefaultSitesMatchTheRequestedChecks() {
        XCTAssertEqual(AIRoutingSite.defaultSites.map(\.name),
                       ["ChatGPT", "Sora", "OpenAI", "Claude", "Grok", "Anthropic", "Perplexity"])
        XCTAssertEqual(AIRoutingSite.defaultSites[3].domains, ["claude.ai", "claude.com"])
    }
}

private actor RequestRecorder {
    private(set) var urls: [URL] = []
    func record(_ url: URL) { urls.append(url) }
}

private actor ResultCollector {
    private(set) var results: [Int: AIRoutingSiteResult] = [:]
    func add(_ index: Int, _ result: AIRoutingSiteResult) { results[index] = result }
}
