import Foundation

/// 「AI 分流测试」：逐个访问 AI 站点自己的 Cloudflare trace（`https://<域名>/cdn-cgi/trace`），
/// 看这些站点**实际**从哪个出口 IP、哪个 Cloudflare 机房被访问到，再查出口 IP 的归属地。
///
/// 和「站点可达性」的区别：那张卡只回答「能不能用」；这里回答「走的是哪条线」——
/// 分流规则把 ChatGPT 放进了新加坡节点、Claude 却漏到了直连，这种问题只有逐站看出口才看得出来。
/// 这几个站点都在 Cloudflare 后面，trace 端点免登录、返回纯文本 `key=value`，不会触发人机验证。
public struct AIRoutingSite: Equatable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    /// 一个站点可能有多个域名（Claude 的 claude.ai 与 claude.com 分属两套接入），逐个测。
    public let domains: [String]

    public init(name: String, domains: [String]) {
        self.name = name
        self.domains = domains
    }

    public static let defaultSites: [AIRoutingSite] = [
        AIRoutingSite(name: "ChatGPT", domains: ["chatgpt.com"]),
        AIRoutingSite(name: "Sora", domains: ["sora.com"]),
        AIRoutingSite(name: "OpenAI", domains: ["openai.com"]),
        AIRoutingSite(name: "Claude", domains: ["claude.ai", "claude.com"]),
        AIRoutingSite(name: "Grok", domains: ["grok.com"]),
        AIRoutingSite(name: "Anthropic", domains: ["anthropic.com"]),
        AIRoutingSite(name: "Perplexity", domains: ["www.perplexity.ai"])
    ]
}

/// `/cdn-cgi/trace` 里本功能用到的字段。
public struct CloudflareTrace: Equatable, Sendable {
    /// 站点看到的访问者 IP，即这条请求的出口 IP。
    public let ip: String
    /// 出口 IP 所在国家 / 地区代码（Cloudflare 判定）。
    public let loc: String?
    /// 接入的 Cloudflare 机房（IATA 代码）。
    public let colo: String?
    public let http: String?
    public let tls: String?
    /// `on` / `off` / `plus`：是否经 Cloudflare WARP。
    public let warp: String?

    public init(ip: String, loc: String?, colo: String?, http: String?, tls: String?, warp: String?) {
        self.ip = ip
        self.loc = loc
        self.colo = colo
        self.http = http
        self.tls = tls
        self.warp = warp
    }

    /// 解析 trace 的 `key=value` 行。没有 `ip` 说明返回的不是 trace（被劫持到登录页、错误页之类），返回 nil。
    public static func parse(_ text: String) -> CloudflareTrace? {
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty, !value.isEmpty { fields[key] = value }
        }
        guard let ip = fields["ip"] else { return nil }
        return CloudflareTrace(
            ip: ip, loc: fields["loc"], colo: fields["colo"],
            http: fields["http"], tls: fields["tls"], warp: fields["warp"]
        )
    }
}

/// 出口 IP 的归属地（`api.ip.sb/geoip/<ip>`）。
public struct IPGeolocation: Equatable, Sendable, Decodable {
    public let country: String?
    public let city: String?
    /// 机构名（`organization`，缺了用 `isp`、`asn_organization` 补）。
    public let organization: String?

    public init(country: String?, city: String?, organization: String?) {
        self.country = country
        self.city = city
        self.organization = organization
    }

    private enum CodingKeys: String, CodingKey {
        case country, city, organization, isp
        case asnOrganization = "asn_organization"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        country = try container.decodeIfPresent(String.self, forKey: .country)
        city = try container.decodeIfPresent(String.self, forKey: .city)
        organization = try container.decodeIfPresent(String.self, forKey: .organization)
            ?? container.decodeIfPresent(String.self, forKey: .isp)
            ?? container.decodeIfPresent(String.self, forKey: .asnOrganization)
    }

    /// 「Singapore / Singapore / Akari Networks」：缺的段落直接省掉。
    public var summary: String {
        [country, city, organization]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
    }
}

public enum AIRoutingOutcome: Equatable, Sendable {
    /// 归属地查不到不算失败：trace 已经说明了出口，归属地只是锦上添花。
    case success(trace: CloudflareTrace, geolocation: IPGeolocation?)
    case failure(String)
}

public struct AIRoutingDomainResult: Equatable, Sendable, Identifiable {
    public var id: String { domain }
    public let domain: String
    public let outcome: AIRoutingOutcome
    /// trace 请求的耗时（毫秒）：含经代理建连与 TLS 握手，和浏览器打开站点的首包体感一致。失败时为 nil。
    public let latencyMilliseconds: Int?

    public init(domain: String, outcome: AIRoutingOutcome, latencyMilliseconds: Int?) {
        self.domain = domain
        self.outcome = outcome
        self.latencyMilliseconds = latencyMilliseconds
    }

    public var isSuccess: Bool {
        if case .success = outcome { return true }
        return false
    }
}

public struct AIRoutingSiteResult: Equatable, Sendable, Identifiable {
    public enum Status: Equatable, Sendable {
        case success
        /// 多域名站点里有的通、有的不通。
        case partial
        case failure
    }

    public var id: String { site.id }
    public let site: AIRoutingSite
    public let domains: [AIRoutingDomainResult]

    public init(site: AIRoutingSite, domains: [AIRoutingDomainResult]) {
        self.site = site
        self.domains = domains
    }

    public var status: Status {
        let succeeded = domains.filter(\.isSuccess).count
        if succeeded == domains.count, succeeded > 0 { return .success }
        return succeeded == 0 ? .failure : .partial
    }
}

public enum AIRoutingTester {
    /// 返回 (响应体, HTTP 状态码)。
    public typealias Loader = @Sendable (URLRequest) async throws -> (Data, Int)

    public static let geolocationEndpoint = URL(string: "https://api.ip.sb/geoip/")!

    /// 并发测全部站点，每测完一个就回调一次（下标与 `sites` 对应），界面可以逐行出结果，
    /// 一个站点超时不拖住其余站点。同一次检测里同一个出口 IP 只查一次归属地。
    public static func run(
        sites: [AIRoutingSite] = AIRoutingSite.defaultSites,
        timeout: TimeInterval = 10,
        loader: @escaping Loader,
        onResult: @escaping @Sendable (Int, AIRoutingSiteResult) async -> Void
    ) async {
        let geolocations = GeolocationCache(loader: loader, timeout: timeout)
        await withTaskGroup(of: Void.self) { group in
            for (index, site) in sites.enumerated() {
                group.addTask {
                    let domains = await withTaskGroup(of: (Int, AIRoutingDomainResult).self) { inner in
                        for (position, domain) in site.domains.enumerated() {
                            inner.addTask {
                                (position, await probe(domain: domain, timeout: timeout, loader: loader, geolocations: geolocations))
                            }
                        }
                        var collected: [(Int, AIRoutingDomainResult)] = []
                        for await item in inner { collected.append(item) }
                        return collected.sorted { $0.0 < $1.0 }.map(\.1)
                    }
                    await onResult(index, AIRoutingSiteResult(site: site, domains: domains))
                }
            }
        }
    }

    static func probe(
        domain: String,
        timeout: TimeInterval,
        loader: Loader,
        geolocations: GeolocationCache
    ) async -> AIRoutingDomainResult {
        guard let url = URL(string: "https://\(domain)/cdn-cgi/trace") else {
            return AIRoutingDomainResult(domain: domain, outcome: .failure("域名无效"), latencyMilliseconds: nil)
        }
        let began = ContinuousClock.now
        do {
            let (data, status) = try await loader(URLRequest(url: url, timeoutInterval: timeout))
            let elapsed = SiteReachabilityProbe.milliseconds(began.duration(to: .now))
            guard (200..<300).contains(status) else {
                return AIRoutingDomainResult(domain: domain, outcome: .failure("HTTP \(status)"), latencyMilliseconds: nil)
            }
            guard let trace = CloudflareTrace.parse(String(decoding: data, as: UTF8.self)) else {
                return AIRoutingDomainResult(domain: domain, outcome: .failure("返回的不是 Cloudflare trace"), latencyMilliseconds: nil)
            }
            let geolocation = await geolocations.lookup(trace.ip)
            return AIRoutingDomainResult(
                domain: domain,
                outcome: .success(trace: trace, geolocation: geolocation),
                latencyMilliseconds: elapsed
            )
        } catch {
            return AIRoutingDomainResult(domain: domain, outcome: .failure(describe(error)), latencyMilliseconds: nil)
        }
    }

    static func describe(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return error.localizedDescription }
        switch urlError.code {
        case .timedOut: return "超时"
        case .cannotFindHost, .dnsLookupFailed: return "域名解析失败"
        case .cannotConnectToHost: return "连不上"
        case .networkConnectionLost: return "连接被断开"
        case .notConnectedToInternet: return "没有网络"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return "TLS 握手失败"
        default: return urlError.localizedDescription
        }
    }

    /// 检测用的会话。给了端口就显式走 kongshan 的本地代理（HTTP CONNECT），测的就是 kongshan 的分流结果，
    /// 与系统代理开没开、TUN 有没有接管无关；没给端口按系统当前网络走。临时会话，不复用上一次的连接。
    public static func session(proxyPort: UInt16?) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let proxyPort {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable: 1,
                kCFNetworkProxiesHTTPProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPPort: Int(proxyPort),
                kCFNetworkProxiesHTTPSEnable: 1,
                kCFNetworkProxiesHTTPSProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort: Int(proxyPort)
            ]
        }
        return URLSession(configuration: configuration)
    }

    public static func loader(session: URLSession) -> Loader {
        { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw SiteProbeError.notHTTP }
            return (data, http.statusCode)
        }
    }
}

/// 一次检测内的归属地缓存：多个站点常常是同一个出口 IP，并发查询时也只发一次请求。
actor GeolocationCache {
    private let loader: AIRoutingTester.Loader
    private let timeout: TimeInterval
    private var tasks: [String: Task<IPGeolocation?, Never>] = [:]

    init(loader: @escaping AIRoutingTester.Loader, timeout: TimeInterval) {
        self.loader = loader
        self.timeout = timeout
    }

    func lookup(_ ip: String) async -> IPGeolocation? {
        if let task = tasks[ip] { return await task.value }
        let loader = loader
        let url = AIRoutingTester.geolocationEndpoint.appending(path: ip)
        let timeout = timeout
        let task = Task<IPGeolocation?, Never> {
            guard let (data, status) = try? await loader(URLRequest(url: url, timeoutInterval: timeout)),
                  (200..<300).contains(status) else { return nil }
            return try? JSONDecoder().decode(IPGeolocation.self, from: data)
        }
        tasks[ip] = task
        return await task.value
    }
}
