import AppKit
import Foundation
import KongshanCore
import Network
import Observation
import SystemConfiguration

/// 策略组里的一个成员：节点，对另一个策略组 / DIRECT / REJECT 的引用，
/// 或订阅里有、却没导入成节点的名字（内核不支持它的协议或传输方式，如 h2、kcp）。
enum GroupOption: Identifiable, Sendable {
    case node(ProxyNode)
    case reference(String)
    /// 生成配置时这类成员会被丢掉，选了也不生效；以前混在「策略引用」里，用户看不出它其实用不了。
    case unavailable(String)

    var id: String {
        switch self {
        case let .node(node): node.id.uuidString
        case let .reference(name): "ref:\(name)"
        case let .unavailable(name): "missing:\(name)"
        }
    }

    var name: String {
        switch self {
        case let .node(node): node.name
        case let .reference(name), let .unavailable(name): name
        }
    }

    var isAvailable: Bool {
        if case .unavailable = self { return false }
        return true
    }
}

struct TrafficPoint: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let upload: Int64
    let download: Int64

    init(id: UUID = UUID(), timestamp: Date, upload: Int64, download: Int64) {
        self.id = id
        self.timestamp = timestamp
        self.upload = upload
        self.download = download
    }
}

struct LiveLogEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let entry: CoreLogEntry
    /// 结构化解析结果（连接 ID / 主机 / 类别）。
    ///
    /// **必须在入库时解析一次并存下来**，不能在视图里按需解析：日志页按连接聚合与按主机
    /// 搜索都要用它，而这两处都在 view body 里——2000 行 × 每来一条日志重算一次，
    /// 高负载下就是每秒几万次字符串扫描。入库是每行只发生一次的地方。
    let parsed: CoreLogLine

    init(id: UUID = UUID(), entry: CoreLogEntry) {
        self.id = id
        self.entry = entry
        self.parsed = CoreLogLine.parse(entry.message)
    }
}

/// 只放行一次的续体守卫。`NWPathMonitor` 的回调可能连发多次，
/// 重复 resume 同一个 `CheckedContinuation` 会直接 crash。
private final class PathGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.withLock {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}

private final class AppWarningRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (String) -> Void)?

    func install(_ handler: @escaping @Sendable (String) -> Void) {
        lock.withLock { self.handler = handler }
    }

    func send(_ message: String) {
        let handler = lock.withLock { self.handler }
        handler?(message)
    }
}

@MainActor
@Observable
final class AppState {
    /// mixed 与 Clash API 都是 sing-box 内部端口；公开稳定端口由 `LocalTCPRelay` 持有。
    typealias RuntimeFactory = @Sendable (UInt16?) async throws -> RuntimeParameters
    typealias HealthVerifier = @Sendable (ClashAPIClient) async throws -> Void
    typealias ClashClientFactory = @Sendable (URL, String) -> ClashAPIClient
    typealias NowProvider = @Sendable () -> Date
    typealias ExitDiagnosticsProvider = @Sendable (String) async throws -> ExitDiagnosticsReport
    typealias SiteProbeProvider = @Sendable () async -> [SiteProbeResult]
    /// (kongshan 本地代理端口，未运行为 nil, 每测完一个站点的回调) → 「AI 分流测试」逐站结果。
    typealias AIRoutingProvider = @Sendable (UInt16?, @escaping @Sendable (Int, AIRoutingSiteResult) async -> Void) async -> Void
    /// (节点地址, 端口, 直连解析节点域名用的 DNS) → 握手延迟。
    typealias TCPPingProvider = @Sendable (String, Int, [String]) async -> DelayResult
    /// (样本节点地址, 端口, 直连 DNS) → 网关会替目标完成握手时的原因（见 `TCPPinger.gatewayInterception`）。
    typealias GatewayInterceptionProbe = @Sendable (String, Int, [String]) async -> String?
    private static let delayPublishBatchSize = 24
    /// 测延迟内核是独立进程、不和正常上网抢，可以比借主内核时（16）开得更宽。
    private static let bulkURLTestConcurrency = 32
    /// 同一台服务器同时最多测几个。机场节点多是中转：真实订阅 356 个节点只有 6 个入口，一台挂 89 个，
    /// 一起压上去会被限流成假超时。iMac 实测（10-30，363 个节点）：不限 195 个成功 / 42 秒，每台 4 个 约 290 / 58 秒，
    /// 每台 2 个 324 / 71 秒；批量里失败的节点逐个单测 12/15 能通。宁可慢一点也不给假超时。
    static let urlTestPerServerConcurrency = 2
    /// 真实延迟含代理握手，跨境多跳节点 1～2 秒很常见；4 秒以内都算活着。
    private static let bulkURLTestTimeoutMilliseconds = 4_000
    /// 入参是要排除的地址（TUN 自身），返回探测到的内网 DNS 快照。
    typealias LANResolverProbing = @Sendable (Set<String>) async -> LANResolverSnapshot

    enum Status: Equatable {
        case off
        case starting
        case on
        case stopping
        case failed(String)
    }

    private enum DashboardMonitorConsumer: Hashable {
        case dashboard
        case menuBar
    }

    private enum TUNBackend {
        case helper
        case fallback
    }

    private struct PendingRoutingApplication {
        var settings: RoutingSettings
        var operation: String
        var continuations: [CheckedContinuation<Bool, Never>]
    }

    var status: Status = .off
    var nodes: [ProxyNode] = [] {
        didSet {
            nodesRevision &+= 1
            rebuildOutboundTagIndexIfNeeded(old: oldValue)
        }
    }

    /// 当前配置节点的派生数据：节点或生效配置变了才重建。
    ///
    /// 真机 2026-10-08 开 TUN 后 CPU 采样：主线程在代理页左列给每个策略组算副标题，
    /// 每次都把全部节点重新筛一遍「套餐信息」（每个节点名跑一次正则）。几十个策略组 × 462 个节点，
    /// 测延迟回填一批、状态变一次就整套重算，界面跟着卡。
    struct NodeCatalog {
        let activeNodes: [ProxyNode]
        let testable: [ProxyNode]
        let testableByName: [String: ProxyNode]
        let infoNames: Set<String>
        /// 「未列成员 = 全部节点」的组共用这一份选项，不必每次求值都对数百个节点重新 map。
        let allTestableOptions: [GroupOption]
        /// 节点名解析（国旗、倍率等）：每次解析都要做小写化、关键词匹配和三个正则，
        /// 代理页每行渲染、测延迟每批回填都会重算，按节点缓存。
        let metadataByNodeID: [UUID: NodeNameMetadata]
    }

    /// 代理页的浏览位置。页面每次切回来都会重建，`@State` 留不住：
    /// 用户反馈选完节点切走再回来总是回到列表顶部。只是界面记忆，不持久化、不参与观察。
    @ObservationIgnored var proxyPageGroupName: String?
    /// 每个策略组里用户最后点过的成员名；没点过时回到正在使用的那个。
    @ObservationIgnored var proxyPageClickedMember: [String: String] = [:]

    @ObservationIgnored private var nodesRevision = 0
    /// 每个订阅的可用节点数（去掉套餐信息条目）。`configItems` 是计算属性，配置页每行、生效名、
    /// 当前配置卡都会读，原先每读一次就把全部节点按名字关键词筛一遍（2026-11-09 切页采样占主线程约 3%）。
    @ObservationIgnored private var sourceNodeCountCache: (revision: Int, counts: [UUID: Int])?
    @ObservationIgnored private var nodeCatalogCache: (revision: Int, configID: UUID?, catalog: NodeCatalog)?
    @ObservationIgnored private var discoveredGroupsRevision = 0
    @ObservationIgnored private var primaryGroupNameCache: (revision: Int, configID: UUID?, name: String?)?

    /// 读 `nodes` 与 `activeConfigID` 照常登记观察，只把筛选结果缓存起来。
    var nodeCatalog: NodeCatalog {
        let currentNodes = nodes
        let configID = activeConfigID
        if let cached = nodeCatalogCache, cached.revision == nodesRevision, cached.configID == configID {
            return cached.catalog
        }
        let active: [ProxyNode]
        if let configID {
            active = configID == Self.localConfigID
                ? currentNodes.filter { $0.sourceID == nil }
                : currentNodes.filter { $0.sourceID == configID }
        } else {
            active = []
        }
        var testable: [ProxyNode] = []
        var infoNames = Set<String>()
        for node in active {
            if node.isSubscriptionInfo { infoNames.insert(node.name) } else { testable.append(node) }
        }
        let catalog = NodeCatalog(
            activeNodes: active,
            testable: testable,
            testableByName: Dictionary(testable.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }),
            infoNames: infoNames,
            allTestableOptions: testable.map(GroupOption.node),
            metadataByNodeID: Dictionary(testable.map { ($0.id, NodeNameMetadata.parse($0.name)) },
                                         uniquingKeysWith: { first, _ in first })
        )
        nodeCatalogCache = (nodesRevision, configID, catalog)
        return catalog
    }

    /// 出站 tag → 节点名。连接页每行都要把内核回报的 `node-<uuid>` 翻成人看得懂的名字。
    ///
    /// P2：这张表原先写在 `ConnectionsView.body` 里，连接页开着时**每秒重建一次**——
    /// 而 `nodes` 几乎不变。机场订阅带两三百个节点时，等于每秒几百次 `outboundTag`
    /// 加一次建字典，纯白工。改成跟着 `nodes` 变化重建。
    @ObservationIgnored private(set) var outboundTagToNodeName: [String: String] = [:]

    private func rebuildOutboundTagIndexIfNeeded(old: [ProxyNode]) {
        // 订阅自动刷新会整表赋值，但内容常常一模一样；先比一遍省掉重建。
        guard old.count != nodes.count
            || !zip(old, nodes).allSatisfy({ $0.id == $1.id && $0.name == $1.name }) else { return }
        outboundTagToNodeName = Dictionary(
            nodes.map { (ConfigGenerator.outboundTag(for: $0), $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
    }
    var subscriptions: [SubscriptionSource] = []
    var selectedNodeID: UUID?
    var delays: [UUID: Int?] = [:]
    var mixedPort: UInt16?
    var testURLString = "http://www.gstatic.com/generate_204"
    var speedTestMethod: SpeedTestMethod = .urlTest
    var errorMessage: String?
    var warnings: [String] = []
    private(set) var runtimeEvents: [RuntimeEvent] = []
    var isReady = false
    var routingSettings = RoutingSettings.defaults
    var preferredMode: ProxyMode = .systemProxy
    private(set) var outboundMode: OutboundMode = .rule
    /// 生效中的接管方式，两者可同时存在。
    private(set) var activeModes: Set<ProxyMode> = []

    /// 兼容旧调用点：同时开启时以 TUN 为主（它决定内核是否以 root 运行）。
    var activeMode: ProxyMode? {
        if activeModes.contains(.tun) { return .tun }
        return activeModes.contains(.systemProxy) ? .systemProxy : nil
    }
    var tunSettings: TunSettings = .defaults
    var dnsSettings: DNSSettings = .defaults
    private(set) var subscriptionUpdateSettings = SubscriptionUpdateSettings.defaults
    private(set) var ruleSetSettings = RuleSetSettings.defaults
    private(set) var isUpdatingRuleSets = false
    private(set) var nextSubscriptionUpdateAt: Date?
    private(set) var loginItemStatus: LoginItemStatus = .notRegistered
    /// 开机自启后自动恢复上次接管。默认关闭：它会在无人看屏幕时改动系统网络设置，
    /// 必须是用户显式打开的。
    var autoRestoreOnLaunch = false
    @ObservationIgnored private var lastActiveModes: [ProxyMode] = []
    private(set) var uploadRate: Int64 = 0
    private(set) var downloadRate: Int64 = 0
    private(set) var activeConnectionCount = 0
    private(set) var coreMemory: UInt64 = 0
    /// 内核版本号（如 `1.14.4-xhttp`，不带「sing-box」前缀）。运行时取内核 /version，没运行时用内置内核的版本。
    private(set) var coreVersion = "—"
    /// 内置内核自报的版本（启动时跑一次 `sing-box version`）。启停代理时 `coreVersion` 回落到它，
    /// 不能回到「—」：原先关一次代理，设置页「内核」就一直显示「—」到下次重开 App（2026-11-12 用户截图）。
    @ObservationIgnored private var bundledCoreVersion: String?
    private(set) var isCheckingKernelUpdate = false
    /// 连接监控页的实时连接列表（仅该页可见时才轮询）。
    private(set) var connections: [ConnectionLiveDetail] = []
    @ObservationIgnored private var connectionsTask: Task<Void, Never>?
    @ObservationIgnored private var connectionRateTracker = ConnectionRateTracker()
    private(set) var runtimeStartedAt: Date?
    private(set) var trafficHistory: [TrafficPoint] = []
    /// 最近一小时的分钟级流量，只在仪表盘可见时发布（见 `TrafficMinuteAccumulator`）。
    private(set) var trafficMinutes: [TrafficMinute] = []
    @ObservationIgnored private var trafficMinuteAccumulator = TrafficMinuteAccumulator()
    /// 与 `trafficHistory` 同节奏、但不管仪表盘开没开都在攒的近四分钟点：打开仪表盘时直接拿来铺图，
    /// 不必再从空白等几分钟。不进 Observation。
    @ObservationIgnored private var recentTrafficPoints: [TrafficPoint] = []
    @ObservationIgnored private var recentTrafficSampleCount = 0
    @ObservationIgnored private var dashboardMetrics = DashboardMetricsCoordinator()
    /// 本次接管会话的累计流量。跨内核重启连续，停止接管时归零。
    /// 见 `SessionTrafficAccumulator` —— 数据源必须是内核的权威累计量，不能靠速率积分。
    private(set) var sessionUpload: Int64 = 0
    private(set) var sessionDownload: Int64 = 0
    var sessionTotal: Int64 { sessionUpload + sessionDownload }
    @ObservationIgnored private var sessionTraffic = SessionTrafficAccumulator()
    private(set) var liveLogs: [LiveLogEntry] = []
    private(set) var logLevel: CoreLogLevel = .info
    private(set) var diagnosticModeEndsAt: Date?
    @ObservationIgnored private var diagnosticModeTask: Task<Void, Never>?
    private(set) var isApplyingRouting = false
    private(set) var exitDiagnostics: ExitDiagnosticsReport?
    private(set) var exitDiagnosticsError: String?
    private(set) var isRefreshingExitDiagnostics = false
    /// 切换节点后、拿到新出口之前为 true：面板上的 IP 还是切换前的，界面据此标「切换前」。
    private(set) var exitDiagnosticsIsStale = false
    /// 每次切换主节点加一。探测途中又切换了，旧结果不能当新出口用。
    @ObservationIgnored private var exitSelectionGeneration = 0
    /// 探测进行中又有人要求刷新：记下来，这次结束后再测一次，不吞掉。
    @ObservationIgnored private var exitRefreshRequestedWhileBusy = false
    /// 切换节点后的退避重试，见 `scheduleExitRefreshAfterSwitch`。
    @ObservationIgnored private var exitRetryTask: Task<Void, Never>?

    /// 站点可达性自测的结果。与出口 IP 分开存：出口信息回答"这是个什么 IP"，
    /// 这里回答"这个 IP 现在到底能不能用"——后者才是用户真正要的答案。
    private(set) var siteProbes: [SiteProbeResult] = []
    private(set) var siteProbesCheckedAt: Date?
    private(set) var isProbingSites = false
    /// 「AI 分流测试」：按站点名存，界面按 `AIRoutingSite.defaultSites` 的顺序取；检测中还没回来的站点没有条目。
    private(set) var aiRoutingResults: [String: AIRoutingSiteResult] = [:]
    private(set) var aiRoutingCheckedAt: Date?
    private(set) var isTestingAIRouting = false
    /// 上一次检测是否经 kongshan 接管（false 表示代理没开，按系统当前网络测的）。
    private(set) var aiRoutingViaProxy = false
    /// 切换主节点 / 配置 / 出站模式后，已有 AI 分流结果标为「切换前」。
    private(set) var aiRoutingIsStale = false
    @ObservationIgnored private var aiRoutingTask: Task<Void, Never>?
    /// 其他网络位置仍有待还原代理/DNS 时的汇总提示（供菜单栏面板轻提示）。
    private(set) var pendingOtherLocationTakeoverSummary = ""
    /// 剪贴板写入闭包：测试注入内存捕获，避免污染宿主机真实剪贴板。
    @ObservationIgnored var copyToPasteboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    /// 订阅到期 / 流量告警本会话去重集合。
    @ObservationIgnored private var subscriptionHealthNotedKeys: Set<String> = []
    /// 订阅规则集到期自动重试的连续失败次数，用于指数退避（防断网时每 60 秒死循环）。
    @ObservationIgnored private var ruleSetExpiryRetryCount = 0
    /// 活跃接管方式的可读摘要（供连接页等视图使用，避免单开 TUN 时误写「系统代理运行中」）。
    var activeModesSummaryText: String {
        guard status == .on else { return "代理未开启" }
        let hasSystem = activeModes.contains(.systemProxy)
        let hasTUN = activeModes.contains(.tun)
        switch (hasSystem, hasTUN) {
        case (true, true): return "系统代理 + TUN 运行中"
        case (false, true): return "TUN 运行中"
        case (true, false): return "系统代理运行中"
        case (false, false): return "内核运行中"
        }
    }
    private(set) var isTestingAllDelays = false
    private(set) var speedTestProgress = SpeedTestProgress()
    @ObservationIgnored private var speedTestTask: Task<Void, Never>?
    /// 各订阅自带的策略组（来自 Clash 的 proxy-groups），键为订阅 ID。
    var discoveredPolicyGroups: [UUID: [PolicyGroup]] = [:] {
        didSet { discoveredGroupsRevision &+= 1 }
    }
    /// 各订阅自带的分流规则（Clash 的 rules:），键为订阅 ID。
    var discoveredRules: [UUID: [SubscriptionRule]] = [:] {
        didSet { discoveredRulesRevision &+= 1 }
    }
    @ObservationIgnored private var discoveredRulesRevision = 0
    @ObservationIgnored private var subscriptionRulesCache: (revision: Int, configID: UUID, rules: [SubscriptionRule])?
    /// 各订阅的 rule-providers（被 RULE-SET 引用、且形态受支持的），键为订阅 ID。
    var discoveredRuleProviders: [UUID: [SubscriptionRuleProvider]] = [:]
    /// 各订阅 `MATCH` 的目标（策略组名 / DIRECT / REJECT），键为订阅 ID。
    var discoveredMatchTargets: [UUID: String] = [:]
    /// 各订阅已下载到本地的规则集（规则集名 → 文件与条目数），供规则页显示与命中测试。不含占位。
    private(set) var subscriptionRuleSetCache: [UUID: [String: PreparedSubscriptionRuleSet]] = [:]
    /// 正在后台下载规则集的订阅。
    private(set) var ruleSetDownloadingSources: Set<UUID> = []
    /// 当前生效的配置（订阅）ID。同一时刻只有一个配置生效——这是 Stash 式的心智模型：
    /// 一个机场 = 一个配置文件，切换后其节点/策略/规则整套替换。
    /// `localConfigID` 代表「本地自建节点」这个特殊配置。
    var activeConfigID: UUID?

    /// 手动自建节点归属的伪配置 ID。
    static let localConfigID = UUID(uuidString: "10CA110C-0000-0000-0000-000000000001")!

    /// 当前生效配置里的节点。订阅配置→该订阅的节点；本地配置→自建节点。
    var activeConfigNodes: [ProxyNode] {
        nodeCatalog.activeNodes
    }

    /// 可测延迟/可选择的节点：当前配置里排除机场塞进来的套餐信息条目。
    var testableNodes: [ProxyNode] {
        nodeCatalog.testable
    }

    /// 当前配置自带的策略组（带真实成员）。本地配置没有，返回空。
    var activeConfigPolicyGroups: [PolicyGroup] {
        guard let activeConfigID, activeConfigID != Self.localConfigID else { return [] }
        return discoveredPolicyGroups[activeConfigID] ?? []
    }

    /// 当前配置自带的分流规则（只读展示 + 写入运行配置）。
    ///
    /// 去重结果按 `discoveredRules` 的修改次数缓存：订阅规则常有三千多条，规则页每次求值
    /// （含搜索框每敲一个字）都重新去重一遍是白工。读 `discoveredRules` 照常登记观察。
    var subscriptionRules: [SubscriptionRule] {
        guard let activeConfigID, activeConfigID != Self.localConfigID else { return [] }
        let source = discoveredRules[activeConfigID] ?? []
        if let cached = subscriptionRulesCache, cached.revision == discoveredRulesRevision, cached.configID == activeConfigID {
            return cached.rules
        }
        var seen = Set<String>()
        let rules = source.filter { seen.insert($0.id).inserted }
        subscriptionRulesCache = (discoveredRulesRevision, activeConfigID, rules)
        return rules
    }

    /// 当前配置的 rule-providers。
    var activeRuleProviders: [SubscriptionRuleProvider] {
        guard let activeConfigID, activeConfigID != Self.localConfigID else { return [] }
        return discoveredRuleProviders[activeConfigID] ?? []
    }

    /// 当前配置 `MATCH` 的目标。
    var activeMatchTarget: String? {
        guard let activeConfigID, activeConfigID != Self.localConfigID else { return nil }
        return discoveredMatchTargets[activeConfigID]
    }

    /// 当前配置已下载到本地的规则集。
    var activeSubscriptionRuleSets: [String: PreparedSubscriptionRuleSet] {
        guard let activeConfigID else { return [:] }
        return subscriptionRuleSetCache[activeConfigID] ?? [:]
    }

    var isDownloadingActiveRuleSets: Bool {
        activeConfigID.map(ruleSetDownloadingSources.contains) ?? false
    }

    /// 只有这些内容会进入当前运行配置。其它订阅的节点、用量和更新时间变化都不该重启内核。
    private struct ActiveRuntimeContent: Equatable {
        let id: UUID?
        let nodes: [ProxyNode]
        /// 策略组只比名字、类型与成员。订阅每次解析都给策略组发新的随机 ID（`PolicyGroup(name:)`），
        /// 连 ID 一起比，内容没变也判成「变了」：每次刷新当前订阅（含定时更新、离线退回缓存）都重载一次内核、
        /// 断开全部连接。生成配置用的是组名，不用 ID。
        let policyGroups: [GroupShape]
        let rules: [SubscriptionRule]
        let ruleProviders: [SubscriptionRuleProvider]
        let matchTarget: String?

        struct GroupShape: Equatable {
            let name: String
            let kind: PolicyGroup.Kind
            let members: [String]
        }
    }

    private var activeRuntimeContent: ActiveRuntimeContent {
        ActiveRuntimeContent(
            id: activeConfigID,
            nodes: activeConfigNodes,
            policyGroups: activeConfigPolicyGroups.map { .init(name: $0.name, kind: $0.kind, members: $0.members) },
            rules: subscriptionRules,
            ruleProviders: activeRuleProviders,
            matchTarget: activeMatchTarget
        )
    }

    /// 配置页展示用的一项配置。
    struct ConfigItem: Identifiable, Sendable {
        let id: UUID
        let name: String
        let nodeCount: Int
        let isLocal: Bool
        let usage: SubscriptionUsage?
        let lastUpdatedAt: Date?
        let autoUpdate: Bool
    }

    struct RunningApp: Identifiable, Hashable {
        var id: String { processName }
        let name: String
        let processName: String
    }

    var runningApplications: [RunningApp] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { application in
            guard !application.isTerminated,
                  application.activationPolicy != .prohibited,
                  let processName = application.executableURL?.lastPathComponent,
                  !processName.isEmpty,
                  seen.insert(processName).inserted else { return nil }
            return RunningApp(name: application.localizedName ?? processName, processName: processName)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var processRules: [CustomRouteRule] {
        routingSettings.customRules.filter { $0.type == .processName }
    }

    var forcedProxyRules: [CustomRouteRule] {
        routingSettings.customRules
            .filter { $0.action == .proxy && ($0.type == .domainSuffix || $0.type == .ipCIDR) }
            .sorted { $0.order < $1.order }
    }

    var sshProxyTargets: [SSHProxyTarget] {
        routingSettings.sshProxyTargets
    }

    /// 全部配置：每个订阅一项，另有自建节点时追加「本地节点」。
    private var sourceNodeCounts: [UUID: Int] {
        let currentNodes = nodes   // 照常登记对 nodes 的观察
        if let cached = sourceNodeCountCache, cached.revision == nodesRevision { return cached.counts }
        var counts: [UUID: Int] = [:]
        for node in currentNodes where !node.isSubscriptionInfo {
            if let id = node.sourceID { counts[id, default: 0] += 1 }
        }
        sourceNodeCountCache = (nodesRevision, counts)
        return counts
    }

    var configItems: [ConfigItem] {
        let counts = sourceNodeCounts
        var items = subscriptions.map { source in
            ConfigItem(
                id: source.id,
                name: source.name,
                nodeCount: counts[source.id] ?? 0,
                isLocal: false,
                usage: source.usage,
                lastUpdatedAt: source.lastUpdatedAt,
                autoUpdate: source.autoUpdate
            )
        }
        if !manualNodes.isEmpty {
            items.append(ConfigItem(
                id: Self.localConfigID,
                name: "本地节点",
                nodeCount: manualNodes.count,
                isLocal: true,
                usage: nil,
                lastUpdatedAt: nil,
                autoUpdate: false
            ))
        }
        return items
    }

    /// 切换生效配置。组选择与延迟按节点归属，换配置即清空；运行中则用新配置热重载。
    func setActiveConfig(_ id: UUID) async {
        guard !isBusy, id != activeConfigID, configItems.contains(where: { $0.id == id }) else { return }
        cancelDelayTests()
        cancelAIRoutingTest()
        let previousConfigID = activeConfigID
        let previousGroupSelections = groupSelections
        let previousGroupSelectedNodeIDs = groupSelectedNodeIDs
        let previousSelectedNodeID = selectedNodeID
        let previousDelays = delays
        let previousMemory = configSelectionMemory

        // 离开前把当前配置的选择记一笔，切回来时才复原得了。
        if let previousConfigID {
            configSelectionMemory[previousConfigID] = ConfigSelectionMemory(
                nodeID: previousSelectedNodeID,
                groupSelections: previousGroupSelections
            )
        }

        activeConfigID = id
        ruleSetExpiryRetryCount = 0
        // 复原这个配置上次的选择；没记过就是空的，跟旧行为一致。
        let remembered = configSelectionMemory[id]
        groupSelections = remembered?.groupSelections ?? [:]
        groupSelectedNodeIDs = [:]
        selectedNodeID = remembered?.nodeID
        delays = [:]
        if aiRoutingCheckedAt != nil { aiRoutingIsStale = true }
        // 记住的节点可能已经被订阅更新删掉了——`selectFirstNodeIfNeeded` 会兜底选第一个。
        // 记住的策略组成员同理：`resolvedGroupDefaults()` 解析不到的会丢弃。
        selectFirstNodeIfNeeded()
        guard await hotReloadAfterNodeChange() else {
            // 热重载会把内核回滚到旧配置；UI 与持久化状态也必须同步回滚，
            // 否则界面显示新机场、实际流量仍走旧机场，下一次启动还会继续错位。
            activeConfigID = previousConfigID
            groupSelections = previousGroupSelections
            groupSelectedNodeIDs = previousGroupSelectedNodeIDs
            selectedNodeID = previousSelectedNodeID
            delays = previousDelays
            configSelectionMemory = previousMemory
            try? await persistSettings()
            return
        }
        do {
            try await persistSettings()
        } catch {
            appendWarning("当前配置已切换，但保存失败：\(error.localizedDescription)")
        }
        // 换走的配置的规则集失败告警不再相关（它的规则集已不在用）。
        if let previousConfigID { clearWarnings(withPrefix: ruleSetWarningPrefix(for: previousConfigID)) }
        downloadMissingRuleSets(for: id)
        rescheduleRuleSetExpiryTimer()
    }

    /// 没有生效配置或它已消失时，挑一个可用配置顶上。
    private func ensureActiveConfig() {
        if let activeConfigID, configItems.contains(where: { $0.id == activeConfigID }) { return }
        activeConfigID = configItems.first?.id
        selectFirstNodeIfNeeded()
    }

    /// 仅供离屏渲染自查使用。
    var snapshotSourceID: UUID?

    /// 仅供离屏渲染自查：摆出一屏活跃连接。
    ///
    /// 连接页此前从未进过快照，空态渲染出来只有一句"暂无活跃连接"——表格的列宽、
    /// 长域名截断、链路标签换行这些真正会塌的地方一个都没覆盖到。
    func applyConnectionsSnapshotFixture() {
        let now = Date()
        let rows: [(String, String?, String, [String], String, Int64, Int64, Int64, Int64)] = [
            ("api.anthropic.com", "Claude", "RuleSet(ai)", ["mixed-in", "🤖 AI 服务", "🇭🇰 香港 IEPL 01"],
             "tcp", 4_812_004, 61_240_880, 128_400, 1_940_000),
            ("chatgpt.com", "Code Helper (Renderer)", "RuleSet(ai)", ["mixed-in", "🤖 AI 服务", "🇭🇰 香港 IEPL 01"],
             "tcp", 962_100, 14_002_330, 41_200, 610_000),
            ("registry.npmjs.org", "node", "RuleSet(developer)", ["mixed-in", "💻 开发者服务", "🇯🇵 东京 BGP"],
             "tcp", 88_400, 240_881_002, 12_000, 8_420_000),
            ("very-long-subdomain.assets.cdn.example-company-network.com", "Safari",
             "DomainSuffix(example-company-network.com)", ["mixed-in", "🐟 漏网之鱼", "🇺🇸 洛杉矶 CN2"],
             "tcp", 12_004, 1_204_880, 900, 74_000),
            ("mtalk.google.com", nil, "RuleSet(proxy)", ["mixed-in", "🚀 节点选择", "🇸🇬 新加坡 01"],
             "tcp", 4_200, 9_880, 0, 0),
            ("stun.l.google.com", "FaceTime", "RuleSet(proxy)", ["mixed-in", "🚀 节点选择", "🇸🇬 新加坡 01"],
             "udp", 620_400, 4_881_200, 88_000, 402_000),
            ("weather-data.apple.com", "weatherd", "RuleSet(apple)", ["mixed-in", "🎯 全球直连", "direct"],
             "tcp", 8_800, 122_400, 0, 4_100)
        ]
        connections = rows.enumerated().map { index, row in
            let (host, process, rule, chains, network, upload, download, upRate, downRate) = row
            // 与 sing-box 1.13 真实下发的一致：只有 `processPath`（带「 (用户)」后缀）与 `type`，没有 `process`。
            var meta: [String: Any] = ["host": host, "network": network, "type": "tun/tun-in"]
            if let process { meta["processPath"] = "/Applications/\(process).app/Contents/MacOS/\(process) (user)" }
            return ConnectionLiveDetail(
                connection: ConnectionDetail(payload: [
                    "id": "snapshot-\(index)",
                    "metadata": meta,
                    "rule": rule,
                    "rulePayload": "",
                    "chains": Array(chains.reversed()),
                    "upload": upload,
                    "download": download,
                    "start": ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(index * 47 + 12)))
                ]),
                uploadRate: upRate,
                downloadRate: downRate
            )
        }
        activeConnectionCount = connections.count
    }

    /// 仅供离屏渲染自查：摆出订阅规则集的下载状态（条数、未下载）。
    func applyRuleSetSnapshotFixture(_ sets: [String: PreparedSubscriptionRuleSet], for sourceID: UUID) {
        subscriptionRuleSetCache[sourceID] = sets
    }

    /// 仅供离屏渲染自查：摆出一份"出口已检测 + 自测跑过 + 有 Cloudflare 挑战"的现场。
    /// 挑战那一条是重点——这一页存在的理由就是把它跟"节点不通"区分开。
    func applyExitAnalysisSnapshotFixture() {
        exitDiagnostics = ExitDiagnosticsReport(
            exit: ExitIPInfo(
                ip: "203.0.113.23",
                country: "Japan",
                city: "Tokyo",
                organization: "Example Hosting Inc."
            ),
            resolvers: [
                DNSResolverInfo(
                    ip: "223.5.5.5",
                    country: "China",
                    city: "Hangzhou",
                    organization: "Alibaba Cloud",
                    isMullvadDNS: false
                ),
                DNSResolverInfo(
                    ip: "8.8.8.8",
                    country: "United States",
                    city: nil,
                    organization: "Google LLC",
                    isMullvadDNS: false
                )
            ],
            dns: DNSLeakAssessment(
                status: .clear,
                detail: "解析器与出口在同一地区，未发现把查询送回本地 ISP 的迹象。"
            ),
            reputation: IPReputationInfo(
                ip: "203.0.113.23",
                asn: 64500,
                asOrganization: "Example Hosting Inc.",
                fraudScore: 57,
                isResidential: false,
                isBroadcast: true
            ),
            checkedAt: Date(timeIntervalSince1970: 1_820_000_000)
        )
        let targets = SiteReachabilityProbe.defaultTargets
        siteProbes = [
            SiteProbeResult(target: targets[0], outcome: .challenged(statusCode: 403, mitigation: "challenge"), elapsedMilliseconds: 186),
            SiteProbeResult(target: targets[1], outcome: .challenged(statusCode: 403, mitigation: "challenge"), elapsedMilliseconds: 174),
            SiteProbeResult(target: targets[2], outcome: .ok(statusCode: 204), elapsedMilliseconds: 168),
            SiteProbeResult(target: targets[3], outcome: .ok(statusCode: 200), elapsedMilliseconds: 612)
        ]
        siteProbesCheckedAt = Date(timeIntervalSince1970: 1_820_000_000)
        applyAIRoutingSnapshotFixture()
    }

    /// 快照用的「AI 分流测试」结果：只用文档保留地址与示例机构名（公开仓库不带真实出口）。
    func applyAIRoutingSnapshotFixture() {
        let v4 = IPGeolocation(country: "Singapore", city: "Singapore", organization: "Example Networks")
        let v6 = IPGeolocation(country: "Singapore", city: "Singapore", organization: "Example Assets")
        func trace(_ ip: String) -> CloudflareTrace {
            CloudflareTrace(ip: ip, loc: "SG", colo: "SIN", http: "http/2", tls: "TLSv1.3", warp: "off")
        }
        func ok(_ domain: String, _ ip: String, _ geo: IPGeolocation, _ ms: Int) -> AIRoutingDomainResult {
            AIRoutingDomainResult(domain: domain, outcome: .success(trace: trace(ip), geolocation: geo), latencyMilliseconds: ms)
        }
        let sites = AIRoutingSite.defaultSites
        let rows: [AIRoutingSiteResult] = [
            AIRoutingSiteResult(site: sites[0], domains: [ok("chatgpt.com", "203.0.113.37", v4, 70)]),
            AIRoutingSiteResult(site: sites[1], domains: [ok("sora.com", "203.0.113.37", v4, 81)]),
            AIRoutingSiteResult(site: sites[2], domains: [ok("openai.com", "203.0.113.37", v4, 337)]),
            AIRoutingSiteResult(site: sites[3], domains: [
                ok("claude.ai", "2001:db8:4005:b87e:eec0:4c06:d548:cc45", v6, 340),
                ok("claude.com", "2001:db8:4005:3c29:547d:5a0e:681b:23e6", v6, 323)
            ]),
            AIRoutingSiteResult(site: sites[4], domains: [ok("grok.com", "203.0.113.37", v4, 69)]),
            AIRoutingSiteResult(site: sites[5], domains: [ok("anthropic.com", "2001:db8:4005:df5d:484e:40ee:6d72:9abb", v6, 285)]),
            AIRoutingSiteResult(site: sites[6], domains: [
                AIRoutingDomainResult(domain: "www.perplexity.ai", outcome: .failure("超时"), latencyMilliseconds: nil)
            ])
        ]
        aiRoutingResults = Dictionary(uniqueKeysWithValues: rows.map { ($0.site.name, $0) })
        aiRoutingViaProxy = true
        aiRoutingCheckedAt = Date(timeIntervalSince1970: 1_820_000_000)
    }

    @ObservationIgnored private let storage: Storage
    @ObservationIgnored private let subscriptionService: SubscriptionService
    @ObservationIgnored private let ruleSetService: RuleSetService
    @ObservationIgnored private let subscriptionRuleSetService: SubscriptionRuleSetService
    /// 每个订阅至多一个进行中的规则集下载。期间 providers 变了或被要求强制重下的，记下来完成后再跑一次。
    @ObservationIgnored private var ruleSetDownloads: [UUID: RuleSetDownload] = [:]
    @ObservationIgnored private var pendingRuleSetDownloads: [UUID: Bool] = [:]
    /// 当前配置的规则集到期就后台重下（内核运行时才动手）。
    @ObservationIgnored private var ruleSetExpiryTimer: Task<Void, Never>?

    private struct RuleSetDownload {
        let providers: [SubscriptionRuleProvider]
        let task: Task<SubscriptionRuleSetService.Result, Never>
    }
    @ObservationIgnored private let systemProxyManager: SystemProxyManager
    @ObservationIgnored private let proxyRelay: any LocalTCPRelaying
    @ObservationIgnored private let sshProxyConfigManager: any SSHProxyConfigManaging
    @ObservationIgnored private let systemDNSManager: SystemDNSManager
    /// 网络路径监听（切 Wi-Fi / 插网线 / 新服务出现时补挂代理与 DNS）。事件驱动，非轮询。
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pathChangeTask: Task<Void, Never>?
    /// 上一次记录的物理网络指纹，用于判断"网络是否真的换了"（而不是信号抖动）。
    @ObservationIgnored private var lastNetworkSignature: String?
    /// 通知观察者令牌。交给独立持有者统一摘除，见 `NotificationObserverBag`。
    @ObservationIgnored private let observerBag = NotificationObserverBag()
    /// 窗口内容是否真的在屏幕上。
    ///
    /// SwiftUI 的 onAppear/onDisappear 只反映"页面还在导航栈里"：App 被切到后台、
    /// 窗口被完全遮挡、最小化，全都不会触发。而 `@Observable` 的写入**不做等值判断**，
    /// 每秒往仪表盘/连接列表写一次就失效整棵视图图，AppKit 照样跑完整的布局与
    /// CoreAnimation 提交——实机出现过后台空闲烧 50% CPU 持续 178 秒
    /// （栈里 96 层 `_layoutSubtreeWithOldSize`，业务帧一个都没有）。
    ///
    /// 只挡"没人看的视图状态"，不挡数据流本身：会话累计量与连接速率跟踪都要
    /// 连续采样才算得准，两者不受此标志影响。
    @ObservationIgnored private var windowContentIsVisible = true
    @ObservationIgnored private var networkPathIsAvailable = true
    @ObservationIgnored private var latestConnectionSnapshot: ConnectionSnapshot?
    /// 主窗口当前停在哪个页面。**只为归因存在**，不参与任何渲染，故 ObservationIgnored。
    /// 2026-09-01 那次 21 小时 CPU 异常里，记录只说得出「主线程 96%、窗口可见」，
    /// 说不出是哪个页面在渲染，于是无法进一步定位。
    @ObservationIgnored private var visiblePageTitle: String?

    /// 由主窗口在页面切换时调用。窗口关闭时传 nil。
    /// 由主窗口消费的一次性跳转请求。空态里的「前往配置页」这类按钮不持有侧栏 selection，
    /// 只能在这里挂个号；`MainWindowView` 看到就切页并清掉。
    var requestedPage: SidebarPage?

    func requestPage(_ page: SidebarPage) {
        requestedPage = page
    }

    /// 主窗口最后停留的页面。关窗时窗口内容会被卸下（见 `MainWindowContentHost`），
    /// 重新打开时从这里接着显示，而不是每次回到仪表盘。只是界面记忆，不参与观察。
    @ObservationIgnored var lastMainWindowPage: SidebarPage = .dashboard

    func noteVisiblePage(_ title: String?) {
        visiblePageTitle = title
    }
    /// 是否监听系统事件（网络路径、睡眠唤醒）。测试夹具以 automaticallyInitialize=false
    /// 构建，不该有后台监听扰动断言的命令序列，因此跟随该标志。
    @ObservationIgnored private let monitorsSystemEvents: Bool
    @ObservationIgnored private let singBoxProcess: SingBoxProcess
    @ObservationIgnored private let processExitMonitor: any ProcessExitMonitoring
    @ObservationIgnored private let privilegedLauncher: any PrivilegedLaunching
    @ObservationIgnored private let runtimeFactory: RuntimeFactory
    @ObservationIgnored private let healthVerifier: HealthVerifier
    @ObservationIgnored private let clashClientFactory: ClashClientFactory
    @ObservationIgnored private let now: NowProvider
    var currentDate: Date { now() }
    @ObservationIgnored private let exitDiagnosticsProvider: ExitDiagnosticsProvider
    @ObservationIgnored private let siteProbeProvider: SiteProbeProvider
    @ObservationIgnored private let aiRoutingProvider: AIRoutingProvider
    @ObservationIgnored private let tcpPingProvider: TCPPingProvider
    @ObservationIgnored private let gatewayInterceptionProbe: GatewayInterceptionProbe
    @ObservationIgnored private let urlDelayTester: any URLDelayTesting
    @ObservationIgnored private let kernelLogStore: KernelLogStore
    @ObservationIgnored private let subscriptionUpdateScheduler: SubscriptionUpdateScheduler
    @ObservationIgnored private let notificationSender: any NotificationSending
    /// 告警的取证存档。**与 `runtimeEvents` 分开是刻意的**：后者会被消息页「全部清除」
    /// 整体抹掉，而 2026-09-01 的排查正是因此丢掉了 99.8% 的 CPU 异常证据。
    @ObservationIgnored private let diagnosticsJournal: DiagnosticsJournal
    /// 通知去重：同一标题在冷却期内只提醒一次。CPU 异常的中途报告本身是指数退避的，
    /// 但配置失败这类事件可能几秒内连发数条，逐条弹窗会把用户训练成无视通知。
    @ObservationIgnored private var lastNotifiedAt: [String: Date] = [:]
    private static let notificationCooldown: TimeInterval = 600
    @ObservationIgnored private let loginItemManager: any LoginItemManaging
    @ObservationIgnored private var clashAPIClient: ClashAPIClient?
    @ObservationIgnored private var runtime: RuntimeParameters?
    /// TUN 接管系统 DNS 之前探测到的内网 DNS 与搜索域。见 `LANResolverSnapshot`。
    /// 接管期间探测不到，所以要在内存里留住上一次的结果。
    @ObservationIgnored private(set) var lanResolverSnapshot: LANResolverSnapshot = .empty
    /// 菜单栏图标样式，用户可在设置里切换。
    private(set) var menuBarIconStyle: MenuBarIconStyle = .peak
    /// 系统代理公开入口端口。只由普通用户 App 持有，绝不交给 root sing-box。
    /// **被观察**（不再 ObservationIgnored）：设置页要显示局域网共享地址里的端口。
    /// 只在启动/换端口时写，频率极低。
    private var preferredRelayPort: UInt16?

    /// 中转层当前对外的端口。只有中转层确实在跑时才有值——TUN 单开时不起中转层，
    /// 这时给出端口会让用户去填一个连不上的地址。
    var currentRelayPort: UInt16? {
        guard status == .on,
              activeModes.contains(.systemProxy) || !routingSettings.sshProxyTargets.isEmpty
        else { return nil }
        return preferredRelayPort
    }
    /// 已记过事件的待还原服务（按"系统代理"/"系统 DNS"分），见 `notePendingTakeover`。
    @ObservationIgnored private var notedPendingTakeovers: [String: [String]] = [:]
    @ObservationIgnored private var notedPendingTakeoversLoaded = false
    /// 本次运行是否已经说明过"走了一次性授权"。见 startTUN 的 .fallback 分支。
    @ObservationIgnored private var notedFallbackAuthorization = false
    /// 一轮批量测延迟里各类失败原因的计数，用于结束时汇总。
    @ObservationIgnored private var delayFailureReasons: [String: Int] = [:]
    @ObservationIgnored private var currentConfig: Data?
    @ObservationIgnored private var dashboardTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var dashboardMonitorConsumers: Set<DashboardMonitorConsumer> = []
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var isLogsVisible = false
    /// 尚未并入 `liveLogs` 的日志行，以及负责并入的定时任务。见 `receiveLog`。
    @ObservationIgnored private var pendingLogs: [LiveLogEntry] = []
    @ObservationIgnored private var logFlushTask: Task<Void, Never>?
    /// TUN 内核日志流的待写副本（见 `mirrorTUNLogIfNeeded`），按秒成批落盘。
    @ObservationIgnored private var pendingTUNLogMirror: [CoreLogEntry] = []
    @ObservationIgnored private var tunLogMirrorTask: Task<Void, Never>?
    /// 断流重连（睡眠唤醒后 WebSocket 必断）。指数退避，收到数据即复位。
    @ObservationIgnored private var dashboardRetryTask: Task<Void, Never>?
    @ObservationIgnored private var dashboardRetryDelay: Double = 2
    @ObservationIgnored private var logRetryTask: Task<Void, Never>?
    @ObservationIgnored private var logRetryDelay: Double = 2
    @ObservationIgnored private var monitoredCorePID: Int32?
    @ObservationIgnored private var crashRestartLimiter = CrashRestartLimiter()
    @ObservationIgnored private var isHandlingCoreCrash = false
    /// 崩溃自愈期间用户点 stop 的中止信号。handleUnexpectedCoreExit 在每个 await 之后检查，
    /// 若置位则不再恢复 .on 状态、不再 arm 监控，让 stop() 接管清理。
    @ObservationIgnored private var stopRequestedDuringCrashHandling = false
    /// 切节点等高频操作的落盘防抖任务。500ms 内的多次切节点只触发一次磁盘写入，
    /// 避免连续点选节点时每次都同步落盘 settings.json。退出前 flush 确保最后一次选择不丢。
    @ObservationIgnored private var persistSettingsTask: Task<Void, Never>?
    @ObservationIgnored private var persistRuntimeEventsTask: Task<Void, Never>?
    @ObservationIgnored private var selfDiagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var cpuAnomalyDetector = CPUAnomalyDetector()
    @ObservationIgnored private var dnsStallDetector = DNSStallDetector()
    /// 与上面同一条输入，只是窗口更长、阈值更低。两个都要留：爆发和慢性滴漏是
    /// 两种不同的用户体感，也指向不同的处置（换解析器 vs. 查链路），合成一个会两头都看不清。
    @ObservationIgnored private var chronicDNSStallDetector = DNSStallDetector.chronic()
    @ObservationIgnored private let metricsJournal: MetricsJournal
    /// 最近一分钟的自身占用。**被观察**（不是 ObservationIgnored）：仪表盘要显示它。
    /// 每分钟才写一次，引发的视图失效可以忽略。
    private(set) var lastMetrics: MetricsJournal.Sample?
    /// 指标窗口的累加状态。**每分钟无条件落一行**，与"越过阈值才记"的告警互补：
    /// 5~7% 这种低于异常阈值、却持续存在的开销，只有连续流水账才看得见。
    @ObservationIgnored private var metricsWindowStart: ProcessResourceSample?
    @ObservationIgnored private var metricsWindowStartBytes: UInt64?
    @ObservationIgnored private var metricsPrevSample: ProcessResourceSample?
    @ObservationIgnored private var metricsPeakPercent: Double = 0
    @ObservationIgnored private var metricsPeakResident: UInt64 = 0
    @ObservationIgnored private var metricsPeakThreads: Int = 0
    @ObservationIgnored private var metricsLogLines: Int = 0
    /// 三个刷新源本段的发布次数。它们直接驱动 SwiftUI 重绘——
    /// 只知道"主线程在渲染"定位不到是谁，这三项才是。
    @ObservationIgnored private var publishCountConnections = 0
    @ObservationIgnored private var publishCountTraffic = 0
    @ObservationIgnored private var publishCountLogs = 0
    /// 指标落盘间隔。取 60 秒：一天约 1,440 行、约 290 KB，两代能留住近两周。
    private static let metricsInterval: TimeInterval = 60
    @ObservationIgnored private var lastWakeEventAt: Date?
    /// 合并重复唤醒事件的窗口。取 120 秒：真机观察到的伪唤醒间隔在 80~100 秒。
    private static let wakeEventCoalescingWindow: TimeInterval = 120
    @ObservationIgnored private var outboundFailureDetector = OutboundFailureDetector()
    /// 系统代理设置变化的监听与去抖，见 `systemProxySettingsChanged`。
    @ObservationIgnored private var proxyChangeObserver: SystemProxyChangeObserver?
    @ObservationIgnored private var proxyResidueSweepTask: Task<Void, Never>?
    /// 读系统网络位置（只读）。测试夹具默认读不到（nil），不碰宿主机的真实设置。
    @ObservationIgnored private let networkLocations: NetworkLocationsProvider
    /// 网络位置切换的监听与去抖，见 `networkLocationMayHaveChanged`。
    @ObservationIgnored private var locationObserver: NetworkLocationObserver?
    @ObservationIgnored private var locationCheckTask: Task<Void, Never>?
    @ObservationIgnored private var lastKnownNetworkLocation: NetworkLocation?
    /// 合并进同一次补挂的诉求：路径事件与位置切换前后脚到，后到的不能把先到的「强制按换网处理」冲掉。
    @ObservationIgnored private var pendingReassertTrigger: String?
    @ObservationIgnored private var pendingReassertForcesIdentityChange = false
    /// 忙时推迟的补挂是否要重置连接（唤醒那一次）：不带过去的话，重试时死连接就不重置了（2026-10-25 审计）。
    @ObservationIgnored private var pendingReassertResetsConnections = false
    /// 残留清扫撞上「另一项操作正在执行」时，稍后静默补一次，见 `sweepTakeoverResidue`。
    @ObservationIgnored private var deferredResidueSweepTask: Task<Void, Never>?
    /// 同类告警的合并状态，见 `recordCoalescedAlert`。
    @ObservationIgnored private var lastCoalescedAlertAt: [String: Date] = [:]
    @ObservationIgnored private var suppressedAlertCounts: [String: Int] = [:]
    /// 两次自诊断采样之间流入的内核日志行数。异常时段的归因线索之一：
    /// 日志洪峰是本项目历史上实测的最高负载来源（v0.1.61：平均 6.36%、峰值 15.9%）。
    @ObservationIgnored private var logLinesSinceDiagnosticsTick = 0
    /// 连接页那条流正在兼供总量：此时不要再单开仪表盘的 `/connections` 订阅。
    @ObservationIgnored private var connectionsFeedActive = false
    /// 连接页当前这条订阅的推送间隔（毫秒），换档判断用，见 `connectionsFeedStreamInterval`。
    @ObservationIgnored private var connectionsFeedInterval = 0
    /// 仪表盘的 `/connections` 订阅单独存放，才能在连接页开合时精确接管 / 交还，
    /// 不用把流量流和版本查询一起重启。
    @ObservationIgnored private var dashboardConnectionTask: Task<Void, Never>?
    /// 上面那条订阅当前的推送间隔（毫秒），仪表盘开合时据此决定要不要换档重订。
    @ObservationIgnored private var dashboardConnectionInterval = 0
    /// 连接页那条流最近一帧的明细。连接页开着时卡顿检测直接用它，不再单独拉一次 `/connections`。
    @ObservationIgnored private var latestFeedDetails: [ConnectionDetail]?
    /// CPU 异常持续时给自己采调用栈，见 `CPUSampleCapture`。目录在 init 里按 storage 定。
    @ObservationIgnored private var cpuSampleCapture: CPUSampleCapture
    /// 最近 15 分钟直连 / 经节点建连的成败（10 秒一格），DNS 突发告警据此区分「解析器坏了」与「整机断网」。
    @ObservationIgnored private var connectivityPulse = ConnectivityPulse()
    /// 「连接建好了却一直收不到回应」的节点识别，见 `StalledConnectionDetector`。
    @ObservationIgnored private var stalledConnectionDetector = StalledConnectionDetector()
    @ObservationIgnored private var stallCheckTask: Task<Void, Never>?
    /// 睡眠 / 暗唤醒感知：醒来后的安静期里失败不进检测器，见 `SleepWakeTracker`。
    @ObservationIgnored private var sleepWakeTracker = SleepWakeTracker()
    /// 读两只单调时钟；测试替换成可控的，模拟一次睡眠。
    @ObservationIgnored var sleepClockReading: @Sendable () -> SleepWakeTracker.Reading = SleepWakeTracker.Reading.current
    /// 本段 CPU 异常已抓到的调用栈采样（见 `captureEarlyCPUSampleIfNeeded`），异常结束时清空。
    @ObservationIgnored private var cpuSampleForCurrentAnomaly: URL?
    /// 真正执行 `/usr/bin/sample` 的闭包；测试替换成假的，不真起进程。
    @ObservationIgnored var cpuSampleRunner: @Sendable ([String]) throws -> Void = CPUSampleCapture.run
    @ObservationIgnored private(set) var cpuSampleTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRoutingApplication: PendingRoutingApplication?

    /// 特权助手客户端（零弹窗 TUN）。助手不可达时回退 `privilegedLauncher`（osascript）。
    @ObservationIgnored private let helperClient: PrivilegedHelperClient
    @ObservationIgnored private let lanResolverProbe: LANResolverProbing
    /// 当前有没有可用网络。定时更新触发时先问它：睡眠中的暗唤醒没网，别去撞一堆「离线」失败。
    @ObservationIgnored private let networkAvailability: @Sendable () async -> Bool
    /// 一次 TUN 生命周期固定使用同一后端，避免 helper 状态变化后 stop/reload 操作错进程。
    @ObservationIgnored private var activeTUNBackend: TUNBackend?
    /// 助手安装状态（UI 展示 + 决定是否走 helper 路径）。
    private(set) var helperInstallStatus: HelperInstallStatus = .notInstalled
    /// 助手安装/卸载进行中（UI 禁用按钮）。
    private(set) var isHelperOperationInProgress = false
    /// 最近一次安装 / 卸载助手失败的原因，设置页就地显示。只记进警告列表的话，用户在设置页点了按钮
    /// 看不到任何变化（2026-10-26 iMac：内核没签名、安装在弹授权框前就失败，表现为「点了没反应」）。
    private(set) var helperOperationError: String?

    init(
        storage: Storage = Storage(),
        subscriptionService: SubscriptionService? = nil,
        ruleSetService: RuleSetService? = nil,
        subscriptionRuleSetService: SubscriptionRuleSetService? = nil,
        systemProxyManager: SystemProxyManager? = nil,
        systemDNSManager: SystemDNSManager? = nil,
        singBoxProcess: SingBoxProcess? = nil,
        processExitMonitor: (any ProcessExitMonitoring)? = nil,
        kernelLogStore: KernelLogStore? = nil,
        subscriptionUpdateScheduler: SubscriptionUpdateScheduler? = nil,
        notificationSender: (any NotificationSending)? = nil,
        diagnosticsJournal: DiagnosticsJournal? = nil,
        metricsJournal: MetricsJournal? = nil,
        loginItemManager: (any LoginItemManaging)? = nil,
        privilegedLauncher: (any PrivilegedLaunching)? = nil,
        proxyRelay: (any LocalTCPRelaying)? = nil,
        sshProxyConfigManager: (any SSHProxyConfigManaging)? = nil,
        runtimeFactory: RuntimeFactory? = nil,
        healthVerifier: HealthVerifier? = nil,
        clashClientFactory: ClashClientFactory? = nil,
        exitDiagnosticsProvider: ExitDiagnosticsProvider? = nil,
        siteProbeProvider: SiteProbeProvider? = nil,
        aiRoutingProvider: AIRoutingProvider? = nil,
        tcpPingProvider: TCPPingProvider? = nil,
        gatewayInterceptionProbe: GatewayInterceptionProbe? = nil,
        urlDelayTester: (any URLDelayTesting)? = nil,
        lanResolverProbe: LANResolverProbing? = nil,
        networkAvailability: (@Sendable () async -> Bool)? = nil,
        networkLocations: NetworkLocationsProvider? = nil,
        now: @escaping NowProvider = Date.init,
        automaticallyInitialize: Bool = true
    ) {
        let binaryURL = Self.singBoxBinaryURL()
        let resolvedLocations: NetworkLocationsProvider
        if let networkLocations {
            resolvedLocations = networkLocations
        } else if automaticallyInitialize {
            resolvedLocations = NetworkLocationReader.live
        } else {
            resolvedLocations = { @Sendable in nil }
        }
        self.networkLocations = resolvedLocations
        let logWarningRelay = AppWarningRelay()
        let resolvedLogStore = kernelLogStore ?? KernelLogStore(
            directory: storage.rootDirectory.appending(path: "logs", directoryHint: .isDirectory),
            errorHandler: logWarningRelay.send
        )
        self.storage = storage
        self.cpuSampleCapture = CPUSampleCapture(
            directory: storage.rootDirectory.appending(path: "samples", directoryHint: .isDirectory)
        )
        self.subscriptionService = subscriptionService ?? SubscriptionService(storage: storage)
        self.ruleSetService = ruleSetService ?? RuleSetService(storage: storage, binaryURL: binaryURL)
        self.subscriptionRuleSetService = subscriptionRuleSetService
            ?? SubscriptionRuleSetService(storage: storage, binaryURL: binaryURL)
        self.systemProxyManager = systemProxyManager ?? SystemProxyManager(storage: storage, locations: resolvedLocations)
        self.proxyRelay = proxyRelay ?? LocalTCPRelay()
        self.sshProxyConfigManager = sshProxyConfigManager
            ?? (automaticallyInitialize ? SSHProxyConfigManager() : InertSSHProxyConfigManager())
        self.systemDNSManager = systemDNSManager ?? SystemDNSManager(storage: storage, locations: resolvedLocations)
        self.singBoxProcess = singBoxProcess ?? SingBoxProcess(
            binaryURL: binaryURL,
            logStore: resolvedLogStore,
            logErrorHandler: logWarningRelay.send
        )
        self.processExitMonitor = processExitMonitor ?? ProcessExitMonitor()
        self.privilegedLauncher = privilegedLauncher ?? PrivilegedLauncher(
            storage: storage,
            binaryURL: binaryURL,
            logStore: resolvedLogStore,
            logErrorHandler: logWarningRelay.send
        )
        self.helperClient = PrivilegedHelperClient(binaryURL: binaryURL)
        // 探测要跑 `scutil --dns` 和 `dig`，是**读真实宿主网络**的操作。
        // 沿用本项目既有约定（`automaticallyInitialize == false` 的测试夹具不碰真实系统）：
        // 夹具默认拿到空探测器。否则单测会读到开发机所在网络的内网 DNS 与域名，
        // 悄悄污染绕过列表断言——真机上这条链路一切正常，CI 却在别人机器上飘。
        // 想验证探测本身的测试自行注入。
        let liveProbe: LANResolverProbing = { excluded in
            let physical = await LANResolver.probePhysicalService(excluding: excluded)
            if !physical.servers.isEmpty { return physical }
            return await LANResolver.probe(excluding: excluded)
        }
        let inertProbe: LANResolverProbing = { _ in .empty }
        self.lanResolverProbe = lanResolverProbe ?? (automaticallyInitialize ? liveProbe : inertProbe)
        self.networkAvailability = networkAvailability ?? { await NetworkPathProbe.isSatisfied() }
        self.runtimeFactory = runtimeFactory ?? Self.makeRuntimeParameters
        self.healthVerifier = healthVerifier ?? Self.waitUntilHealthy
        self.clashClientFactory = clashClientFactory ?? { controller, secret in
            ClashAPIClient(controller: controller, secret: secret)
        }
        self.exitDiagnosticsProvider = exitDiagnosticsProvider ?? { remoteDoH in
            try await ExitDiagnosticsService().run(remoteDoH: remoteDoH)
        }
        self.siteProbeProvider = siteProbeProvider ?? {
            await SiteReachabilityProbe.run()
        }
        self.aiRoutingProvider = aiRoutingProvider ?? { proxyPort, onResult in
            let session = AIRoutingTester.session(proxyPort: proxyPort)
            defer { session.finishTasksAndInvalidate() }
            await AIRoutingTester.run(loader: AIRoutingTester.loader(session: session), onResult: onResult)
        }
        self.tcpPingProvider = tcpPingProvider ?? { host, port, resolvers in
            await TCPPinger.ping(host: host, port: port, resolvers: resolvers)
        }
        // 探测要连真实网络：测试夹具（不自动初始化）默认不探测。
        if let gatewayInterceptionProbe {
            self.gatewayInterceptionProbe = gatewayInterceptionProbe
        } else if automaticallyInitialize {
            self.gatewayInterceptionProbe = { host, port, resolvers in
                await TCPPinger.gatewayInterception(sampleHost: host, samplePort: port, resolvers: resolvers)
            }
        } else {
            self.gatewayInterceptionProbe = { _, _, _ in nil }
        }
        self.urlDelayTester = urlDelayTester ?? DelayTestKernel(
            binaryURL: binaryURL,
            pidFileURL: storage.rootDirectory.appending(path: "delay-test-kernel.pid")
        )
        self.now = now
        self.kernelLogStore = resolvedLogStore
        self.subscriptionUpdateScheduler = subscriptionUpdateScheduler ?? SubscriptionUpdateScheduler(now: now)
        self.notificationSender = notificationSender ?? NotificationService()
        self.diagnosticsJournal = diagnosticsJournal
            ?? DiagnosticsJournal(directory: storage.rootDirectory)
        self.metricsJournal = metricsJournal ?? MetricsJournal(directory: storage.rootDirectory)
        self.loginItemManager = loginItemManager ?? LoginItemManager()
        monitorsSystemEvents = automaticallyInitialize
        logWarningRelay.install { [weak self] message in
            Task { @MainActor [weak self] in
                self?.appendWarning("内核日志写入失败：\(message)")
            }
        }
        if monitorsSystemEvents {
            let observer = SystemProxyChangeObserver { [weak self] in
                Task { @MainActor [weak self] in self?.systemProxySettingsChanged() }
            }
            if observer.start() { proxyChangeObserver = observer }
            // 网络位置切换：接管中要把接管挪到新位置，没在接管时要还原这个位置上次留下的设置。
            let locationObserver = NetworkLocationObserver { [weak self] in
                Task { @MainActor [weak self] in self?.networkLocationMayHaveChanged() }
            }
            if locationObserver.start() { self.locationObserver = locationObserver }
            lastKnownNetworkLocation = resolvedLocations()?.current
            // 睡眠唤醒后核心可能进入拒绝连接的假死态（sing-box#1709），网络也可能已切换。
            observerBag.add(to: NSWorkspace.shared.notificationCenter, NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleDidWake()
                }
            })
            // 窗口被遮挡/App 进后台时停掉"没人看的"视图状态刷新，见 windowContentIsVisible。
            observerBag.add(to: .default, NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeOcclusionStateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.setWindowContentVisible(NSApplication.shared.occlusionState.contains(.visible))
                }
            })
        }

        if automaticallyInitialize {
            Task { await initialize() }
            startSelfDiagnostics()
        }
    }

    var isBusy: Bool {
        status == .starting || status == .stopping || isApplyingRouting
    }

    /// 探测出口。进行中又被要求刷新时**不吞掉**：记下来，这次结束后再测一次——
    /// 真机 2026-10-06 22:36 切换节点时上一次探测还没跑完，这次请求被直接丢掉，面板一直停在切换前的 IP。
    func refreshExitDiagnostics() async {
        guard !isRefreshingExitDiagnostics else {
            exitRefreshRequestedWhileBusy = true
            return
        }
        isRefreshingExitDiagnostics = true
        defer { isRefreshingExitDiagnostics = false }
        repeat {
            exitRefreshRequestedWhileBusy = false
            let generation = exitSelectionGeneration
            do {
                let report = try await exitDiagnosticsProvider(dnsSettings.remoteDoH)
                // 探测途中又切换了节点：这份结果可能还是旧节点的，再测一次。
                guard generation == exitSelectionGeneration else {
                    exitRefreshRequestedWhileBusy = true
                    continue
                }
                exitDiagnostics = report
                exitDiagnosticsError = nil
                exitDiagnosticsIsStale = false
                // 出口探测到了：「探测不到出口」的提示已不成立，留着会让人以为节点还是坏的。
                clearWarnings(withPrefix: Self.exitUnreachableWarningPrefix)
            } catch {
                exitDiagnosticsError = "出口诊断失败：\(error.localizedDescription)"
            }
        } while exitRefreshRequestedWhileBusy
    }

    static let exitUnreachableWarningPrefix = "已接管但探测不到出口"
    static let exitUnreachableAfterSwitchPrefix = "切换节点后仍探测不到出口"
    /// 切换节点后探测出口的退避：先等旧连接断干净，再逐渐拉长（合计约 1 分钟）。
    /// 新节点线路慢、第一次探测失败很常见，只测一次就放弃会让面板一直停在切换前的 IP。
    static let exitRefreshRetryDelays: [Duration] = [
        .milliseconds(500), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)
    ]

    /// 切换了主节点：旧 IP 标「切换前」，按退避重试直到拿到新出口；全部失败才提示一次。
    /// internal：测试直接调用。
    func scheduleExitRefreshAfterSwitch(to nodeName: String) {
        exitSelectionGeneration += 1
        if exitDiagnostics != nil { exitDiagnosticsIsStale = true }
        clearWarnings(withPrefix: Self.exitUnreachableAfterSwitchPrefix)
        exitRetryTask?.cancel()
        exitRetryTask = Task { [weak self] in
            for delay in Self.exitRefreshRetryDelays {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.status == .on else { return }
                await self.refreshExitDiagnostics()
                if !self.exitDiagnosticsIsStale, self.exitDiagnosticsError == nil { return }
            }
            guard let self, !Task.isCancelled, self.status == .on else { return }
            self.appendWarning("\(Self.exitUnreachableAfterSwitchPrefix)：切到「\(nodeName)」约 1 分钟仍探测不到出口，这个节点可能连不上——请到节点页测延迟或换一个节点")
        }
    }

    /// 站点可达性自测。**不因失败而清空上一次结果**——网络抖一下就把整页清空，
    /// 用户会以为"刚才的结论没了"，而这正是他要拿去对比换节点前后的东西。
    func refreshSiteProbes() async {
        guard !isProbingSites else { return }
        isProbingSites = true
        defer { isProbingSites = false }
        let results = await siteProbeProvider()
        siteProbes = results
        siteProbesCheckedAt = now()
    }

    /// 「AI 分流测试」：代理开着且有本地端口时显式经 mixedPort 测，单开 TUN 时经系统 TUN 接管；
    /// 没开时按系统当前网络测，界面会标明。逐站回填，开测时清空上一次结果，支持取消。
    func refreshAIRouting() async {
        guard !isTestingAIRouting else { return }
        isTestingAIRouting = true
        let proxyPort = isOn ? mixedPort : nil
        aiRoutingViaProxy = isOn && (proxyPort != nil || activeModes.contains(.tun))
        aiRoutingIsStale = false
        aiRoutingResults = [:]
        let provider = aiRoutingProvider
        let task = Task { [weak self] in
            await provider(proxyPort) { [weak self] _, result in
                guard !Task.isCancelled else { return }
                await self?.receiveAIRoutingResult(result)
            }
        }
        aiRoutingTask = task
        await task.value
        if aiRoutingTask == task { aiRoutingTask = nil }
        isTestingAIRouting = false
        if !task.isCancelled {
            aiRoutingCheckedAt = now()
        }
    }

    func cancelAIRoutingTest() {
        aiRoutingTask?.cancel()
        aiRoutingTask = nil
        isTestingAIRouting = false
    }

    /// AI 分流测试纯文本摘要，供本页一键复制与诊断页报告复用。
    func aiRoutingPlainTextSummary(hidesIP: Bool = false) -> String? {
        guard !aiRoutingResults.isEmpty else { return nil }
        let modeText = aiRoutingViaProxy ? "经 kongshan 分流" : "按系统当前网络"
        var lines = ["AI 分流测试（\(modeText)）"]
        for site in AIRoutingSite.defaultSites {
            guard let siteResult = aiRoutingResults[site.name] else { continue }
            for item in siteResult.domains {
                switch item.outcome {
                case let .success(trace, geolocation):
                    let ipText = hidesIP ? Self.maskIPForSummary(trace.ip) : trace.ip
                    let geo = geolocation?.summary ?? ""
                    let colo = trace.colo.map { "[\($0)]" } ?? ""
                    let ms = item.latencyMilliseconds.map { "\($0)ms" } ?? ""
                    let parts = [ipText, geo, colo, ms].filter { !$0.isEmpty }.joined(separator: " · ")
                    lines.append("  - \(site.name) (\(item.domain))：\(parts)")
                case let .failure(reason):
                    lines.append("  - \(site.name) (\(item.domain))：失败（\(reason)）")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func maskIPForSummary(_ ip: String) -> String {
        if ip.contains(":") {
            let parts = ip.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return "••••" }
            return "\(parts[0]):\(parts[1]):••••"
        }
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return "••••" }
        return "\(parts[0]).\(parts[1]).*.*"
    }

    private func receiveAIRoutingResult(_ result: AIRoutingSiteResult) {
        aiRoutingResults[result.site.name] = result
    }

    /// 自测结论的一句话总结。区分三种情形，因为给用户的建议完全不同：
    /// 全通 / 只有特定站点被挑战（换节点有用）/ 基准站也不通（换节点没用，是链路问题）。
    var siteProbeSummary: String? {
        guard !siteProbes.isEmpty else { return nil }
        let challenged = siteProbes.filter { if case .challenged = $0.outcome { return true } else { return false } }
        let baselines = siteProbes.filter { $0.target.impact.hasPrefix("基准") }
        let baselineDown = baselines.filter { !$0.outcome.isUsable }
        if !baselineDown.isEmpty {
            return "基准站点也不通（\(baselineDown.map(\.target.name).joined(separator: "、"))），"
                + "说明当前链路本身有问题，换节点未必有用"
        }
        if !challenged.isEmpty {
            return "\(challenged.map(\.target.name).joined(separator: "、"))"
                + " 被 Cloudflare 判定需要人机验证——这是出口 IP 的信誉问题，换一个不同网段的节点通常能解决"
        }
        return "全部可达，当前出口没有被这些站点拦截"
    }

    var isOn: Bool {
        status == .on
    }

    var isDiagnosticModeActive: Bool {
        guard let diagnosticModeEndsAt else { return false }
        return diagnosticModeEndsAt > now()
    }

    /// 启动后的一次出口自检。内核起得来、控制接口健康，不代表**节点**通——
    /// 节点被墙/服务器挂了时，App 会显示"已开启"而用户什么网页都打不开，且毫无线索。
    /// 接管已生效却探测不到出口时给一条明确提示，指向真正该做的事（测延迟/换节点）。
    private func verifyExitAfterStart() async {
        await refreshExitDiagnostics()
        guard status == .on, !activeModes.isEmpty, exitDiagnosticsError != nil else { return }
        appendWarning("\(Self.exitUnreachableWarningPrefix)，当前节点可能连不上——请到节点页测延迟或换一个节点")
    }

    var selectedNode: ProxyNode? {
        nodes.first { $0.id == selectedNodeID }
    }

    var menuBarSymbol: String {
        if let activeMode {
            return activeMode == .tun ? "network.badge.shield.half.filled" : "shield.fill"
        }
        return switch status {
        case .starting, .stopping, .on: "shield.lefthalf.filled"
        case .off, .failed: "shield.slash"
        }
    }

    var statusText: String {
        if let target = modeTransitionTarget, status == .starting || status == .stopping {
            let ordered: [ProxyMode] = [.systemProxy, .tun]
            let names = ordered.filter(target.contains).map(\.displayName).joined(separator: " + ")
            return names.isEmpty ? "正在关闭…" : "正在切换到\(names)…"
        }
        switch status {
        case .off:
            return "已关闭"
        case .starting:
            return preferredMode == .tun ? "正在启动 TUN…" : "正在启动系统代理…"
        case .on:
            // 内核可以在不接管任何流量的情况下运行（测延迟、节点管理只需要这个状态）
            guard !activeModes.isEmpty else { return "内核已就绪（未接管）" }
            let ordered: [ProxyMode] = [.systemProxy, .tun]
            let names = ordered.filter(activeModes.contains).map(\.displayName)
            return names.joined(separator: " + ") + "已开启"
        case .stopping:
            return "正在关闭…"
        case let .failed(message):
            return "失败：\(message)"
        }
    }

    func initialize() async {
        guard !isReady else { return }
        do {
            // 清理上次遗留的接管。常见情况（无残留记录）都是秒回的空操作；
            // 只有真有残留 root TUN 内核时才会走授权，那正是我们要清掉的僵尸隧道。
            try await recoverTUNIfNeeded()
            try await storage.prepare()
            // 大订阅 YAML 的解析已挪到后台线程（见 loadPersistedState），不再卡住启动。
            try await loadPersistedState()
            // 上次遗留的系统代理 / DNS 接管：先按快照精确还原，再不依赖快照地兜底清扫。
            // 放在读完设置之后——清扫要知道中转端口与 TUN 劫持地址。
            // 恢复失败必须保留快照并提示，不能静默丢掉再次恢复的机会。
            await reconcileInactiveTakeovers(trigger: "启动")
            do {
                try await syncSSHProxyConfiguration()
            } catch {
                appendWarning("SSH 代理配置同步失败：\(error.localizedDescription)")
            }
            isReady = true
            loginItemStatus = await loginItemManager.currentStatus()
            evaluateSubscriptionHealthNotices()
            await rescheduleSubscriptionUpdates()
            await restoreTakeoverIfNeeded()
        } catch {
            setFailure("启动恢复失败：\(error.localizedDescription)")
        }
    }

    func startSystemProxy() async {
        await startPreferredProxy()
    }

    func startPreferredProxy() async {
        await start(modes: [preferredMode])
    }

    /// 正在切换到的接管方式集合；不在切换时为 nil。
    ///
    /// 切换要先停旧内核再起新的（TUN 要 root 内核），中间状态先是「正在关闭」再是「正在启动」。
    /// 用户 2026-10-10 反馈开了代理再开 TUN「要卡好久」：开关在这几秒里停在旧位置且变灰，
    /// 文字还写着「正在关闭…」，看上去像点错了或卡死了。界面据此让开关立刻停在目标位置、写明在切换什么。
    private(set) var modeTransitionTarget: Set<ProxyMode>?

    /// 开启或关闭单个接管方式；两者互不排斥，可同时生效。
    /// 变更需要重建内核配置，因此先完整停机再按新集合启动。
    func setMode(_ mode: ProxyMode, enabled: Bool) async {
        // 切换期间（停与启之间、落盘时）不是 busy 态，连点开关会再进来一次、两条 start 交错。
        guard !isBusy, isReady, modeTransitionTarget == nil else { return }
        var target = activeModes
        if enabled { target.insert(mode) } else { target.remove(mode) }
        guard target != activeModes else { return }
        modeTransitionTarget = target
        defer { modeTransitionTarget = nil }

        // 停了马上要启时，停止末尾那轮残留清扫挪到启动之后、放后台跑：清扫只扫「此刻没在用」的那一类
        // （系统代理没开才扫代理残留、TUN 没开才扫 DNS 残留），启动后再扫语义不变且更准，
        // 开关也不用再等一轮逐个网络服务的 networksetup。单纯关闭接管仍在停止时清扫。
        let restartsAfterStop = !target.isEmpty
        // `.failed` 但还留着接管（停 TUN 失败等）时也要先停：start 的守卫要求 activeModes 为空，
        // 不先停的话开关点了没有任何反应。
        if status == .on || !activeModes.isEmpty {
            await stop(
                reason: enabled ? "切换接管方式（开启\(mode.displayName)）" : "用户关闭\(mode.displayName)",
                sweepsResidue: !restartsAfterStop
            )
            guard status == .off, activeModes.isEmpty else { return }
        }
        guard restartsAfterStop else { return }

        preferredMode = target.contains(.tun) ? .tun : .systemProxy
        try? await persistSettings()
        await start(modes: target)
        Task { [weak self] in
            _ = await self?.sweepTakeoverResidue(trigger: "切换接管方式")
        }
    }

    /// 启动内核。`modes` 为空表示只跑内核（本地 mixed inbound + Clash API），
    /// 不改系统代理也不建 TUN——测延迟、节点管理都只需要这个状态。
    private func start(modes: Set<ProxyMode>) async {
        guard !isBusy, status != .on, activeModes.isEmpty else { return }
        guard !activeConfigNodes.isEmpty else {
            setFailure("当前配置没有可用节点")
            return
        }

        // 守卫一过就占住状态，再做任何 await：中间让出主线程的话，第二次调用也能通过上面的守卫。
        status = .starting
        await cancelCoreExitMonitoring()
        crashRestartLimiter.reset()
        errorMessage = nil
        // 启动耗时写进事件：用户抱怨"切模式太慢"时，得先有数才知道该优化哪一段。
        // 用单调时钟，不受系统时间调整影响。
        let startBegan = ContinuousClock.now
        // TUN 需要 root，因此只要集合里含 TUN，整个内核就走提权启动；
        // 同时开启时 mixed inbound 也由这个 root 进程提供。
        let usesTun = modes.contains(.tun)
        let usesSystemProxy = modes.contains(.systemProxy)
        var tunStarted = false
        var startedPID: Int32?
        do {
            let prepared = try await ruleSetService.prepare(includeAds: routingSettings.blockAds, mirror: ruleSetSettings.mirror, allowsNetwork: ruleSetSettings.autoUpdate)
            appendWarnings(prepared.warnings)
            let needsRelay = usesSystemProxy || !routingSettings.sshProxyTargets.isEmpty
            let relayPort = needsRelay
                ? try await proxyRelay.start(preferredPort: preferredRelayPort)
                : nil
            if preferredRelayPort != relayPort, let relayPort {
                if let previous = preferredRelayPort {
                    appendWarning("系统代理入口端口 \(previous) 被占用，已改用 \(relayPort)；缓存了旧端口的客户端可能需要重连一次")
                }
                preferredRelayPort = relayPort
                try? await persistSettings()
            }
            var runtime = try await runtimeFactory(nil)
            if let relayPort {
                for _ in 0..<7 where runtime.mixedPort == relayPort {
                    runtime = try await runtimeFactory(nil)
                }
                guard runtime.mixedPort != relayPort else {
                    throw AppStateError.localPortCollision
                }
            }
            let (config, configWarnings) = try await generateConfiguration(
                runtime: runtime,
                ruleSets: prepared.ruleSets,
                routingSettings: routingSettings,
                enabledModes: modes,
                outboundMode: outboundMode,
                tunSettings: tunSettings,
                dnsSettings: dnsSettings
            )
            appendWarnings(configWarnings)

            let check = try await singBoxProcess.check(config: config)
            guard check.exitCode == 0 else {
                throw AppStateError.coreCheckFailed(check.stderr)
            }
            let client = clashClientFactory(
                URL(string: "http://127.0.0.1:\(runtime.clashPort)")!,
                runtime.secret
            )
            if usesTun {
                // 首次开 TUN 没装助手时，弹一次密码持久化安装助手；后续零弹窗。
                // 失败/取消不阻塞：回退 privilegedLauncher（每次弹密码），功能正常。
                if !(await helperIsHealthy()) {
                    await installHelper()
                    // 新装/重装后的 helper 会认领上一实例遗留的 root 内核（adoptOrphanKernel）；
                    // 先清掉再起，否则 helper 会以 "kernel already running" 拒绝这次启动。
                    try? await helperClient.recoverIfNeeded()
                }
                let record = try await startTUN(config: config)
                tunStarted = true
                startedPID = record.pid
            } else {
                // 清掉上一代的缓冲行：健康检查失败时要从里面找这一代内核自己报的错（见 kernelFailureReason）。
                await kernelLogStore.clearRecentLines()
                try await singBoxProcess.start(config: config)
                startedPID = await singBoxProcess.currentPID
            }
            do {
                try await verifyKernel(client, config: config)
            } catch AppStateError.coreHealthFailed(let message) where !usesTun {
                // 只说「连不上控制接口」看不出原因；内核多半已经报了致命错误退出，把那一行带上，
                // 别人截一张图就能定位（2026-11-12：别人机器上是 too many open files，要了日志才查出来）。
                guard let reason = await kernelFailureReason() else { throw AppStateError.coreHealthFailed(message) }
                throw AppStateError.coreHealthFailed("\(message)（内核报错：\(reason)）")
            }
            if needsRelay {
                guard let relayPort else { throw AppStateError.missingRuntimeState }
                proxyRelay.setTarget(port: runtime.mixedPort)
                await startLANSharingIfNeeded()
                await applySSHProxyTargets(routingSettings.sshProxyTargets, relayPort: relayPort)
            }
            if usesSystemProxy {
                guard let relayPort else { throw AppStateError.missingRuntimeState }
                try await systemProxyManager.enable(
                    port: Int(relayPort),
                    bypassDomains: bypassEntries(for: routingSettings)
                )
            }
            if usesTun {
                // macOS 的 scoped resolver 会绑定物理网卡发 DNS、绕开 TUN。
                // 把系统 DNS 指进 TUN 网段（hijack-dns 会截获），关闭时还原。
                try await systemDNSManager.enable(server: tunSettings.dnsServerAddress)
            }

            self.runtime = runtime
            clashAPIClient = client
            currentConfig = config
            mixedPort = relayPort
            activeModes = modes
            status = .on
            do {
                try await writeDiagnosticConfig(config)
            } catch {
                // 诊断快照不是运行前置条件。写失败不能把已经健康的代理停掉。
                appendWarning("代理已启动，但诊断快照写入失败：\(error.localizedDescription)")
            }
            let elapsed = startBegan.duration(to: .now)
            recordRuntimeEvent(
                title: "内核已启动",
                detail: "\(runtimeModeDescription(modes))；耗时 \(Self.elapsedText(elapsed))",
                currentPID: startedPID
            )
            markRuntimeStarted()
            startNetworkPathMonitoringIfNeeded()
            if let startedPID {
                await armCoreExitMonitoring(pid: startedPID)
            } else {
                appendWarning("无法监控内核退出：启动后没有可用 PID")
            }
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            Task { await verifyExitAfterStart() }
            // 规则集用缓存优先保证启动快；开了自动更新就在启动后台悄悄刷新缓存，供下次用，不阻塞。
            refreshRuleSetCacheInBackgroundIfDue()
        } catch {
            // 无论走到哪一步，先无条件尝试还原系统代理与 DNS（无快照时是空操作）。
            // 还原失败**不能静默吞掉**：启动失败 + 还原也失败时，系统代理会留在指向已关闭端口的
            // 状态，用户只看到"启动失败"却完全不知道网为什么全废。收集起来附到最终错误里。
            var restoreFailures: [String] = []
            do {
                let proxyOutcome = try await systemProxyManager.restore()
                await notePendingTakeover(kind: "系统代理", proxyOutcome.pending, elsewhere: proxyOutcome.elsewhere, trigger: "启动失败回滚")
            } catch {
                restoreFailures.append("系统代理（系统设置 → 网络 → 详细信息 → 代理）")
            }
            do {
                let dnsOutcome = try await systemDNSManager.restore()
                await notePendingTakeover(kind: "系统 DNS", dnsOutcome.pending, elsewhere: dnsOutcome.elsewhere, trigger: "启动失败回滚")
            } catch {
                restoreFailures.append("系统 DNS（系统设置 → 网络 → 详细信息 → DNS）")
            }
            do {
                try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
            } catch {
                restoreFailures.append("SSH 代理配置（~/.ssh/config）")
            }
            let restoreNote = restoreFailures.isEmpty
                ? ""
                : "；另外这些系统设置未能还原，请手工清空或重开 kongshan 自动重试：" + restoreFailures.joined(separator: "、")
            if usesTun {
                if tunStarted {
                    do {
                        try await stopTUN()
                    } catch let stopError {
                        activeModes = modes
                        currentConfig = nil
                        mixedPort = nil
                        if let startedPID { await armCoreExitMonitoring(pid: startedPID) }
                        setFailure(
                            "TUN 启动失败且无法停止：\(error.localizedDescription)；\(stopError.localizedDescription)\(restoreNote)"
                        )
                        return
                    }
                }
            } else {
                await singBoxProcess.stop()
            }
            clearRuntimeState()
            setFailure(error.localizedDescription + restoreNote)
            recordRuntimeEvent(
                level: .error,
                title: "内核启动失败",
                detail: error.localizedDescription
            )
        }
    }

    /// - Parameter reason: 触发这次停止的动作。**必须落进运行事件**：
    ///   「内核已停止」不带原因时，事后无法区分用户主动关闭、切换模式、退出应用与异常停止。
    ///   2026-08-23 01:55 那次停止就是这样成了无头案。
    /// 未接管状态下的遗留接管清理：先按快照精确还原（快照里待还原的服务可能刚回到列表），再不依赖
    /// 快照地按「设置里指向谁」兜底清扫。只处理**当前没在接管**的那类——接管中的快照是活动的，
    /// 碰了等于把自己关掉。触发点：启动、换网。
    func reconcileInactiveTakeovers(trigger: String) async {
        if !(status == .on && activeModes.contains(.systemProxy)) {
            do {
                let outcome = try await systemProxyManager.recoverIfNeeded()
                await notePendingTakeover(kind: "系统代理", outcome.pending, elsewhere: outcome.elsewhere, trigger: trigger)
            } catch {
                appendWarning("\(trigger)时恢复系统代理失败：\(error.localizedDescription)")
            }
        }
        if !(status == .on && activeModes.contains(.tun)) {
            do {
                let outcome = try await systemDNSManager.recoverIfNeeded()
                await notePendingTakeover(kind: "系统 DNS", outcome.pending, elsewhere: outcome.elsewhere, trigger: trigger)
            } catch {
                appendWarning("\(trigger)时恢复系统 DNS 失败：\(error.localizedDescription)")
            }
        }
        await sweepTakeoverResidue(trigger: trigger)
    }

    /// 不依赖快照的残留清扫：没在接管时，任何指向我们中转端口的系统代理、指向 TUN 劫持地址的系统 DNS
    /// 都是残留，一律清掉并记事件。真机 2026-09-03：停止代理后「Shadowrocket」服务的三项代理仍指向
    /// 127.0.0.1:36815（还原时它不在服务列表里，旧实现静默跳过并删了快照），用户关了代理所有直连请求
    /// 仍被送进空端口（Codex 全 404），设置页却显示代理已关——只有按"指向谁"来清才兜得住。
    /// 网络自检与修复。
    ///
    /// 2026-09-16 的事故暴露了一个盲区：停止接管后若某个网络服务仍指向已消失的 TUN DNS，
    /// 用户**无从自查**——关软件没用（设置在系统里）、看"代理"开关没用（坏的是 DNS）、
    /// 而且残留往往落在 Thunderbolt Bridge 这种用户根本想不到去看的服务上。
    /// 这个入口把"查残留 → 清残留 → 验网络"一次做完，并把各服务的优先级摆出来。
    @discardableResult
    func runNetworkRepair() async -> NetworkRepairReport {
        isRepairingNetwork = true
        defer { isRepairingNetwork = false }
        var items: [NetworkCheckItem] = []

        // 1. 清残留。这一步会真的改系统设置，是"修复"而不只是"检查"。
        let cleared = await sweepTakeoverResidue(trigger: "网络自检")
        let clearedAll = cleared.proxy + cleared.dns
        if clearedAll.isEmpty {
            items.append(NetworkCheckItem(
                title: "接管残留",
                detail: "没有服务的代理或 DNS 还指向 kongshan。",
                severity: .ok
            ))
        } else {
            var parts: [String] = []
            if !cleared.proxy.isEmpty { parts.append("代理：\(cleared.proxy.joined(separator: "、"))") }
            if !cleared.dns.isEmpty { parts.append("DNS：\(cleared.dns.joined(separator: "、"))") }
            items.append(NetworkCheckItem(
                title: "接管残留",
                detail: "已清理指向 kongshan 的残留设置——\(parts.joined(separator: "；"))。",
                severity: .fixed
            ))
        }

        // 2. 摆出各服务状态，重点指出"高优先级服务的 DNS 有问题"这一类。
        var services: [NetworkServiceState] = []
        do {
            services = try await systemProxyManager.inspectServices()
            let tunAddresses = Set(tunResolverExclusions(tunSettings) + [tunSettings.dnsServerAddress])
            let tunActive = status == .on && activeModes.contains(.tun)
            let systemProxyActive = status == .on && activeModes.contains(.systemProxy)
            let relayPort = preferredRelayPort.map(Int.init)
            let stillOurs = NetworkTakeoverClassifier.leftovers(
                in: services, tunAddresses: tunAddresses, relayPort: relayPort,
                tunActive: tunActive, systemProxyActive: systemProxyActive
            )
            if stillOurs.isEmpty {
                let top = services.min(by: { $0.order < $1.order })
                let topText = top.map { "优先级最高的是「\($0.name)」" } ?? ""
                let expected = NetworkTakeoverClassifier.expected(
                    in: services, tunAddresses: tunAddresses, relayPort: relayPort,
                    tunActive: tunActive, systemProxyActive: systemProxyActive
                )
                let takeoverText = expected.isEmpty ? "" : "正在接管，\(expected.count) 个服务按预期指向 kongshan。"
                items.append(NetworkCheckItem(
                    title: "网络服务设置",
                    detail: "\(services.count) 个服务都没有指向 kongshan 的残留。\(takeoverText)\(topText)"
                        + "——macOS 按服务优先级选用 DNS，排在前面的服务出问题会影响整机解析。",
                    severity: .ok
                ))
            } else {
                items.append(NetworkCheckItem(
                    title: "网络服务设置",
                    detail: "这些服务仍指向 kongshan 且未能自动清理：\(stillOurs.map(\.name).joined(separator: "、"))。"
                        + "请到 系统设置 → 网络 → 对应服务 → 详细信息 里手工清空 DNS 与代理。",
                    severity: .problem
                ))
            }
        } catch {
            items.append(NetworkCheckItem(
                title: "网络服务设置",
                detail: "读取网络服务失败：\(error.localizedDescription)",
                severity: .problem
            ))
        }
        if let item = otherLocationsCheckItem() {
            items.append(item)
        }

        // 3. 残留内核：没在接管却还有内核在跑，说明上次没收干净。
        if status == .off, await singBoxProcess.isRunning {
            items.append(NetworkCheckItem(
                title: "残留内核进程",
                detail: "检测到 sing-box 仍在运行，但 kongshan 并未接管。可在仪表盘点「停止内核」收掉。",
                severity: .problem
            ))
        } else {
            items.append(NetworkCheckItem(
                title: "残留内核进程",
                detail: status == .off ? "没有多余的 sing-box 进程。" : "内核正在接管中，跳过该项。",
                severity: .ok
            ))
        }

        // 4. 真正验一次网络：解析 + 取到响应。**这一步必须放在清残留之后**，
        //    否则测的是坏状态下的结果，等于白测。
        let probe = await SiteReachabilityProbe.run(
            targets: [SiteProbeTarget(
                name: "网络连通性",
                url: URL(string: "https://www.gstatic.com/generate_204")!,
                impact: "能取到响应说明解析与出网都正常"
            )],
            timeout: 8
        )
        if let first = probe.first {
            switch first.outcome {
            case .ok:
                items.append(NetworkCheckItem(
                    title: "网络连通性",
                    detail: "解析与请求均正常"
                        + (first.elapsedMilliseconds.map { "（\($0) ms）" } ?? "") + "。",
                    severity: .ok
                ))
            case .challenged:
                items.append(NetworkCheckItem(
                    title: "网络连通性",
                    detail: "网络是通的，但被要求人机验证——这是出口 IP 的信誉问题，不是本机网络故障。",
                    severity: .ok
                ))
            case let .rejected(code):
                items.append(NetworkCheckItem(
                    title: "网络连通性",
                    detail: "请求到达了服务端但被拒（HTTP \(code)）。链路通，问题在出口或目标站点。",
                    severity: .ok
                ))
            case let .failed(message):
                items.append(NetworkCheckItem(
                    title: "网络连通性",
                    detail: "取不到响应：\(message)。若上面已清理过残留，请等几秒重试一次；"
                        + "仍不通则多半是本机网络或上游的问题。",
                    severity: .problem
                ))
            }
        }

        let report = NetworkRepairReport(checkedAt: now(), items: items, services: services)
        networkRepairReport = report
        recordRuntimeEvent(
            level: report.problemCount > 0 ? .warning : .info,
            title: "网络自检完成",
            detail: report.summary + "；" + items.map { "\($0.title)：\($0.severity.rawValue)" }
                .joined(separator: "，"),
            announce: report.problemCount > 0
        )
        return report
    }

    /// 其他网络位置里仍指向 kongshan 的设置。上面两项只看得到当前位置（`networksetup` 只管当前位置），
    /// 真机 2026-10-06 残留全在「自动」、用户人在另一个位置，自检连报三次「接管残留：ok」。
    /// 只有一个位置时不出这一项。
    /// internal：测试直接调用。
    func otherLocationsCheckItem() -> NetworkCheckItem? {
        guard let snapshot = networkLocations(), snapshot.locations.count > 1 else { return nil }
        let findings = NetworkLocationResidue.findings(
            in: snapshot,
            relayPort: preferredRelayPort.map(Int.init),
            tunDNSAddresses: Set(tunResolverExclusions(tunSettings) + [tunSettings.dnsServerAddress])
        )
        let others = snapshot.locations.count - 1
        guard !findings.isEmpty else {
            return NetworkCheckItem(
                title: "其他网络位置",
                detail: "其他 \(others) 个网络位置里没有指向 kongshan 的设置。",
                severity: .ok
            )
        }
        let described = NetworkLocationResidue.describe(findings)
        if status == .on {
            // 接管期间去过的位置仍由我们接管着，停止后切回该位置时按快照还原——这是预期状态。
            return NetworkCheckItem(
                title: "其他网络位置",
                detail: "\(described)。接管期间切换过网络位置，这些设置仍指向 kongshan；停止接管后切回该位置时会自动还原。",
                severity: .ok
            )
        }
        return NetworkCheckItem(
            title: "其他网络位置",
            detail: "\(described)仍指向 kongshan。macOS 只允许修改当前网络位置的设置，"
                + "切到该位置时 kongshan 会自动还原（需 kongshan 在运行）；也可以切过去后再点一次自检。",
            severity: .problem
        )
    }

    /// 返回本次清掉的服务名（代理、DNS 各一组），供「网络自检与修复」汇报。
    ///
    /// 撞上「另一项系统代理 / DNS 操作仍在执行」时不报警：那是我们自己的接管、还原或另一次清扫正在改同一批设置
    /// （真机 2026-10-06：切系统代理时实时清理被自己的改动触发，报了一条「检查系统代理残留失败」）。
    /// 短暂重试几次；仍忙就几秒后静默补一次，残留不会因此漏掉。
    @discardableResult
    func sweepTakeoverResidue(trigger: String, includeDNS: Bool = true) async -> (proxy: [String], dns: [String]) {
        var clearedProxy: [String] = []
        var clearedDNS: [String] = []
        var deferred = false
        if !(status == .on && activeModes.contains(.systemProxy)), let port = preferredRelayPort {
            do {
                let cleared = try await retryingWhileBusy { [systemProxyManager] in
                    try await systemProxyManager.sweepResidue(port: Int(port))
                }
                clearedProxy = cleared
                if !cleared.isEmpty {
                    recordRuntimeEvent(
                        level: .warning,
                        title: "已清理残留的系统代理设置",
                        detail: "\(trigger)时发现这些网络服务的代理仍指向本机 \(port) 端口（kongshan 并未在接管），已关闭：\(cleared.joined(separator: "、"))"
                    )
                }
            } catch SystemProxyError.transactionInProgress {
                deferred = true
            } catch {
                appendWarning("\(trigger)时检查系统代理残留失败：\(error.localizedDescription)")
            }
        }
        if includeDNS, !(status == .on && activeModes.contains(.tun)) {
            do {
                let server = tunSettings.dnsServerAddress
                let cleared = try await retryingWhileBusy { [systemDNSManager] in
                    try await systemDNSManager.sweepResidue(server: server)
                }
                clearedDNS = cleared
                if !cleared.isEmpty {
                    recordRuntimeEvent(
                        level: .warning,
                        title: "已清理残留的系统 DNS 设置",
                        detail: "\(trigger)时发现这些网络服务的 DNS 仍指向 TUN 地址 \(tunSettings.dnsServerAddress)（TUN 并未运行），已摘除：\(cleared.joined(separator: "、"))"
                    )
                }
            } catch SystemDNSError.transactionInProgress {
                deferred = true
            } catch {
                appendWarning("\(trigger)时检查系统 DNS 残留失败：\(error.localizedDescription)")
            }
        }
        if deferred { scheduleDeferredResidueSweep(trigger: trigger, includeDNS: includeDNS) }
        return (clearedProxy, clearedDNS)
    }

    /// 撞上忙时的短暂重试间隔。接管 / 还原通常一两秒就完。
    static let residueSweepBusyRetryDelays: [Duration] = [.milliseconds(300), .milliseconds(700), .milliseconds(1_500)]
    static let deferredResidueSweepDelay = Duration.seconds(5)

    private func retryingWhileBusy<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch let error where Self.isBusyError(error) && attempt < Self.residueSweepBusyRetryDelays.count {
                try? await Task.sleep(for: Self.residueSweepBusyRetryDelays[attempt])
                attempt += 1
            }
        }
    }

    private static func isBusyError(_ error: Error) -> Bool {
        if case SystemProxyError.transactionInProgress = error { return true }
        if case SystemDNSError.transactionInProgress = error { return true }
        return false
    }

    /// 仍忙：几秒后静默补一次。只排一次，不叠加。
    private func scheduleDeferredResidueSweep(trigger: String, includeDNS: Bool) {
        guard deferredResidueSweepTask == nil else { return }
        deferredResidueSweepTask = Task { [weak self] in
            try? await Task.sleep(for: Self.deferredResidueSweepDelay)
            guard let self, !Task.isCancelled else { return }
            self.deferredResidueSweepTask = nil
            guard self.isReady, !self.isBusy else { return }
            _ = await self.sweepTakeoverResidue(trigger: trigger, includeDNS: includeDNS)
        }
    }

    /// 快照里有服务此刻不在网络服务列表中（VPN 类虚拟服务随其 App 启停出现/消失）：还原不了，
    /// 但也不算失败——快照已保留，服务重新出现时（启动/换网）自动复位。
    ///
    /// **`.info` 而不是 `.warning`**：这是设计中的等待状态，不是需要用户处理的故障。
    ///
    /// 判重状态**必须落盘**。原来只存在内存里，服务长期缺席时每次启动都重报一次：
    /// 真机 2026-09-04 的 `LAN` 服务从系统里消失后，20:01 / 20:06 / 20:08 三次启动各刷了一对，
    /// 而那个服务可能再也不会回来——消息页会被永久占位。
    /// internal 而非 private：跨启动不再重复这条性质断了不会有任何报错，只会慢慢把消息页刷满，需回归覆盖。
    func notePendingTakeover(
        kind: String,
        _ pending: [String],
        elsewhere: [PendingLocationRestore] = [],
        trigger: String
    ) async {
        await loadNotedPendingTakeoversIfNeeded()
        await notePendingElsewhere(kind: kind, elsewhere, trigger: trigger)
        guard !pending.isEmpty else {
            // 服务回来并复位后要清掉记录，否则它下次再缺席时就不报了。
            guard notedPendingTakeovers[kind] != nil else { return }
            notedPendingTakeovers[kind] = nil
            await persistNotedPendingTakeovers()
            return
        }
        guard notedPendingTakeovers[kind] != pending else { return }
        notedPendingTakeovers[kind] = pending
        await persistNotedPendingTakeovers()
        recordRuntimeEvent(
            level: .info,
            title: "\(kind)有待还原的网络服务",
            detail: "\(trigger)时这些网络服务不在系统的网络服务列表中，其\(kind)设置暂未还原（快照已保留，服务重新出现时自动复位）：\(pending.joined(separator: "、"))"
        )
    }

    /// 快照里属于**其他网络位置**的项：接管期间切换过位置，macOS 只能改当前位置的设置，
    /// 原位置里指向 kongshan 的代理 / DNS 这会儿还原不了。与「服务不在列表」不同，这是要用户知道的：
    /// 在 kongshan 没运行时切回那个位置，那里的网络是坏的。判重同样落盘，避免每次启动重报。
    private func notePendingElsewhere(kind: String, _ elsewhere: [PendingLocationRestore], trigger: String) async {
        let key = "\(kind)|其他位置"
        let summaries = elsewhere.map(\.summary)
        guard !summaries.isEmpty else {
            guard notedPendingTakeovers[key] != nil else { return }
            notedPendingTakeovers[key] = nil
            refreshPendingOtherLocationSummary()
            await persistNotedPendingTakeovers()
            return
        }
        guard notedPendingTakeovers[key] != summaries else { return }
        notedPendingTakeovers[key] = summaries
        refreshPendingOtherLocationSummary()
        await persistNotedPendingTakeovers()
        recordRuntimeEvent(
            level: .warning,
            title: "其他网络位置有待还原的\(kind)",
            detail: "\(trigger)时这些设置属于别的网络位置（接管期间切换过位置，macOS 只能改当前位置），暂未还原："
                + summaries.joined(separator: "；")
                + "。切回该位置时 kongshan 会自动还原；若那时 kongshan 没在运行，打开它即可"
        )
    }

    private func refreshPendingOtherLocationSummary() {
        let items = notedPendingTakeovers
            .filter { $0.key.hasSuffix("|其他位置") }
            .sorted { $0.key < $1.key }
            .flatMap(\.value)
        pendingOtherLocationTakeoverSummary = items.joined(separator: "；")
    }

    private var notedPendingTakeoversURL: URL {
        storage.rootDirectory.appending(path: "pending-takeover-noted.json")
    }

    /// 懒加载：`notePendingTakeover` 会在 `initialize()` 之外的路径（崩溃清理、回滚）被调到，
    /// 放在启动流程里读盘会漏掉那些路径，反而在最需要判重的场景上失效。
    private func loadNotedPendingTakeoversIfNeeded() async {
        guard !notedPendingTakeoversLoaded else { return }
        notedPendingTakeoversLoaded = true
        guard let data = try? await storage.readIfPresent(from: notedPendingTakeoversURL),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return
        }
        notedPendingTakeovers = decoded
        refreshPendingOtherLocationSummary()
    }

    private func persistNotedPendingTakeovers() async {
        // 写失败只会退化成"下次启动重报一次"，不值得打扰用户，也不该影响还原流程。
        guard let data = try? JSONEncoder().encode(notedPendingTakeovers) else { return }
        try? await storage.writeAtomically(data, to: notedPendingTakeoversURL)
    }

    /// 回滚路径上的接管还原。失败**必须**回传给调用方拼进错误信息——旧实现用 `try?` 吞掉，
    /// 用户只看到"配置应用失败"，不知道系统代理 / DNS / SSH 配置还指着已经不存在的内核。
    /// 没有快照的那类 restore 是空操作，所以两类都还原是安全的。
    private func restoreTakeoversDuringRollback() async -> [String] {
        var failures: [String] = []
        do {
            let outcome = try await systemProxyManager.restore()
            await notePendingTakeover(kind: "系统代理", outcome.pending, elsewhere: outcome.elsewhere, trigger: "回滚")
        } catch {
            failures.append("系统代理（系统设置 → 网络 → 详细信息 → 代理）：\(error.localizedDescription)")
        }
        do {
            let outcome = try await systemDNSManager.restore()
            await notePendingTakeover(kind: "系统 DNS", outcome.pending, elsewhere: outcome.elsewhere, trigger: "回滚")
        } catch {
            failures.append("系统 DNS（系统设置 → 网络 → 详细信息 → DNS）：\(error.localizedDescription)")
        }
        do {
            try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
        } catch {
            failures.append("SSH 代理配置（~/.ssh/config）：\(error.localizedDescription)")
        }
        return failures
    }

    private func rollbackRestoreNote(_ failures: [String]) -> String {
        failures.isEmpty
            ? ""
            : "；另外这些系统设置未能还原，请手工清空或重开 kongshan 自动重试：" + failures.joined(separator: "；")
    }

    func stop(reason: String = "用户停止接管", sweepsResidue: Bool = true) async {
        // 崩溃自愈期间 isBusy 包含 .starting，旧实现的 guard 会直接 return，用户点停止无响应。
        // 这里特殊放行：置位 stopRequestedDuringCrashHandling 让 handleUnexpectedCoreExit 中止，
        // 然后继续走正常 stop 流程（还原系统代理 / DNS、停内核）。
        if isHandlingCoreCrash {
            stopRequestedDuringCrashHandling = true
        }
        guard !isBusy || isHandlingCoreCrash, status != .off else { return }
        // **必须先掐掉在飞的网络变化处理**。它是个跑好几秒的异步流程（中间要重载内核），
        // 末尾的 `reassert` 会把**当前服务列表里的全部服务**重新接管并补进快照。
        // 若它落在还原之后，接管就被重新盖回去，而停止流程已经走完、再无人还原。
        // 真机 2026-09-16 19:08：换网与停止相隔 3 秒，事后 Thunderbolt Bridge 的 DNS 仍指着
        // 已消失的 TUN 地址 172.19.0.1，而它的服务优先级高于 Wi-Fi → 全机解析瘫痪五分钟。
        pathChangeTask?.cancel()
        pathChangeTask = nil
        pendingReassertTrigger = nil
        pendingReassertForcesIdentityChange = false
        pendingReassertResetsConnections = false
        let stoppingModes = activeModes
        // 内核可能在「未接管」状态下运行（测延迟用），此时没有模式但仍要停进程。
        guard !stoppingModes.isEmpty || runtime != nil else {
            await cancelCoreExitMonitoring()
            clearRuntimeState()
            status = .off
            return
        }
        let previousPID = monitoredCorePID
        // 与 start 一样：先占住状态再 await，第二次停止调用过不了守卫。
        status = .stopping
        await cancelCoreExitMonitoring()
        suspendDashboardMonitoring()
        suspendLogMonitoring()
        errorMessage = nil
        // 与启动一样把耗时写进事件：「开了代理再开 TUN 要卡好久」，得先知道停这一半花了多久。
        let stopBegan = ContinuousClock.now

        // 先还原系统代理再停内核，避免中间态把流量指向已消失的端口。
        // 代理/DNS 还原失败不应阻塞停内核——否则用户「无法退出」被卡死。
        // 但也绝不能说成「可忽略」：残留的系统代理指向已关闭的端口、残留的 DNS 指向已消失的
        // TUN 地址，到下次启动 recoverIfNeeded 重试之前，用户是实打实的断网/解析瘫痪。
        // 这里只收集失败项，停完内核后统一升成 errorMessage + 手工恢复指引。
        var restoreFailures: [String] = []
        do {
            // 规则仍保存在 rules.json；这里只撤下会指向即将停止内核的 ProxyCommand。
            try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
        } catch {
            restoreFailures.append("SSH 代理配置（~/.ssh/config）：\(error.localizedDescription)")
        }
        if stoppingModes.contains(.systemProxy) {
            do {
                let proxyOutcome = try await systemProxyManager.restore()
                await notePendingTakeover(kind: "系统代理", proxyOutcome.pending, elsewhere: proxyOutcome.elsewhere, trigger: "停止")
            } catch {
                restoreFailures.append("系统代理（系统设置 → 网络 → 详细信息 → 代理）：\(error.localizedDescription)")
            }
            // 系统设置已不再送新连接后，切断旧桥接；稳定 listener 保持到 App 正常退出。
            proxyRelay.setTarget(port: nil)
        }

        if stoppingModes.contains(.tun) {
            // 先把系统 DNS 还原（此刻 TUN 还在，解析不断档），再停内核。
            do {
                let dnsOutcome = try await systemDNSManager.restore()
                await notePendingTakeover(kind: "系统 DNS", dnsOutcome.pending, elsewhere: dnsOutcome.elsewhere, trigger: "停止")
            } catch {
                restoreFailures.append("系统 DNS（系统设置 → 网络 → 详细信息 → DNS）：\(error.localizedDescription)")
            }
            do {
                try await stopTUN()
            } catch {
                if let relayPort = mixedPort, !routingSettings.sshProxyTargets.isEmpty {
                    do {
                        try await sshProxyConfigManager.apply(
                            targets: routingSettings.sshProxyTargets,
                            relayPort: relayPort
                        )
                    } catch {
                        restoreFailures.append("SSH 代理配置恢复失败：\(error.localizedDescription)")
                    }
                }
                // 这条早退路径原来会把已收集的还原失败一起丢掉——而"TUN 停不掉"恰恰是
                // 最需要同时告知"系统 DNS 也没还原"的场景（否则用户完全不知道网为什么全废）。
                let restoreNote = restoreFailures.isEmpty
                    ? ""
                    : "；另外这些系统设置未能还原，请手工清空：" + restoreFailures.joined(separator: "；")
                setFailure("停止 TUN 失败：\(error.localizedDescription)\(restoreNote)")
                if let previousPID { await armCoreExitMonitoring(pid: previousPID) }
                resumeDashboardMonitoringIfNeeded()
                resumeLogMonitoringIfNeeded()
                return
            }
        } else {
            await singBoxProcess.stop()
        }
        clearRuntimeState()
        status = .off
        // 两代内核的统计不能混在同一个窗口里。DNS 停摆同理：跨重启累计会把
        // "重启前后各两次"误判成一簇持续故障。
        // 但**清空前必须先结算**：故障最严重的形态就是"一开就全失败、用户几十秒内关掉"，
        // 窗口远没到期。真机 2026-09-02 22:41 节点 276 次建连全失败、52 秒后被关掉，
        // 旧实现直接丢弃，消息页一条记录都没有。
        finishAnomalyWindows()
        await finishTUNLogMirror()
        recordRuntimeEvent(title: "内核已停止", detail: reason + "；耗时 \(Self.elapsedText(stopBegan.duration(to: .now)))", previousPID: previousPID)
        if !restoreFailures.isEmpty {
            // 快照已保留，重开 App 会自动重试；但在那之前网络是坏的，必须明确告知怎么手工恢复。
            errorMessage = "以下系统设置未能还原，网络可能不通，请手工清空或重开 kongshan 自动重试——"
                + restoreFailures.joined(separator: "；")
        }
        // **停止后兜底清扫**。还原只动快照里的服务；任何原因导致某个服务没被还原
        // （竞态、快照缺项、还原写入未落地），在这里都能按"指向谁"兜住。
        // 此前残留清扫只在「启动」和「网络变化」跑，于是停止后的残留要等到下次启动才被发现——
        // 2026-09-16 那次正是因此从"瞬时竞态"放大成"五分钟全网不通"。
        // 只有「停了马上要启」的调用方（见 `setMode`）会关掉它，并在启动后补扫。
        if sweepsResidue {
            _ = await sweepTakeoverResidue(trigger: "停止")
        }
    }

    func switchMode(to mode: ProxyMode) async {
        guard !isBusy else { return }
        if activeMode == mode, status == .on {
            preferredMode = mode
            do {
                try await persistSettings()
                errorMessage = nil
            } catch {
                errorMessage = "保存代理模式失败：\(error.localizedDescription)"
            }
            return
        }

        let shouldRestart = status == .on && !activeModes.isEmpty
        if !activeModes.isEmpty {
            await stop(reason: "切换配置")
            guard status == .off, activeModes.isEmpty else { return }
        }

        preferredMode = mode
        do {
            try await persistSettings()
            errorMessage = nil
        } catch {
            setFailure("保存代理模式失败：\(error.localizedDescription)")
            return
        }
        if shouldRestart {
            await startPreferredProxy()
        }
    }

    func prepareForTermination() async -> Bool {
        // 启动 / 停止 / 热重载进行中点退出：先等它落定（最多 20 秒）。启动中的 activeModes 还是空的，
        // 不等的话下面按「没在接管」收尾，那边随后写上的系统代理、起来的 root 内核就没人还原了。
        let settleDeadline = ContinuousClock.now + .seconds(20)
        while isBusy, ContinuousClock.now < settleDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        // 退出前先冲掉未完成的防抖落盘（用户切节点后 500ms 内退出会丢最后一次选择）。
        await flushPersistSettingsIfNeeded()
        finishSelfDiagnostics()
        // 测延迟内核是 App 的子进程，App 退了它不会跟着退。
        await urlDelayTester.shutdown()
        // 快照必须在 stop() **之前**取：stop 会清空 activeModes。
        // 只有正常退出会走到这里，所以崩溃/断电不会留下"曾开启"的假意图。
        await recordActiveModesSnapshot()
        if !activeModes.isEmpty || runtime != nil {
            await stop(reason: "应用退出")
            await flushRuntimeEventsIfNeeded()
            if status == .off {
                proxyRelay.stop()
                lanSharingBoundPort = nil
            }
            return status == .off
        } else {
            do {
                await cancelCoreExitMonitoring()
                try await recoverTUNIfNeeded()
                try await systemProxyManager.recoverIfNeeded()
                try await systemDNSManager.recoverIfNeeded()
                try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
                clearRuntimeState()
                status = .off
                proxyRelay.stop()
                await flushRuntimeEventsIfNeeded()
                return true
            } catch {
                setFailure("退出前恢复系统代理失败：\(error.localizedDescription)")
                await flushRuntimeEventsIfNeeded()
                return false
            }
        }
    }

    func importSubscription(url: URL, name: String? = nil, autoUpdate: Bool = true) async {
        // 静默返回的话，导入弹层看 errorMessage 为空会当成成功，关掉并清空链接。
        guard !isBusy else {
            errorMessage = "正在启停或应用设置，请稍后再导入"
            return
        }
        // S4：订阅链接几乎都把鉴权令牌放在 URL 里。走明文 http 时，同网络上的任何人
        // 都能看到这个令牌——拿到它就等于拿到这份订阅的全部节点与凭据。
        // 不阻止（有些自建面板确实只有 http），但必须说清楚。
        // https 被**重定向**到 http 的情况由 SubscriptionService 直接拦断，不在这里。
        if url.scheme?.lowercased() == "http" {
            appendWarning(
                "订阅「\(url.host ?? url.absoluteString)」使用明文 HTTP：订阅链接通常带鉴权令牌，"
                    + "同网络上的其他人可以看到它。若机场支持，请换成 https 链接"
            )
        }
        let previousActiveContent = activeRuntimeContent
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let source = SubscriptionSource(
            name: trimmed.isEmpty ? (url.host ?? "订阅 \(subscriptions.count + 1)") : trimmed,
            url: url,
            autoUpdate: autoUpdate
        )
        do {
            let result = try await subscriptionService.refresh(source)
            var savedSource = source
            savedSource.lastUpdatedAt = now()
            savedSource.usage = result.usage
            // 用户没起名时优先用机场自己下发的标题（profile-title / 文件名）。
            if trimmed.isEmpty, let suggested = result.suggestedName {
                savedSource.name = suggested
            }
            subscriptions.append(savedSource)
            replaceNodes(result.nodes, for: source.id)
            discoveredPolicyGroups[source.id] = result.policyGroups
            discoveredRules[source.id] = result.subscriptionRules
            discoveredRuleProviders[source.id] = result.ruleProviders
            discoveredMatchTargets[source.id] = result.matchTarget
            appendWarnings(Self.attributed(result.warnings, to: savedSource.name))
            // 规则集随订阅一起下载（后台，不拖慢导入）；切到这个配置时就不必再等。
            // 它若不是当前配置，下载失败不报（见 `finishRuleSetDownload`）。
            scheduleRuleSetDownload(for: source.id)
            // 第一个配置自动生效；已有生效配置则保持不变（不打断用户）。
            ensureActiveConfig()
            try await persistSubscriptions()
            try await persistSettings()
            errorMessage = nil
            await rescheduleSubscriptionUpdates()
            await reloadAfterActiveContentChange(from: previousActiveContent)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameSubscription(id: UUID, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = subscriptions.firstIndex(where: { $0.id == id }),
              subscriptions[index].name != trimmed else { return }
        subscriptions[index].name = trimmed
        do {
            try await persistSubscriptions()
            errorMessage = nil
        } catch {
            errorMessage = "保存订阅名称失败：\(error.localizedDescription)"
        }
    }

    /// 改订阅链接：先用新链接下载并解析，**成功才替换**——节点、策略组、规则一并换成新内容；
    /// 下载或解析失败就保留旧链接与旧节点，在 `errorMessage` 里说明原因。
    /// 机场换域名、重置订阅令牌时用，不必删掉重新导入（订阅 ID 不变，所以节点选择记忆、定时更新开关都保留）。
    /// 2026-11-12 用户反馈：链接变了只能新增一份配置。
    func updateSubscriptionURL(id: UUID, to url: URL) async {
        guard !isBusy else {
            errorMessage = "正在启停或应用设置，请稍后再改"
            return
        }
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        guard subscriptions[index].url != url else {
            errorMessage = nil
            return
        }
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil else {
            errorMessage = "订阅链接必须是 http 或 https 地址"
            return
        }
        if scheme == "http" {
            appendWarning(
                "订阅「\(url.host ?? url.absoluteString)」使用明文 HTTP：订阅链接通常带鉴权令牌，"
                    + "同网络上的其他人可以看到它。若机场支持，请换成 https 链接"
            )
        }
        let previousActiveContent = activeRuntimeContent
        var candidate = subscriptions[index]
        candidate.url = url
        do {
            let result = try await subscriptionService.refresh(candidate)
            // 新链接下载失败时服务会退回旧缓存（缓存按订阅 ID 存）：那不是新链接的内容，不能当成功。
            guard !result.usedCache else {
                let reason = result.warnings.last.map { "：\($0)" } ?? ""
                errorMessage = "新链接下载失败，订阅链接未修改\(reason)"
                return
            }
            // 等待下载期间订阅可能被删了或改过，按 ID 重新定位。
            guard let current = subscriptions.firstIndex(where: { $0.id == id }) else { return }
            candidate.name = subscriptions[current].name
            candidate.autoUpdate = subscriptions[current].autoUpdate
            candidate.lastUpdatedAt = now()
            candidate.usage = result.usage
            subscriptions[current] = candidate
            replaceNodes(result.nodes, for: id)
            discoveredPolicyGroups[id] = result.policyGroups
            discoveredRules[id] = result.subscriptionRules
            discoveredRuleProviders[id] = result.ruleProviders
            discoveredMatchTargets[id] = result.matchTarget
            clearWarnings(withPrefix: Self.subscriptionFailurePrefix(candidate.name))
            appendWarnings(Self.attributed(result.warnings, to: candidate.name))
            ensureActiveConfig()
            if id == activeConfigID { scheduleRuleSetDownload(for: id) }
            try await persistSubscriptions()
            try await persistSettings()
            errorMessage = nil
        } catch {
            errorMessage = "新链接不可用，订阅链接未修改：\(error.localizedDescription)"
            return
        }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    func setSubscriptionAutoUpdate(id: UUID, enabled: Bool) async {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }),
              subscriptions[index].autoUpdate != enabled else { return }
        subscriptions[index].autoUpdate = enabled
        do {
            try await persistSubscriptions()
            errorMessage = nil
            await rescheduleSubscriptionUpdates()
        } catch {
            errorMessage = "保存订阅更新开关失败：\(error.localizedDescription)"
        }
    }

    func removeSubscription(id: UUID) async {
        guard !isBusy, let index = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        let previousActiveContent = activeRuntimeContent
        let previousSubscriptions = subscriptions
        let previousNodes = nodes
        let previousActiveConfigID = activeConfigID
        let previousSelectedNodeID = selectedNodeID
        let previousGroups = discoveredPolicyGroups[id]
        let previousRules = discoveredRules[id]
        let previousProviders = discoveredRuleProviders[id]
        let previousMatchTarget = discoveredMatchTargets[id]
        let previousRuleSetCache = subscriptionRuleSetCache[id]
        let previousPendingDownload = pendingRuleSetDownloads[id]
        let previousMemory = configSelectionMemory[id]
        let removedSource = subscriptions[index]
        subscriptions.remove(at: index)
        nodes.removeAll { $0.sourceID == id }
        discoveredPolicyGroups[id] = nil
        discoveredRules[id] = nil
        discoveredRuleProviders[id] = nil
        discoveredMatchTargets[id] = nil
        subscriptionRuleSetCache[id] = nil
        pendingRuleSetDownloads[id] = nil
        // 记忆跟着配置一起删：留着既是垃圾，万一同一 UUID 被复用还会复原到早已失效的节点。
        configSelectionMemory[id] = nil
        // 删掉的正是生效配置时，换一个顶上。
        if activeConfigID == id { activeConfigID = nil }
        ensureActiveConfig()
        do {
            try await persistSubscriptions()
            try await persistSettings()
            errorMessage = nil
            await rescheduleSubscriptionUpdates()
        } catch {
            subscriptions = previousSubscriptions
            nodes = previousNodes
            activeConfigID = previousActiveConfigID
            selectedNodeID = previousSelectedNodeID
            discoveredPolicyGroups[id] = previousGroups
            discoveredRules[id] = previousRules
            discoveredRuleProviders[id] = previousProviders
            discoveredMatchTargets[id] = previousMatchTarget
            subscriptionRuleSetCache[id] = previousRuleSetCache
            pendingRuleSetDownloads[id] = previousPendingDownload
            configSelectionMemory[id] = previousMemory
            errorMessage = "删除订阅失败：\(error.localizedDescription)"
            return
        }
        // 缓存 YAML 一并删掉（含节点凭据，属敏感数据，不该在删除订阅后残留）。
        // 删失败只告警：订阅本身已成功移除，不能因为清缓存失败把状态回滚出岔子；
        // 残留会被下次启动的孤儿清理兜住。
        do {
            try await storage.removeSubscriptionCache(for: removedSource)
        } catch {
            appendWarning("订阅缓存清理失败：\(error.localizedDescription)")
        }
        // 规则集目录也删掉。服务里排在进行中的下载之后执行，所以不在这里等它。
        let ruleSetService = subscriptionRuleSetService
        Task { await ruleSetService.removeCache(sourceID: id) }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    /// 删除本地「自建节点」配置：清空全部手动节点。
    func removeLocalConfig() async {
        guard !isBusy, !manualNodes.isEmpty else { return }
        let previousActiveContent = activeRuntimeContent
        nodes.removeAll { $0.sourceID == nil }
        configSelectionMemory[Self.localConfigID] = nil
        if activeConfigID == Self.localConfigID { activeConfigID = nil }
        ensureActiveConfig()
        do {
            try await persistManualNodes()
            try await persistSettings()
            errorMessage = nil
        } catch {
            errorMessage = "删除自建节点失败：\(error.localizedDescription)"
            return
        }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    func refreshSubscriptions() async {
        let hadFailures = await performSubscriptionRefresh(notifyOnFailure: false)
        await rescheduleSubscriptionUpdates(
            notBefore: hadFailures ? now().addingTimeInterval(15 * 60) : nil
        )
    }

    /// 只刷新单个订阅。
    func refreshSubscription(id: UUID) async {
        guard !isBusy, let source = subscriptions.first(where: { $0.id == id }) else { return }
        let previousActiveContent = activeRuntimeContent
        do {
            let result = try await subscriptionService.refresh(source)
            guard let currentIndex = subscriptions.firstIndex(where: { $0.id == id }) else { return }
            if !result.usedCache {
                subscriptions[currentIndex].lastUpdatedAt = now()
                if let usage = result.usage { subscriptions[currentIndex].usage = usage }
            }
            replaceNodes(result.nodes, for: id)
            discoveredPolicyGroups[id] = result.policyGroups
            discoveredRules[id] = result.subscriptionRules
            discoveredRuleProviders[id] = result.ruleProviders
            discoveredMatchTargets[id] = result.matchTarget
            if !result.usedCache {
                clearWarnings(withPrefix: Self.subscriptionFailurePrefix(source.name))
            }
            appendWarnings(Self.attributed(result.warnings, to: source.name))
            ensureActiveConfig()
            // 订阅本身都没刷下来（多半是没网）时不连带下规则集：那只会再多出一串同样原因的失败。
            // 只下当前生效配置的：别的订阅的规则集用不上，切过去时会补下（`setActiveConfig`）。
            if !result.usedCache, id == activeConfigID {
                scheduleRuleSetDownload(for: id)
            }
            try await persistSubscriptions()
            try await persistSettings()
            errorMessage = nil
            evaluateSubscriptionHealthNotices()
        } catch {
            errorMessage = "刷新配置失败：\(error.localizedDescription)"
            return
        }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    private func performSubscriptionRefresh(
        notifyOnFailure: Bool,
        automaticOnly: Bool = false
    ) async -> Bool {
        // 遇忙直接跳过，不当作网络失败去推迟 15 分钟。
        guard !isBusy else { return false }
        var collectedWarnings: [String] = []
        var failedSubscriptions: [String] = []
        var updatedSubscriptions: [String] = []
        let previousActiveContent = activeRuntimeContent
        let snapshot = subscriptions
        for source in snapshot {
            // 定时更新跳过关掉自动更新的订阅；用户主动刷新不受限制。
            if automaticOnly, !source.autoUpdate { continue }
            do {
                let result = try await subscriptionService.refresh(source)
                guard let currentIndex = subscriptions.firstIndex(where: { $0.id == source.id }) else { continue }
                collectedWarnings.append(contentsOf: Self.attributed(result.warnings, to: source.name))
                if result.usedCache {
                    failedSubscriptions.append(source.name)
                } else {
                    subscriptions[currentIndex].lastUpdatedAt = now()
                    if let usage = result.usage { subscriptions[currentIndex].usage = usage }
                    updatedSubscriptions.append(source.name)
                    replaceNodes(result.nodes, for: source.id)
                    discoveredPolicyGroups[source.id] = result.policyGroups
                    discoveredRules[source.id] = result.subscriptionRules
                    discoveredRuleProviders[source.id] = result.ruleProviders
                    discoveredMatchTargets[source.id] = result.matchTarget
                    clearWarnings(withPrefix: Self.subscriptionFailurePrefix(source.name))
                    // 只下当前生效配置的规则集。真机 2026-10-06：没在用的「空山」订阅每次刷新都去下 4 份规则集、
                    // 经节点下载失败、报 4 条警告——那些规则集根本用不上。切到它时会补下。
                    if source.id == activeConfigID {
                        scheduleRuleSetDownload(for: source.id)
                    }
                }
            } catch {
                collectedWarnings.append("\(Self.subscriptionFailurePrefix(source.name))：\(error.localizedDescription)")
                failedSubscriptions.append(source.name)
            }
        }
        appendWarnings(collectedWarnings)
        selectFirstNodeIfNeeded()
        try? await persistSubscriptions()
        try? await persistSettings()
        if automaticOnly, !updatedSubscriptions.isEmpty {
            recordRuntimeEvent(
                title: "订阅已自动更新",
                detail: "\(updatedSubscriptions.count) 份：\(updatedSubscriptions.joined(separator: "、"))"
            )
        }
        evaluateSubscriptionHealthNotices()
        await reloadAfterActiveContentChange(from: previousActiveContent)
        if notifyOnFailure, !failedSubscriptions.isEmpty {
            do {
                try await notificationSender.send(
                    title: "kongshan 订阅更新失败",
                    body: failedSubscriptions.joined(separator: "、")
                )
            } catch {
                appendWarning("通知未发送：\(error.localizedDescription)")
            }
        }
        return !failedSubscriptions.isEmpty
    }

    func setSubscriptionUpdateSettings(_ requestedSettings: SubscriptionUpdateSettings) async {
        let oldSettings = subscriptionUpdateSettings
        do {
            let settings = try requestedSettings.validated()
            subscriptionUpdateSettings = settings
            try await persistSettings()
            errorMessage = nil
            await rescheduleSubscriptionUpdates()
        } catch {
            subscriptionUpdateSettings = oldSettings
            errorMessage = "保存订阅更新设置失败：\(error.localizedDescription)"
        }
    }

    /// 数据目录，供「在 Finder 中显示」使用。
    var supportDirectory: URL { storage.rootDirectory }

    /// 清理可再生的缓存：内核日志与规则集。设置、订阅缓存与节点不动。
    func clearRegenerableCaches() async {
        guard status != .on else {
            errorMessage = "请先停止内核再清理缓存"
            return
        }
        let manager = FileManager.default
        var removed = 0
        var totalBytes: Int64 = 0
        for directory in ["logs", "rule-sets"] {
            let url = storage.rootDirectory.appending(path: directory, directoryHint: .isDirectory)
            guard let entries = try? manager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]
            ) else {
                continue
            }
            for entry in entries {
                if let attrs = try? manager.attributesOfItem(atPath: entry.path),
                   let size = attrs[.size] as? Int64 {
                    totalBytes += size
                }
                if (try? manager.removeItem(at: entry)) != nil {
                    removed += 1
                }
            }
        }
        liveLogs.removeAll(keepingCapacity: false)
        discardPendingLogs()
        ruleSetSettings.lastUpdatedAt = nil
        try? await persistSettings()
        errorMessage = nil
        await refreshCacheSize()
        let sizeText = Self.formatBytes(totalBytes)
        appendWarning("已清理 \(removed) 个缓存文件（\(sizeText)），下次启动会重新下载规则集")
    }

    /// 当前可再生缓存（日志 + 规则集）总字节，供设置页展示。
    private(set) var cacheSizeBytes: Int64 = 0

    func refreshCacheSize() async {
        let manager = FileManager.default
        var total: Int64 = 0
        for directory in ["logs", "rule-sets"] {
            let url = storage.rootDirectory.appending(path: directory, directoryHint: .isDirectory)
            guard let entries = try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
                continue
            }
            for entry in entries {
                if let attrs = try? manager.attributesOfItem(atPath: entry.path),
                   let size = attrs[.size] as? Int64 {
                    total += size
                }
            }
        }
        cacheSizeBytes = total
    }

    /// 统一字节格式化；0 时返回空串，由 UI 统一显示占位符。
    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    /// 统一速率格式化：基于 formatBytes 加 /s；0 时空白。
    nonisolated static func formatRate(_ bytes: Int64) -> String {
        let s = formatBytes(bytes)
        return s.isEmpty ? "" : "\(s)/s"
    }

    func setRuleSetSettings(_ settings: RuleSetSettings) async {
        var updated = settings
        updated.lastUpdatedAt = ruleSetSettings.lastUpdatedAt
        guard updated != ruleSetSettings else { return }
        ruleSetSettings = updated
        do {
            try await persistSettings()
            errorMessage = nil
        } catch {
            errorMessage = "保存规则集设置失败：\(error.localizedDescription)"
        }
    }

    /// 立即从当前镜像拉取规则集；无论自动更新开关如何都强制走网络。
    /// 只刷新缓存，不重启内核——下次启动或应用规则时自然生效。
    /// 启动后台刷新规则集缓存：一天最多一次，失败静默（下次再试），绝不阻塞启动或界面。
    private func refreshRuleSetCacheInBackgroundIfDue() {
        guard ruleSetSettings.autoUpdate else { return }
        if let last = ruleSetSettings.lastUpdatedAt, now().timeIntervalSince(last) < 24 * 3_600 {
            return
        }
        let includeAds = routingSettings.blockAds
        let mirror = ruleSetSettings.mirror
        Task { [weak self] in
            guard let self else { return }
            guard let prepared = try? await self.ruleSetService.prepare(
                includeAds: includeAds,
                mirror: mirror,
                allowsNetwork: true,
                forceRefresh: true
            ), prepared.warnings.isEmpty else { return }
            self.ruleSetSettings.lastUpdatedAt = self.now()
            try? await self.persistSettings()
        }
    }

    func updateRuleSetsNow() async {
        guard !isUpdatingRuleSets else { return }
        isUpdatingRuleSets = true
        defer { isUpdatingRuleSets = false }
        do {
            let prepared = try await ruleSetService.prepare(
                includeAds: routingSettings.blockAds,
                mirror: ruleSetSettings.mirror,
                allowsNetwork: true,
                forceRefresh: true
            )
            appendWarnings(prepared.warnings)
            guard prepared.warnings.isEmpty else {
                errorMessage = "规则集更新未全部成功，已保留可用缓存"
                return
            }
            ruleSetSettings.lastUpdatedAt = now()
            try await persistSettings()
            errorMessage = nil
        } catch {
            errorMessage = "规则集更新失败：\(error.localizedDescription)"
        }
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) async {
        do {
            loginItemStatus = try await loginItemManager.setEnabled(enabled)
            errorMessage = nil
        } catch {
            loginItemStatus = await loginItemManager.currentStatus()
            errorMessage = "设置开机自启失败：\(error.localizedDescription)"
        }
    }

    func refreshLoginItemStatus() async {
        loginItemStatus = await loginItemManager.currentStatus()
    }

    func openLoginItemSystemSettings() async {
        await loginItemManager.openSystemSettings()
    }

    /// 批量加入自建节点（分享链接解析的结果）。
    ///
    /// `sourceID` 必须清成 nil —— 「本地自建」这个伪配置就是按 `sourceID == nil` 判定的
    /// （见 `manualNodes`），带着别的 sourceID 进来会归到某个不存在的订阅下、界面上找不到。
    /// `id` 也重发一遍：同一条链接粘两次不该被当成同一个节点覆盖掉。
    /// 切换菜单栏图标样式。纯显示项，不碰内核，立即落盘即可。
    func setMenuBarIconStyle(_ style: MenuBarIconStyle) async {
        guard style != menuBarIconStyle else { return }
        menuBarIconStyle = style
        try? await persistSettings()
    }

    /// 菜单栏图标当前该显示哪种状态。
    var menuBarIconState: MenuBarIcon.State {
        guard let activeMode else { return .off }
        return activeMode == .tun ? .tun : .systemProxy
    }

    func addManualNodes(_ parsed: [ProxyNode]) async {
        guard !parsed.isEmpty else { return }
        let previousActiveContent = activeRuntimeContent
        let previousActiveConfigID = activeConfigID
        let added = parsed.map { node in
            var copy = node
            copy.sourceID = nil
            copy.id = UUID()
            return copy
        }
        nodes.append(contentsOf: added)
        ensureActiveConfig()
        do {
            try await persistManualNodes()
            try await persistSettings()
            errorMessage = nil
        } catch {
            // 没存下就撤回：留在内存里的话，用户照提示重试一次就多出一份重复节点。
            let addedIDs = Set(added.map(\.id))
            nodes.removeAll { addedIDs.contains($0.id) }
            activeConfigID = previousActiveConfigID
            errorMessage = "保存自建节点失败：\(error.localizedDescription)"
            return
        }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    func addManual(_ form: ManualHysteria2) async {
        let previousActiveContent = activeRuntimeContent
        let previousActiveConfigID = activeConfigID
        var addedID: UUID?
        do {
            let node = try form.makeNode()
            nodes.append(node)
            addedID = node.id
            // 没有其他配置时，本地节点配置自动生效。
            ensureActiveConfig()
            try await persistManualNodes()
            try await persistSettings()
            errorMessage = nil
        } catch {
            // 没存下就撤回，见 addManualNodes。
            if let addedID {
                nodes.removeAll { $0.id == addedID }
                activeConfigID = previousActiveConfigID
            }
            errorMessage = error.localizedDescription
            return
        }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    func removeManualNode(id: UUID) async {
        guard !isBusy,
              let index = nodes.firstIndex(where: { $0.id == id && $0.sourceID == nil }) else { return }
        let previousActiveContent = activeRuntimeContent
        let previousNodes = nodes
        let previousGroupSelections = groupSelections
        let previousGroupSelectedNodeIDs = groupSelectedNodeIDs
        let previousActiveConfigID = activeConfigID
        let previousSelectedNodeID = selectedNodeID
        let removedName = nodes[index].name
        nodes.remove(at: index)
        for (group, selectedID) in groupSelectedNodeIDs where selectedID == id {
            groupSelectedNodeIDs[group] = nil
        }
        for (group, name) in groupSelections where name == removedName {
            if !nodes.contains(where: { $0.name == removedName }) {
                groupSelections[group] = nil
            }
        }
        // 自建节点删光后本地配置会消失，若它正生效需另选一个。
        if manualNodes.isEmpty, activeConfigID == Self.localConfigID { activeConfigID = nil }
        ensureActiveConfig()
        do {
            try await persistManualNodes()
            try await persistSettings()
            errorMessage = nil
        } catch {
            nodes = previousNodes
            groupSelections = previousGroupSelections
            groupSelectedNodeIDs = previousGroupSelectedNodeIDs
            activeConfigID = previousActiveConfigID
            selectedNodeID = previousSelectedNodeID
            errorMessage = "删除自建节点失败：\(error.localizedDescription)"
            return
        }
        await reloadAfterActiveContentChange(from: previousActiveContent)
    }

    /// 订阅到期与流量阈值低打扰提醒：已到期、7 天内到期、或用量 ≥ 85% 时记一条告警（每档每订阅本会话仅提醒一次）。
    func evaluateSubscriptionHealthNotices() {
        let current = now()
        for source in subscriptions where source.id == activeConfigID || source.autoUpdate {
            guard let usage = source.usage else { continue }
            if let expiresAt = usage.expiresAt {
                let remaining = expiresAt.timeIntervalSince(current)
                if remaining <= 0 {
                    let key = "\(source.id.uuidString):expired"
                    if subscriptionHealthNotedKeys.insert(key).inserted {
                        let message = "配置「\(source.name)」已到期，请及时续费或更换订阅"
                        appendWarning(message)
                        recordRuntimeEvent(level: .warning, title: "订阅已到期", detail: message)
                    }
                } else if remaining <= 7 * 86_400 {
                    let key = "\(source.id.uuidString):expiring7d"
                    if subscriptionHealthNotedKeys.insert(key).inserted {
                        let days = max(1, Int(ceil(remaining / 86_400)))
                        let message = "配置「\(source.name)」将于 \(days) 天后到期"
                        appendWarning(message)
                        recordRuntimeEvent(level: .warning, title: "订阅即将到期", detail: message)
                    }
                }
            }
            if let used = usage.usedBytes, let total = usage.totalBytes, total > 0 {
                let ratio = Double(used) / Double(total)
                if ratio >= 0.85 {
                    let tier = ratio >= 0.95 ? "quota95" : "quota85"
                    let key = "\(source.id.uuidString):\(tier)"
                    if subscriptionHealthNotedKeys.insert(key).inserted {
                        let percent = Int((min(ratio, 1.0) * 100).rounded())
                        let message = "配置「\(source.name)」套餐流量已用 \(percent)%（\(Theme.bytesOrDash(used)) / \(Theme.bytesOrDash(total))）"
                        appendWarning(message)
                        recordRuntimeEvent(level: .warning, title: "订阅流量接近上限", detail: message)
                    }
                }
            }
        }
    }

    private func reloadAfterActiveContentChange(from previous: ActiveRuntimeContent) async {
        guard previous != activeRuntimeContent else { return }
        await hotReloadAfterNodeChange()
    }

    /// 节点集合变化后（订阅刷新 / 增删自建），运行中的内核不重载就用不上新出站，
    /// 已删除的节点还会留在旧配置里。复用分流的热重载路径（校验 → 快速重启 → 失败回滚）。
    @discardableResult
    private func hotReloadAfterNodeChange() async -> Bool {
        guard status == .on else { return true }
        if activeConfigNodes.isEmpty || activeModes.isEmpty {
            // 节点删光后配置生成必然失败；「只跑内核」的测延迟态也没有回滚需求。
            // 两种情况都直接停掉，而不是让热重载报错回滚到含幽灵节点的旧配置。
            await stop(reason: activeConfigNodes.isEmpty ? "当前配置已无可用节点" : "已取消全部接管")
            return status == .off
        }
        // 放进独立任务：调用方（订阅定时更新、规则集到期刷新等）的任务被取消时，不能把正在进行的
        // 「校验 → 重启 → 健康检查 → 失败回滚」从中间打断——取消会让健康检查与回滚一起抛 CancellationError，
        // 内核与系统代理被整个撤掉（2026-11-19 11:38 真机）。非结构化 Task 不继承取消，仍在主 actor 上执行。
        let settings = routingSettings
        return await Task { await self.applyRoutingSettings(settings, operation: "当前配置") }.value
    }

    // 内置策略组用固定 ID：PolicyGroup(name:) 默认每次生成新 UUID，
    // 而 displayPolicyGroups 是计算属性，每次访问都会新建这两个内置组。
    // 一旦被 ForEach 按 Identifiable 的 id 渲染（托盘/代理页），每次求值 id 都变，
    // SwiftUI 就以为列表变了 → 无限重渲染 → 单核 100% CPU（实测就是这个原因）。
    @ObservationIgnored private static let manualGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000A0001")!
    @ObservationIgnored private static let autoGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000A0002")!

    /// 当前配置的主组名（机场轮辐主组，如「🚀 节点选择」）——用户在这里挑主节点。
    /// 与 ConfigGenerator 用同一套识别逻辑，保证 App 与生成的 config 一致。
    var primaryGroupName: String? {
        // 每个策略组的副标题都会问一次；成员上百时逐个转大写比较，同样只在策略组变了才重算。
        let groups = activeConfigPolicyGroups
        if let cached = primaryGroupNameCache,
           cached.revision == discoveredGroupsRevision, cached.configID == activeConfigID {
            return cached.name
        }
        let name = ConfigGenerator.primaryGroupName(among: groups)
        primaryGroupNameCache = (discoveredGroupsRevision, activeConfigID, name)
        return name
    }

    /// 代理页/托盘展示的策略：有机场自带策略组时只显示它们（用户在主组里挑主节点，对应 Stash）；
    /// 没有机场组时才回退内置「手动选择/自动选择」，供纯手动/自建节点选择。
    var displayPolicyGroups: [PolicyGroup] {
        if !activeConfigPolicyGroups.isEmpty { return activeConfigPolicyGroups }
        return [
            PolicyGroup(id: Self.manualGroupID, name: "手动选择", kind: .selector),
            PolicyGroup(id: Self.autoGroupID, name: "自动选择", kind: .urltest)
        ]
    }

    /// 某个策略组里可展示/可选的成员。空成员＝该组含全部节点；
    /// 有成员时保留原顺序，节点解析成节点、子策略组 / DIRECT / REJECT 解析成引用，
    /// 其余是没导入的节点（与 `ConfigGenerator` 一样解析不到就丢）。
    /// 机场塞进 proxies 的套餐信息条目（剩余流量/到期）不是可用节点，从选项里剔除。
    func groupOptions(_ group: PolicyGroup) -> [GroupOption] {
        let catalog = nodeCatalog
        guard !group.members.isEmpty else { return catalog.allTestableOptions }
        let groupNames = Set(displayPolicyGroups.map(\.name))
        var seen = Set<String>()
        return group.members.compactMap { member -> GroupOption? in
            let option: GroupOption
            if let node = catalog.testableByName[member] {
                option = .node(node)
            } else if catalog.infoNames.contains(member) {
                return nil
            } else {
                switch member.uppercased() {
                case "DIRECT", "REJECT", "REJECT-DROP": option = .reference(member)
                default: option = groupNames.contains(member) ? .reference(member) : .unavailable(member)
                }
            }
            return seen.insert(option.id).inserted ? option : nil
        }
    }

    /// 每个策略组当前选中的成员名（节点名 / 子组名 / DIRECT / REJECT），键为组名。
    /// 「网络自检与修复」的最近一次结果。
    private(set) var networkRepairReport: NetworkRepairReport?
    private(set) var isRepairingNetwork = false

    /// 配置 → 上次离开它时的选择。见 `ConfigSelectionMemory`。
    ///
    /// **只在切走的那一刻写**：用户在当前配置里改选择不必同步更新——下次切走会整体覆盖；
    /// 而一直没切走就退出的情况，全局的 `selectedNodeID` / `groupSelections` 本来就会持久化，
    /// 重启后当前配置的选择照样在。这样写入点只有一处，不必推敲"记的是不是最新的"。
    @ObservationIgnored private(set) var configSelectionMemory: [UUID: ConfigSelectionMemory] = [:]

    private(set) var groupSelections: [String: String] = [:]
    /// 同名节点消歧：按组记住精确选中的节点 UUID（兼容只按名字落盘的 `groupSelections`）。
    private(set) var groupSelectedNodeIDs: [String: UUID] = [:]

    /// 某组当前选中的成员名；未记录时回退默认（手动选择用全局节点，其余用首个成员）。
    /// 只在存下的选择仍是当前有效成员时才采用——否则（如升级前存的是旧 UUID）回退默认，
    /// 不把无法解析的原始值直接显示出来。
    func selectedMemberName(in group: String) -> String? {
        let options = displayPolicyGroups.first { $0.name == group }.map(groupOptions) ?? []
        return selectedMemberName(in: group, options: options)
    }

    /// 已经算过成员的界面路径复用该结果，避免每张节点卡片再次重建节点名索引。
    func selectedMemberName(in group: String, options: [GroupOption]) -> String? {
        if let selectedID = groupSelectedNodeIDs[group],
           let matched = options.first(where: { if case let .node(n) = $0 { return n.id == selectedID } else { return false } }) {
            return matched.name
        }
        if let name = groupSelections[group], options.contains(where: { $0.name == name }) {
            return name
        }
        // 主组 / 内置手动选择：默认跟随全局当前节点，回退到首个「节点」成员（不落到直连/子组引用上）。
        if group == "手动选择" || group == primaryGroupName {
            if let node = selectedNode, options.contains(where: { $0.name == node.name }) {
                return node.name
            }
            if let firstNode = options.first(where: { if case .node = $0 { return true } else { return false } }) {
                return firstNode.name
            }
        }
        return options.first(where: \.isAvailable)?.name
    }

    /// 选中成员是节点时返回它（供托盘/副标题展示）；是子组则返回 nil。
    func selectedNode(in group: String) -> ProxyNode? {
        if let selectedID = groupSelectedNodeIDs[group],
           let node = activeConfigNodes.first(where: { $0.id == selectedID }) {
            return node
        }
        guard let name = selectedMemberName(in: group) else { return nil }
        return activeConfigNodes.first { $0.name == name }
    }

    func isSelected(_ option: GroupOption, in group: String) -> Bool {
        let options = displayPolicyGroups.first { $0.name == group }.map(groupOptions) ?? []
        return isSelected(option, in: group, options: options)
    }

    /// 同名节点消歧判定：若同组存在多个同名节点，按精确 UUID 选中唯一一行，避免两行同时打勾。
    func isSelected(_ option: GroupOption, in group: String, options: [GroupOption]) -> Bool {
        let selectedName = selectedMemberName(in: group, options: options)
        guard option.name == selectedName else { return false }
        guard case let .node(node) = option else { return true }
        let sameNameNodes = options.compactMap { candidate -> ProxyNode? in
            if case let .node(n) = candidate, n.name == node.name { return n }
            return nil
        }
        guard sameNameNodes.count > 1 else { return true }
        let isPrimary = group == "手动选择" || group == primaryGroupName
        let preferredID = groupSelectedNodeIDs[group] ?? (isPrimary ? selectedNodeID : nil)
        if let preferredID, sameNameNodes.contains(where: { $0.id == preferredID }) {
            return node.id == preferredID
        }
        return sameNameNodes.first?.id == node.id
    }

    /// 成员名 → 配置里的出站 tag。节点→节点 tag；DIRECT/REJECT→direct/reject；子组→组名即 tag。
    private func memberTag(_ name: String) -> String? {
        switch name.uppercased() {
        case "DIRECT": return "direct"
        case "REJECT", "REJECT-DROP": return "reject"
        default:
            if let node = activeConfigNodes.first(where: { $0.name == name }) {
                return ConfigGenerator.outboundTag(for: node)
            }
            return displayPolicyGroups.contains { $0.name == name } ? name : nil
        }
    }

    /// 按精确成员项切换（支持同名节点按 UUID 精确选择）。
    func select(option: GroupOption, in group: String) async {
        switch option {
        case let .node(node):
            await select(node, in: group)
        case let .reference(name):
            await select(optionName: name, in: group)
        case .unavailable:
            return
        }
    }

    /// 为某策略组切换成员（节点或子组）。「手动选择」选中节点时同步全局当前节点。
    func select(optionName name: String, in group: String) async {
        let matchedNode = activeConfigNodes.first(where: { $0.name == name })
        if let matchedNode {
            await select(matchedNode, in: group)
            return
        }
        guard let tag = memberTag(name) else { return }
        if let clashAPIClient, status == .on {
            do {
                try await clashAPIClient.select(node: tag, in: group)
                // 切换后关掉旧连接，逼浏览器等复用的 keep-alive 连接重连——否则出口 IP 不变。
                try? await clashAPIClient.closeAllConnections()
            } catch {
                errorMessage = "切换 \(group) 失败：\(error.localizedDescription)"
                return
            }
        }
        groupSelections[group] = name
        groupSelectedNodeIDs[group] = nil
        let isPrimaryPick = group == "手动选择" || group == primaryGroupName
        schedulePersistSettingsDebounced()
        if isPrimaryPick, status == .on {
            if aiRoutingCheckedAt != nil { aiRoutingIsStale = true }
            scheduleExitRefreshAfterSwitch(to: name)
        }
    }

    func select(_ node: ProxyNode, in group: String) async {
        let tag = ConfigGenerator.outboundTag(for: node)
        if let clashAPIClient, status == .on {
            do {
                try await clashAPIClient.select(node: tag, in: group)
                try? await clashAPIClient.closeAllConnections()
            } catch {
                errorMessage = "切换 \(group) 失败：\(error.localizedDescription)"
                return
            }
        }
        groupSelections[group] = node.name
        groupSelectedNodeIDs[group] = node.id
        let isPrimaryPick = group == "手动选择" || group == primaryGroupName
        if isPrimaryPick {
            selectedNodeID = node.id
        }
        schedulePersistSettingsDebounced()
        if isPrimaryPick, status == .on {
            if aiRoutingCheckedAt != nil { aiRoutingIsStale = true }
            scheduleExitRefreshAfterSwitch(to: node.name)
        }
    }

    /// 默认在「主组」里挑节点：有机场组时主组是机场的轮辐主组（如「🚀 节点选择」），
    /// 没有时退到内置「手动选择」。直接硬编码"手动选择"会在机场组模式下 404——
    /// ConfigGenerator 在有机场组时根本不生成「手动选择」出站。
    func select(_ node: ProxyNode) async {
        await select(node, in: primaryGroupName ?? "手动选择")
    }

    /// 启动时读取打包内核版本（运行 `sing-box version`），让"关于"页即使没开代理也显示版本号。
    func loadBundledCoreVersionIfNeeded() async {
        guard bundledCoreVersion == nil else { return }
        let url = Self.singBoxBinaryURL()
        guard let result = try? await ProcessRunner.run(executable: url, arguments: ["version"], timeout: 5),
              result.exitCode == 0 else { return }
        // "sing-box version 1.13.14 (...)" → 取第三段
        let parts = result.stdout.split(separator: "\n").first?.split(separator: " ") ?? []
        guard parts.count >= 3 else { return }
        bundledCoreVersion = String(parts[2])
        if coreVersion == "—" { coreVersion = String(parts[2]) }
    }

    /// 内核 /version 返回「sing-box 1.14.4-xhttp」，与内置版本号统一成不带名字的形式。
    nonisolated static func normalizedCoreVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "sing-box "
        return trimmed.lowercased().hasPrefix(prefix) ? String(trimmed.dropFirst(prefix.count)) : trimmed
    }

    /// 检查 sing-box 最新发布版本。内核内置于 App、随 App 构建更新；有新版就提示并打开发布页。
    func updateKernel() async {
        guard !isCheckingKernelUpdate else { return }
        isCheckingKernelUpdate = true
        defer { isCheckingKernelUpdate = false }
        await loadBundledCoreVersionIfNeeded()
        warnings.removeAll { $0.hasPrefix("内核") }
        guard let api = URL(string: "https://api.github.com/repos/SagerNet/sing-box/releases/latest") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: api)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let tag = (json?["tag_name"] as? String) ?? ""
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            // 内置内核是官方版本加移植的 XHTTP，版本号带 `-xhttp` 后缀；和官方比只看前面的版本号。
            let bundledBase = coreVersion.split(separator: "-").first.map(String.init) ?? coreVersion
            if latest.isEmpty {
                appendWarning("内核更新检查失败：未取到最新版本号")
            } else if latest == bundledBase {
                appendWarning("内核已是最新（\(latest)）")
            } else {
                // 不要写成「更新 App 即随附新内核」：`releases/latest` 给的是最新稳定版，
                // 可能跨小版本（例：本版钉 1.13.21，而 latest 已是 1.14.1）。跨小版本会改
                // DNS 与规则集匹配语义，要先验过生成的配置才跟进——承诺"下一版就有"会落空。
                appendWarning("内核有新版 \(latest)（当前 \(coreVersion)）；已打开发布页。内核随空山一起发布，跨小版本需先验配置兼容性，不一定立刻跟进")
                if let page = URL(string: "https://github.com/SagerNet/sing-box/releases") {
                    NSWorkspace.shared.open(page)
                }
            }
        } catch {
            appendWarning("内核更新检查失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 连接监控

    /// 连接监控页出现时订阅 WebSocket 推送；离开时停止（取消订阅释放 socket）。
    /// 旧实现用 1.5s 轮询 GET /connections，每次都建 HTTP 请求 + 全量解析；
    /// 改用 WebSocket 推送后由内核按 1s 间隔主动推，省掉轮询请求，对笔记本电池更友好。
    func startConnectionsMonitoring() {
        guard connectionsTask == nil else { return }
        // 由本页这条流兼供总量，先把仪表盘那条 /connections 订阅收掉，避免同一份 payload
        // 每秒被解析两遍。页面关闭时在 stopConnectionsMonitoring 里交还。
        connectionsFeedActive = true
        dashboardConnectionTask?.cancel()
        dashboardConnectionTask = nil
        connectionsTask = Task { [weak self] in
            while !Task.isCancelled {
                // self 没了说明 App 已释放：直接结束循环。留着会变成没人能取消的空转任务。
                guard let self else { return }
                guard let client = self.clashAPIClient, self.status == .on else {
                    // 未运行/已停止时清空，避免残留旧连接列表。已经是空的就别再赋值——
                    // `@Observable` 不做等值判断，无条件写会让这条 1.5 秒的空转循环
                    // 变成每 1.5 秒一次全量视图失效。
                    if !self.connections.isEmpty { self.connections = [] }
                    try? await Task.sleep(for: .seconds(1.5))
                    continue
                }
                do {
                    let interval = Self.connectionsFeedStreamInterval(windowVisible: self.windowContentIsVisible)
                    self.connectionsFeedInterval = interval
                    let stream = await client.connectionFeedStream(intervalMilliseconds: interval)
                    // P1：自上次把列表推给界面以来累计的帧数。
                    var framesSincePublish = 0
                    // 新订阅的第一帧（页面刚开、窗口刚从遮挡里出来）立刻上屏，不等降频的那几秒。
                    var publishNextFrame = true
                    for try await feed in stream {
                        guard !Task.isCancelled else { break }
                        // 这条流兼供总量：连接页开着时仪表盘那条 /connections 订阅是关掉的
                        // （同一份 payload 不解析两遍，见 connectionFeedStream 的说明）。
                        // 会话累计量是权威数据，必须每一帧都喂。
                        self.receiveConnectionSnapshot(feed.snapshot)
                        self.latestFeedDetails = feed.details
                        // 速率跟踪必须每一帧都喂，否则速率算不准；排序和赋值可以省。
                        let tracked = self.connectionRateTracker.update(feed.details, at: self.now())
                        guard self.windowContentIsVisible else { continue }
                        // P1：连接多时降低**推给界面**的频率，速率跟踪仍然每帧都喂（上一行）。
                        //
                        // 实测（2026-09-17 审计，metrics.ndjson 403 个样本）连接页 CPU 随连接数放大：
                        // 21–50 条 1.29% → 51–100 条 6.18% → >100 条 8.69%（峰值 12.63%）。
                        // 代价不在排序或等值判断（几百个结构体的比较是微秒级），而在 SwiftUI
                        // `Table` 每秒 diff 上百行。降频是唯一能直接砍掉这份开销的办法。
                        framesSincePublish += 1
                        // 列表还是空的说明页面刚打开，这一帧必须立刻上屏——降频是为了省掉
                        // 持续刷新的开销，不是让用户对着空列表等上两三秒。
                        guard self.connections.isEmpty || publishNextFrame
                            || framesSincePublish >= Self.connectionPublishStride(for: tracked.count) else {
                            continue
                        }
                        framesSincePublish = 0
                        publishNextFrame = false
                        let sorted = tracked
                            .sorted { ($0.download + $0.upload) > ($1.download + $1.upload) }
                        if self.connections != sorted {
                            self.connections = sorted
                            self.publishCountConnections += 1
                        }
                    }
                } catch {
                    // 流断开（内核重启 / 网络抖动）：等一会再重订（见下）。
                }
                // 流结束后等一会再重订。正常收尾（服务端关流、没有抛错）也要等：
                // 原先只有抛错才等，正常结束会不间断地立刻重订，可能空转（2026-11-10 审计）。
                if !Task.isCancelled { try? await Task.sleep(for: .seconds(1.5)) }
            }
        }
    }

    /// 连接列表每隔几帧推一次界面。内核按 1 秒一帧推送，所以 stride 即秒数。
    ///
    /// 少量连接时保持 1 秒（实时感是这一页的价值）；多到 diff 变贵时才降频。
    /// 阈值取自实测拐点：50 条以内中位 1.29%，越过就跳到 6% 以上。
    /// 速率数字不受影响——它由每帧都喂的 `connectionRateTracker` 算出。
    static func connectionPublishStride(for connectionCount: Int) -> Int {
        switch connectionCount {
        case ..<51: 1
        case ..<151: 2
        default: 3
        }
    }

    /// 连接页订阅的推送间隔：窗口看得见时 1 秒一帧；被遮挡或 App 在后台时与仪表盘后台同档，5 秒一帧。
    ///
    /// 真机 2026-11-12～19 一周里 CPU 超过 5% 的 250 分钟有 241 分钟是同一种情况：主窗口停在连接页
    /// 但被别的窗口挡住，内核仍每秒推一份整张连接表（约 211 条），`ConnectionDetail(payload:)` 解析占一半 CPU。
    /// 看不见时界面本来就不刷新，只剩会话累计量与卡顿检测要喂，5 秒一帧都够用。
    static func connectionsFeedStreamInterval(windowVisible: Bool) -> Int {
        windowVisible ? 1_000 : backgroundConnectionStreamInterval
    }

    /// 窗口可见性变了而连接页开着：间隔在订阅时就定了，只能收掉旧订阅按新间隔重订。
    /// 不走 stop/start——那会清空列表、交还仪表盘订阅，窗口一出来列表先空一下。
    private func restartConnectionsFeedIfIntervalChanged() {
        guard connectionsTask != nil,
              connectionsFeedInterval != Self.connectionsFeedStreamInterval(windowVisible: windowContentIsVisible)
        else { return }
        connectionsTask?.cancel()
        connectionsTask = nil
        startConnectionsMonitoring()
    }

    func stopConnectionsMonitoring() {
        connectionsTask?.cancel()
        connectionsTask = nil
        connectionRateTracker.reset()
        latestFeedDetails = nil
        connections = []   // 离开监控页即清空，下次进入重新拉取
        // 总量的供给交还给仪表盘那条订阅——否则页面一关，会话累计流量就没人喂了。
        connectionsFeedActive = false
        resumeDashboardMonitoringIfNeeded()
    }

    /// 一键关闭全部连接。
    func closeAllActiveConnections() async {
        guard let client = clashAPIClient else { return }
        try? await client.closeAllConnections()
        connectionRateTracker.reset()
        connections = []
    }

    /// 关闭单条连接。
    func closeConnection(_ id: String) async {
        guard let client = clashAPIClient else { return }
        try? await client.closeConnection(id: id)
        connections.removeAll { $0.id == id }
    }

    func testDelay(_ node: ProxyNode) async {
        // TCP 握手直连节点服务器，不需要内核在跑，快且稳。
        if speedTestMethod == .tcpPing {
            if let reason = await gatewayInterceptionProbe(node.server, node.port, directPingResolvers) {
                delays.updateValue(nil, forKey: node.id)
                errorMessage = Self.gatewayInterceptionMessage(reason)
                return
            }
            let result = await tcpPingProvider(node.server, node.port, directPingResolvers)
            applyDelay(result, to: node.id)
            return
        }
        guard let testURL = await prepareURLDelayTester() else { return }
        let result = await urlDelayTester.delay(
            of: node, testURL: testURL, timeoutMilliseconds: Self.bulkURLTestTimeoutMilliseconds
        )
        await urlDelayTester.finishSoon()
        applyDelay(result, to: node.id)
    }

    /// 拉起（或复用）测延迟专用内核。总是按当前配置的全部节点准备：单测一个、测一组、测全部
    /// 用的是同一份配置，连着测不会反复重起内核。
    private func prepareURLDelayTester() async -> URL? {
        guard let testURL = URL(string: testURLString) else {
            errorMessage = "测延迟地址无效"
            return nil
        }
        do {
            try await urlDelayTester.prepare(
                nodes: testableNodes,
                resolver: directPingResolvers.first ?? TCPPinger.defaultResolvers[0]
            )
            return testURL
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func applyDelay(_ result: DelayResult, to id: UUID) {
        switch result {
        case let .success(value): delays[id] = value
        case let .failure(reason):
            delays.updateValue(nil, forKey: id)
            // 界面上只能显示"超时"两个字，用户分不清是节点死了还是本机连域名都解析不出来。
            // 单节点测延迟把真实原因带出来。
            errorMessage = "测延迟失败：\(Self.readableDelayFailure(reason))"
        }
    }

    /// 把底层报错整理成用户能据以行动的一句话。
    /// TCP 握手用的是 Network 框架，域名解析不出来时报的是 `DNSError`/`-65554` 这类，
    /// 直接甩给用户没有意义——尤其"代理没开时全部超时"多半就是节点域名在本地解析不了。
    static func readableDelayFailure(_ reason: String) -> String {
        // 直连解析的报错已是整理好的中文（问过哪几台 DNS、各自为何失败），原样给出。
        if reason.hasPrefix("直连 DNS") || reason.hasPrefix("节点域名") { return reason }
        let lower = reason.lowercased()
        if lower.contains("dns") || lower.contains("hostname") || lower.contains("-65554")
            || lower.contains("nodename nor servname") {
            return "无法解析节点域名（本机 DNS 解析不了；代理未开启时常见）"
        }
        if lower.contains("refused") { return "节点服务器拒绝连接" }
        if lower.contains("no route") || lower.contains("unreachable") { return "本机到该节点没有路由" }
        if reason == "超时" { return "握手超时（3 秒内没连上）" }
        return reason
    }

    /// TCP 握手测延迟时直连解析节点域名用的 DNS：与内核解析节点域名的 `dns-bootstrap` 同一上游
    /// （用户指定的引导解析器，或国内 DNS 的 IP），再加两台公共 DNS 与探测到的内网 DNS 兜底
    /// （公司网络可能不放行外部 DNS）。都是 IP，不会再去问系统解析器。
    var directPingResolvers: [String] {
        var servers: [String] = []
        if let nodeResolver = dnsSettings.nodeResolverAddress { servers.append(nodeResolver) }
        servers.append(contentsOf: TCPPinger.defaultResolvers)
        servers.append(contentsOf: lanResolverSnapshot.servers)
        var seen = Set<String>()
        return servers.filter { seen.insert($0).inserted }
    }

    static func gatewayInterceptionMessage(_ reason: String) -> String {
        "当前网络的网关会接管连接（\(reason)，常见于软路由的透明代理）：直连握手测到的是网关，不是节点，"
            + "所以没有测。请在代理页「测延迟选项」里把测延迟方式改成「真实延迟」，或换到不经软路由的网络位置再测"
    }

    func testAllDelays() async {
        // 防重入：托盘与节点页都能触发，重复点击会叠加出成百上千个并发请求。
        guard !isTestingAllDelays else { return }
        // 测延迟只针对当前生效配置里的可用节点，避免对上百个节点全量握手。
        let testable = testableNodes
        guard !testable.isEmpty else {
            errorMessage = "当前配置没有可测延迟的节点"
            return
        }
        await testDelays(testable)
    }

    /// UI-owned speed-test lifecycle. Keeping the task here lets the proxy page
    /// and menu bar cancel the same run without retaining view-local Tasks.
    func startAllDelayTests() {
        guard speedTestTask == nil, !isTestingAllDelays else { return }
        speedTestTask = Task { [weak self] in
            await self?.testAllDelays()
            guard let self else { return }
            self.speedTestTask = nil
        }
    }

    func startFastestTest(in group: String) {
        guard speedTestTask == nil, !isTestingAllDelays else { return }
        speedTestTask = Task { [weak self] in
            await self?.testAndSelectFastest(in: group)
            guard let self else { return }
            self.speedTestTask = nil
        }
    }

    func cancelDelayTests() {
        guard isTestingAllDelays else { return }
        speedTestTask?.cancel()
    }

    @discardableResult
    private func testDelays(_ testable: [ProxyNode]) async -> Bool {
        guard !isTestingAllDelays, !testable.isEmpty else { return false }
        isTestingAllDelays = true
        delayFailureReasons.removeAll(keepingCapacity: true)
        speedTestProgress = SpeedTestProgress(completed: 0, total: testable.count)
        defer {
            isTestingAllDelays = false
            if Task.isCancelled {
                appendWarning("测延迟已取消，已保留 \(speedTestProgress.completed) 个结果")
            } else {
                summarizeDelayFailures(total: testable.count)
            }
        }

        var completed = 0
        let progressStep = max(1, min(8, testable.count / 20))
        func publishProgress(force: Bool = false) {
            guard force || completed.isMultiple(of: progressStep) else { return }
            if speedTestProgress.completed != completed {
                speedTestProgress = SpeedTestProgress(completed: completed, total: testable.count)
            }
        }

        // TCP 方式：直连握手，不需要内核。32 个有界并发让大订阅不会被 3 秒超时
        // 拖成几十秒；结果按大批次合并发布，避免每个节点都让整张代理页重新布局。
        if speedTestMethod == .tcpPing {
            let nodes = testable
            let resolvers = directPingResolvers
            // 网关会替目标完成握手时（软路由透明代理），测出来的全是网关的几毫秒，不能当节点延迟给出去。
            if let first = nodes.first,
               let reason = await gatewayInterceptionProbe(first.server, first.port, resolvers) {
                errorMessage = Self.gatewayInterceptionMessage(reason)
                return false
            }
            await withTaskGroup(of: (UUID, DelayResult).self) { group in
                var next = 0
                var pending: [(UUID, DelayResult)] = []
                let seed = min(32, nodes.count)
                while next < seed {
                    guard !Task.isCancelled else { break }
                    let node = nodes[next]; next += 1
                    group.addTask { [tcpPingProvider, resolvers] in
                        (node.id, await tcpPingProvider(node.server, node.port, resolvers))
                    }
                }
                while let (id, result) = await group.next() {
                    pending.append((id, result))
                    completed += 1
                    publishProgress()
                    if pending.count == Self.delayPublishBatchSize {
                        publishDelayResults(pending)
                        pending.removeAll(keepingCapacity: true)
                    }
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    } else if next < nodes.count {
                        let node = nodes[next]; next += 1
                        group.addTask { [tcpPingProvider, resolvers] in
                            (node.id, await tcpPingProvider(node.server, node.port, resolvers))
                        }
                    }
                }
                publishDelayResults(pending)
            }
            publishProgress(force: true)
            return !Task.isCancelled
        }

        // URL 方式（真实延迟）：测延迟专用内核经各节点请求测试地址，与接管开没开无关；同样有界并发 + 分批回填。
        guard let testURL = await prepareURLDelayTester() else { return false }
        let tester = urlDelayTester
        let serverByID = Dictionary(testable.map { ($0.id, $0.server) }, uniquingKeysWith: { first, _ in first })
        await withTaskGroup(of: (UUID, DelayResult).self) { group in
            var waiting = testable
            var inFlight: [String: Int] = [:]
            var running = 0
            var pending: [(UUID, DelayResult)] = []
            let timeoutMilliseconds = Self.bulkURLTestTimeoutMilliseconds
            let totalLimit = Self.bulkURLTestConcurrency
            let perServerLimit = Self.urlTestPerServerConcurrency
            // 总并发与单服务器并发两道上限，先到先测：排在前面的服务器满了就跳过去测别的服务器的节点。
            func launchReady() {
                while running < totalLimit, !Task.isCancelled,
                      let index = waiting.firstIndex(where: { inFlight[$0.server, default: 0] < perServerLimit }) {
                    let node = waiting.remove(at: index)
                    inFlight[node.server, default: 0] += 1
                    running += 1
                    group.addTask { (node.id, await tester.delay(of: node, testURL: testURL, timeoutMilliseconds: timeoutMilliseconds)) }
                }
            }
            launchReady()
            while let (id, result) = await group.next() {
                running -= 1
                if let server = serverByID[id] { inFlight[server, default: 1] -= 1 }
                pending.append((id, result))
                completed += 1
                publishProgress()
                if pending.count == Self.delayPublishBatchSize {
                    publishDelayResults(pending)
                    pending.removeAll(keepingCapacity: true)
                }
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                launchReady()
            }
            publishDelayResults(pending)
        }
        publishProgress(force: true)
        await tester.finishSoon()
        return !Task.isCancelled
    }

    /// 一轮测延迟几乎全挂时，把主要原因说出来。
    /// "全部超时"最常见的真因是节点域名在本机解析不了（代理没开时尤其如此），
    /// 而界面上每一行都只写"超时"，用户只会以为节点全死了、反复换节点也没用。
    private func summarizeDelayFailures(total: Int) {
        let failures = delayFailureReasons.values.reduce(0, +)
        guard total > 0, failures >= max(3, total * 3 / 5) else { return }
        guard let (reason, count) = delayFailureReasons.max(by: { $0.value < $1.value }) else { return }
        appendWarning("测延迟 \(failures)/\(total) 个节点失败，主要原因：\(reason)（\(count) 个）")
    }

    private func publishDelayResults(_ results: [(UUID, DelayResult)]) {
        guard !results.isEmpty else { return }
        var updated = delays
        for (id, result) in results {
            switch result {
            case let .success(value): updated[id] = value
            case let .failure(reason):
                updated.updateValue(nil, forKey: id)
                // 原因在这里被丢掉过：一屏"超时"看不出是节点问题还是本机问题。
                delayFailureReasons[Self.readableDelayFailure(reason), default: 0] += 1
            }
        }
        if updated != delays { delays = updated }
    }

    func testAndSelectFastest(in group: String) async {
        let candidates = displayPolicyGroups
            .first { $0.name == group }
            .map(groupOptions)?
            .compactMap { option -> ProxyNode? in
                guard case let .node(node) = option else { return nil }
                return node
            } ?? []
        guard !candidates.isEmpty else {
            errorMessage = "当前策略没有可测延迟的节点"
            return
        }

        guard await testDelays(candidates) else { return }
        let fastest = candidates.compactMap { node -> (ProxyNode, Int)? in
            guard case let .some(.some(value)) = delays[node.id] else { return nil }
            return (node, value)
        }.min { $0.1 < $1.1 }
        guard let fastest else {
            errorMessage = "没有测延迟成功的节点，已保留当前选择"
            return
        }
        await select(fastest.0, in: group)
    }

    /// 保存测延迟地址。界面上绑定的是草稿，校验通过才写进运行值，
    /// 避免输入中途的半截 URL 被测延迟直接用掉。
    func saveTestURL(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme ?? "") else {
                throw AppStateError.invalidTestURL
            }
            testURLString = trimmed
            try await persistSettings()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setSpeedTestMethod(_ method: SpeedTestMethod) async {
        guard method != speedTestMethod else { return }
        speedTestMethod = method
        try? await persistSettings()
    }

    /// 切换出站模式。未运行时只持久化；运行中复用分流的热重载路径重建配置。
    func setOutboundMode(_ mode: OutboundMode) async {
        guard !isBusy, mode != outboundMode else { return }
        let previous = outboundMode
        outboundMode = mode
        guard status == .on else {
            do {
                try await persistSettings()
                errorMessage = nil
            } catch {
                outboundMode = previous
                errorMessage = "保存出站模式失败：\(error.localizedDescription)"
            }
            return
        }
        // 热重载失败多半已回滚到旧配置、状态仍是「运行中」，只看 `.failed` 会把界面留在新模式上。
        let applied = await applyRoutingSettings(routingSettings, operation: "出站模式")
        var failed = false
        if case .failed = status { failed = true }
        if !applied || failed {
            outboundMode = previous
            return
        }
        if aiRoutingCheckedAt != nil { aiRoutingIsStale = true }
        try? await persistSettings()
    }

    @discardableResult
    func applyRoutingSettings(_ requestedSettings: RoutingSettings, operation: String = "分流规则") async -> Bool {
        guard status != .starting, status != .stopping else { return false }
        if isApplyingRouting {
            return await withCheckedContinuation { continuation in
                if var pending = pendingRoutingApplication {
                    pending.settings = requestedSettings
                    pending.operation = operation
                    pending.continuations.append(continuation)
                    pendingRoutingApplication = pending
                } else {
                    pendingRoutingApplication = PendingRoutingApplication(
                        settings: requestedSettings,
                        operation: operation,
                        continuations: [continuation]
                    )
                }
            }
        }
        isApplyingRouting = true
        let result = await performRoutingApplication(requestedSettings, operation: operation)
        await releaseApplyingLock()
        return result
    }

    /// 放开热重载锁。TUN / DNS 设置与分流热重载共用这把锁：持锁期间排进来的分流请求
    /// （改规则、切出站模式、订阅刷新后的热载）由当前持锁者接着跑完再放锁——
    /// 否则它们的 continuation 永远没人 resume，调用方一直 await 下去。
    private func releaseApplyingLock() async {
        while let pending = pendingRoutingApplication {
            pendingRoutingApplication = nil
            let pendingResult = await performRoutingApplication(pending.settings, operation: pending.operation)
            pending.continuations.forEach { $0.resume(returning: pendingResult) }
        }
        isApplyingRouting = false
    }

    private func performRoutingApplication(_ requestedSettings: RoutingSettings, operation: String) async -> Bool {
        do {
            let settings = try requestedSettings.validated()
            guard status == .on else {
                let oldSettings = routingSettings
                try await syncSSHProxyConfiguration(for: settings)
                do {
                    try await persistRoutingSettings(settings)
                } catch {
                    try? await syncSSHProxyConfiguration(for: oldSettings)
                    throw error
                }
                routingSettings = settings
                errorMessage = nil
                return true
            }
            guard let runtime,
                  let oldConfig = currentConfig,
                  let client = clashAPIClient,
                  !activeModes.isEmpty else {
                throw AppStateError.missingRuntimeState
            }

            let oldSettings = routingSettings
            let needsRelay = activeModes.contains(.systemProxy) || !settings.sshProxyTargets.isEmpty
            let previouslyNeededRelay = activeModes.contains(.systemProxy) || !oldSettings.sshProxyTargets.isEmpty
            let relayPort = needsRelay
                ? try await proxyRelay.start(preferredPort: preferredRelayPort)
                : nil
            if preferredRelayPort != relayPort, let relayPort {
                preferredRelayPort = relayPort
                try? await persistSettings()
            }
            let prepared = try await ruleSetService.prepare(includeAds: settings.blockAds, mirror: ruleSetSettings.mirror, allowsNetwork: ruleSetSettings.autoUpdate)
            appendWarnings(prepared.warnings)
            let (newConfig, configWarnings) = try await generateConfiguration(
                runtime: runtime,
                ruleSets: prepared.ruleSets,
                routingSettings: settings,
                enabledModes: activeModes,
                outboundMode: outboundMode,
                tunSettings: tunSettings,
                dnsSettings: dnsSettings
            )
            appendWarnings(configWarnings)
            let check = try await singBoxProcess.check(config: newConfig)
            guard check.exitCode == 0 else {
                throw AppStateError.coreCheckFailed(check.stderr)
            }

            // 内核重启方式由是否含 TUN 决定；系统代理是否在集合中决定要不要改 bypass。
            if activeModes.contains(.tun) {
                guard await reloadTUNConfiguration(
                    newConfig: newConfig,
                    oldConfig: oldConfig,
                    client: client,
                    operation: operation
                ) else {
                    if !previouslyNeededRelay { proxyRelay.stop() }
                    return false
                }
            } else {
                suspendDashboardMonitoring()
                suspendLogMonitoring()
                await cancelCoreExitMonitoring()
                do {
                    try await singBoxProcess.restart(config: newConfig)
                    try await verifyKernel(client, config: newConfig)
                } catch {
                    await restoreOldSystemConfiguration(
                        config: oldConfig,
                        client: client,
                        updateError: error,
                        operation: operation
                    )
                    if status == .on {
                        try? await sshProxyConfigManager.apply(
                            targets: oldSettings.sshProxyTargets,
                            relayPort: preferredRelayPort
                        )
                    }
                    if !previouslyNeededRelay { proxyRelay.stop() }
                    return false
                }
            }


            if needsRelay, let relayPort {
                proxyRelay.setTarget(port: runtime.mixedPort)
                await applySSHProxyTargets(settings.sshProxyTargets, relayPort: relayPort)
            } else {
                do {
                    try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
                } catch {
                    // 走到这里内核已经接受了新配置。为“SSH 片段没撤下来”整体判失败，会让
                    // currentConfig / routingSettings 与真正运行的内核脱节，下次回滚就用错基准。
                    // 按既有约定：非前置条件的副作用失败只告警，不推翻已经健康的代理。
                    appendWarning(
                        "SSH 代理配置未能撤下，经代理的 SSH 规则可能仍指向已停止的入口，"
                            + "请检查 ~/.ssh/config：\(error.localizedDescription)"
                    )
                }
                if !activeModes.contains(.systemProxy) { proxyRelay.stop() }
            }

            if activeModes.contains(.systemProxy) {
                do {
                    try await systemProxyManager.updateBypassDomains(
                        to: bypassEntries(for: settings),
                        rollbackTo: bypassEntries(for: oldSettings)
                    )
                } catch {
                    await restoreOldSystemConfiguration(
                        config: oldConfig,
                        client: client,
                        updateError: error,
                        operation: operation
                    )
                    if status == .on {
                        try? await sshProxyConfigManager.apply(
                            targets: oldSettings.sshProxyTargets,
                            relayPort: preferredRelayPort
                        )
                    }
                    if !previouslyNeededRelay { proxyRelay.stop() }
                    return false
                }
            }

            routingSettings = settings
            currentConfig = newConfig
            if !activeModes.contains(.tun) {
                await armRunningSystemCoreIfAvailable()
            }
            do {
                try await persistRoutingSettings()
            } catch {
                appendWarning("\(operation)已生效，但保存失败：\(error.localizedDescription)")
            }
            do {
                try await writeDiagnosticConfig(newConfig)
            } catch {
                appendWarning("\(operation)已生效，但诊断快照写入失败：\(error.localizedDescription)")
            }
            errorMessage = nil
            markRuntimeStarted()
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            if !activeModes.contains(.tun) {
                recordConfigurationApplied(operation: operation)
            }
            return true
        } catch {
            if status == .on,
               !activeModes.contains(.systemProxy),
               routingSettings.sshProxyTargets.isEmpty {
                proxyRelay.stop()
            }
            errorMessage = "应用分流规则失败：\(error.localizedDescription)"
            recordRuntimeEvent(
                level: .error,
                title: "\(operation)应用失败",
                detail: error.localizedDescription
            )
            return false
        }
    }

    func upsertProcessRule(processName: String, action: RouteAction, proxyTarget: String?) async {
        let processName = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !processName.isEmpty else {
            errorMessage = "请选择要分流的应用"
            return
        }
        var settings = routingSettings
        settings.customRules.removeAll {
            $0.type == .processName && $0.value.caseInsensitiveCompare(processName) == .orderedSame
        }
        let order = (settings.customRules.map(\.order).max() ?? -1) + 1
        settings.customRules.append(CustomRouteRule(
            order: order,
            type: .processName,
            value: processName,
            action: action,
            proxyGroup: action == .proxy ? proxyTarget : nil
        ))
        await applyRoutingSettings(settings)
    }

    func removeProcessRule(_ id: UUID) async {
        var settings = routingSettings
        settings.customRules.removeAll { $0.id == id && $0.type == .processName }
        await applyRoutingSettings(settings)
    }

    @discardableResult
    func upsertForcedProxyRule(type: CustomRuleType, value rawValue: String) async -> Bool {
        switch type {
        case .domainSuffix:
            return await upsertForcedProxyRules(domainInput: rawValue, ipInput: "")
        case .ipCIDR:
            return await upsertForcedProxyRules(domainInput: "", ipInput: rawValue)
        default:
            errorMessage = "无法添加强制代理规则：\(RoutingValidationError.unsupportedForcedProxyRuleType.localizedDescription)"
            return false
        }
    }

    /// Validates every pasted target before mutating settings, then performs a
    /// single configuration reload. A bad item leaves the complete batch intact.
    @discardableResult
    func upsertForcedProxyRules(domainInput: String, ipInput: String) async -> Bool {
        do {
            var settings = routingSettings
            let batch = try ForcedProxyRuleBatch(
                domainInput: domainInput,
                ipInput: ipInput,
                existingRules: settings.customRules,
                proxyGroup: primaryGroupName ?? "手动选择"
            )
            guard batch.rules != settings.customRules else { return true }
            settings.customRules = batch.rules
            return await applyRoutingSettings(settings, operation: "强制代理规则")
        } catch {
            errorMessage = "无法添加强制代理规则：\(error.localizedDescription)"
            return false
        }
    }

    func removeForcedProxyRule(_ id: UUID) async {
        var settings = routingSettings
        settings.customRules.removeAll {
            $0.id == id && $0.action == .proxy && ($0.type == .domainSuffix || $0.type == .ipCIDR)
        }
        await applyRoutingSettings(settings, operation: "强制代理规则")
    }

    @discardableResult
    func upsertSSHProxyTarget(address rawAddress: String, port: Int) async -> Bool {
        do {
            guard (1...65_535).contains(port) else {
                throw RoutingValidationError.invalidSSHProxyPort(port)
            }
            let target = try SSHProxyTarget(address: rawAddress, port: UInt16(port)).validated()
            var settings = routingSettings
            settings.sshProxyTargets.removeAll { $0.address == target.address && $0.port == target.port }
            settings.sshProxyTargets.append(target)
            return await applyRoutingSettings(settings, operation: "SSH 代理规则")
        } catch {
            errorMessage = "无法添加 SSH 代理规则：\(error.localizedDescription)"
            return false
        }
    }

    func removeSSHProxyTarget(_ target: SSHProxyTarget) async {
        var settings = routingSettings
        settings.sshProxyTargets.removeAll { $0 == target }
        await applyRoutingSettings(settings, operation: "SSH 代理规则")
    }

    @discardableResult
    func upsertDirectRule(type: CustomRuleType, value rawValue: String) async -> Bool {
        do {
            let value: String
            switch type {
            case .domainSuffix:
                guard let normalized = CustomRouteRule.normalizedDomainSuffix(rawValue) else {
                    throw RoutingValidationError.invalidForcedProxyDomain(rawValue)
                }
                value = normalized
            case .ipCIDR:
                guard let normalized = CustomRouteRule.normalizedCIDR(rawValue) else {
                    throw RoutingValidationError.invalidCIDR(rawValue)
                }
                value = normalized
            default:
                throw RoutingValidationError.unsupportedForcedProxyRuleType
            }
            var settings = routingSettings
            settings.customRules.removeAll {
                $0.type == type && $0.value.caseInsensitiveCompare(value) == .orderedSame
            }
            settings.customRules.append(CustomRouteRule(
                order: (settings.customRules.map(\.order).max() ?? -1) + 1,
                type: type,
                value: value,
                action: .direct
            ))
            return await applyRoutingSettings(settings, operation: "连接快捷规则")
        } catch {
            errorMessage = "无法添加直连规则：\(error.localizedDescription)"
            return false
        }
    }

    func processRuleTargetName(_ rule: CustomRouteRule) -> String {
        switch rule.action {
        case .direct: return "直连"
        case .reject: return "拒绝"
        case .proxy:
            guard let target = rule.proxyGroup else { return "默认代理" }
            if let node = activeConfigNodes.first(where: { ConfigGenerator.outboundTag(for: $0) == target }) {
                return node.name
            }
            return target == (primaryGroupName ?? "手动选择") ? "默认代理" : target
        }
    }

    /// 按生成配置的顺序在本地判定。订阅规则集按**已下载的内容**判定（没下载的与内核里的空占位一致：
    /// 不命中）；读内容放后台线程，几万条的规则集解析不卡界面。
    func testRoute(domain: String?, ip: String?, processName: String?) async -> RouteTestResult {
        let rules = subscriptionRules
        var contents: [String: RuleSetContent] = [:]
        if routingSettings.useSubscriptionRules, let sourceID = activeConfigID {
            let names = Set(rules.filter { $0.kind == .ruleSet }.map(\.value))
            let providers = activeRuleProviders.filter { names.contains($0.name) }
            if !providers.isEmpty {
                let cached = await subscriptionRuleSetService.cached(
                    providers: providers, sourceID: sourceID, now: now()
                )
                let files = cached.prepared.mapValues(\.sourceFile)
                contents = await Task.detached(priority: .userInitiated) {
                    files.compactMapValues { url -> RuleSetContent? in
                        guard let data = try? Data(contentsOf: url),
                              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            return nil
                        }
                        return RuleSetContent(singBoxSource: root)
                    }
                }.value
            }
        }
        return RouteRuleEvaluator.evaluate(
            RouteTestInput(domain: domain, ip: ip, processName: processName),
            settings: routingSettings,
            subscriptionRules: rules,
            ruleSetContents: contents,
            matchTarget: activeMatchTarget,
            chinaListHit: await chinaListHit(domain: domain),
            primaryOutbound: primaryGroupName ?? "手动选择"
        )
    }

    /// 内置国内域名名单是否命中：交给内核自己的 `rule-set match` 判定（名单是二进制规则集，本地不解析）。
    ///
    /// 不判的话，名单里的国内站在命中测试里会显示成「兜底 → 走代理」，与实际直连相反——
    /// 扩展名单（v0.2.10）让这类站多了很多，看起来就像修复没生效。只认缓存里真实存在的文件，
    /// 与生成配置时用的是同一份；判定失败按未命中处理，与以前一致。
    private func chinaListHit(domain: String?) async -> String? {
        guard let domain = domain?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !domain.isEmpty,
              outboundMode == .rule else { return nil }
        let directory = storage.rootDirectory.appending(path: "rule-sets", directoryHint: .isDirectory)
        let binary = Self.singBoxBinaryURL()
        for (tag, label) in [("geosite-cn", "geosite-cn"), (ConfigGenerator.geositeCNExtraTag, "国内域名扩展名单")] {
            let file = directory.appending(path: "\(tag).srs")
            guard FileManager.default.fileExists(atPath: file.path),
                  let result = try? await ProcessRunner.run(
                      executable: binary,
                      arguments: ["rule-set", "match", "-f", "binary", file.path, domain],
                      timeout: 5
                  ),
                  result.exitCode == 0,
                  result.stderr.contains("match rules") || result.stdout.contains("match rules") else { continue }
            return label
        }
        return nil
    }

    func applyTunSettings(_ requestedSettings: TunSettings, operation: String = "TUN 设置") async {
        guard !isBusy else { return }
        isApplyingRouting = true
        await performTunSettingsApplication(requestedSettings, operation: operation)
        await releaseApplyingLock()
    }

    private func performTunSettingsApplication(_ requestedSettings: TunSettings, operation: String) async {

        let oldTunSettings = tunSettings
        do {
            guard status == .on, activeMode == .tun else {
                tunSettings = requestedSettings
                try await persistSettings()
                errorMessage = nil
                return
            }
            guard let runtime, let oldConfig = currentConfig, let client = clashAPIClient else {
                throw AppStateError.missingRuntimeState
            }

            let prepared = try await ruleSetService.prepare(includeAds: routingSettings.blockAds, mirror: ruleSetSettings.mirror, allowsNetwork: ruleSetSettings.autoUpdate)
            appendWarnings(prepared.warnings)
            let (newConfig, configWarnings) = try await generateConfiguration(
                runtime: runtime,
                ruleSets: prepared.ruleSets,
                routingSettings: routingSettings,
                enabledModes: activeModes,
                outboundMode: outboundMode,
                tunSettings: requestedSettings,
                dnsSettings: dnsSettings
            )
            appendWarnings(configWarnings)
            let check = try await singBoxProcess.check(config: newConfig)
            guard check.exitCode == 0 else {
                throw AppStateError.coreCheckFailed(check.stderr)
            }

            guard await reloadTUNConfiguration(
                newConfig: newConfig,
                oldConfig: oldConfig,
                client: client,
                operation: operation
            ) else {
                tunSettings = oldTunSettings
                return
            }

            tunSettings = requestedSettings
            currentConfig = newConfig
            do {
                try await persistSettings()
            } catch {
                appendWarning("\(operation)已生效，但保存失败：\(error.localizedDescription)")
            }
            do {
                try await writeDiagnosticConfig(newConfig)
            } catch {
                appendWarning("\(operation)已生效，但诊断快照写入失败：\(error.localizedDescription)")
            }
            errorMessage = nil
            markRuntimeStarted()
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
        } catch {
            tunSettings = oldTunSettings
            errorMessage = "应用 TUN 设置失败：\(error.localizedDescription)"
            recordRuntimeEvent(
                level: .error,
                title: "\(operation)应用失败",
                detail: error.localizedDescription
            )
        }
    }

    func applyDNSSettings(_ requestedSettings: DNSSettings, operation: String = "DNS 设置") async {
        guard !isBusy else { return }
        isApplyingRouting = true
        await performDNSSettingsApplication(requestedSettings, operation: operation)
        await releaseApplyingLock()
    }

    private func performDNSSettingsApplication(_ requestedSettings: DNSSettings, operation: String) async {

        let oldDNSSettings = dnsSettings
        do {
            let settings = try requestedSettings.validated()
            guard status == .on else {
                dnsSettings = settings
                try await persistSettings()
                errorMessage = nil
                return
            }
            guard let runtime,
                  let oldConfig = currentConfig,
                  let client = clashAPIClient,
                  !activeModes.isEmpty else {
                throw AppStateError.missingRuntimeState
            }

            let prepared = try await ruleSetService.prepare(includeAds: routingSettings.blockAds, mirror: ruleSetSettings.mirror, allowsNetwork: ruleSetSettings.autoUpdate)
            appendWarnings(prepared.warnings)
            let (newConfig, configWarnings) = try await generateConfiguration(
                runtime: runtime,
                ruleSets: prepared.ruleSets,
                routingSettings: routingSettings,
                enabledModes: activeModes,
                outboundMode: outboundMode,
                tunSettings: tunSettings,
                dnsSettings: settings
            )
            appendWarnings(configWarnings)
            let check = try await singBoxProcess.check(config: newConfig)
            guard check.exitCode == 0 else {
                throw AppStateError.coreCheckFailed(check.stderr)
            }

            if activeModes.contains(.tun) {
                guard await reloadTUNConfiguration(
                    newConfig: newConfig,
                    oldConfig: oldConfig,
                    client: client,
                    operation: operation
                ) else {
                    return
                }
            } else {
                suspendDashboardMonitoring()
                suspendLogMonitoring()
                await cancelCoreExitMonitoring()
                do {
                    try await singBoxProcess.restart(config: newConfig)
                    try await verifyKernel(client, config: newConfig)
                } catch {
                    await restoreOldSystemConfiguration(
                        config: oldConfig,
                        client: client,
                        updateError: error,
                        operation: "DNS 设置"
                    )
                    return
                }
            }

            dnsSettings = settings
            currentConfig = newConfig
            if !activeModes.contains(.tun) {
                await armRunningSystemCoreIfAvailable()
            }
            do {
                try await persistSettings()
            } catch {
                appendWarning("\(operation)已生效，但保存失败：\(error.localizedDescription)")
            }
            do {
                try await writeDiagnosticConfig(newConfig)
            } catch {
                appendWarning("\(operation)已生效，但诊断快照写入失败：\(error.localizedDescription)")
            }
            errorMessage = nil
            markRuntimeStarted()
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            if !activeModes.contains(.tun) {
                recordConfigurationApplied(operation: operation)
            }
        } catch {
            dnsSettings = oldDNSSettings
            errorMessage = "应用 DNS 设置失败：\(error.localizedDescription)"
            recordRuntimeEvent(
                level: .error,
                title: "\(operation)应用失败",
                detail: error.localizedDescription
            )
        }
    }

    func startDashboardMonitoring() {
        dashboardMonitorConsumers.insert(.dashboard)
        // 后台一直在攒的近况一次交给图表：打开仪表盘就有曲线，不从空白开始。
        if trafficHistory.isEmpty, !recentTrafficPoints.isEmpty { trafficHistory = recentTrafficPoints }
        if trafficMinutes != trafficMinuteAccumulator.minutes { trafficMinutes = trafficMinuteAccumulator.minutes }
        dropDashboardConnectionStreamIfIntervalChanged()
        resumeDashboardMonitoringIfNeeded()
    }

    /// 仪表盘开合时 `/connections` 要换档（见 `dashboardConnectionStreamInterval`）：
    /// 间隔在订阅时就定了，只能收掉旧订阅，由随后的 resume 按新间隔重订。
    private func dropDashboardConnectionStreamIfIntervalChanged() {
        guard dashboardConnectionTask != nil,
              dashboardConnectionInterval != Self.dashboardConnectionStreamInterval(
                  dashboardOnScreen: dashboardMonitorConsumers.contains(.dashboard)
              ) else { return }
        dashboardConnectionTask?.cancel()
        dashboardConnectionTask = nil
    }

    func setWindowContentVisible(_ visible: Bool) {
        windowContentIsVisible = visible
        restartConnectionsFeedIfIntervalChanged()
        guard visible else {
            discardPendingLogs()
            return
        }
        if dashboardMonitorConsumers.contains(.dashboard) {
            trafficHistory = recentTrafficPoints
            trafficMinutes = trafficMinuteAccumulator.minutes
        }
    }

    func stopDashboardMonitoring() {
        dashboardMonitorConsumers.remove(.dashboard)
        if dashboardMonitorConsumers.isEmpty {
            suspendDashboardMonitoring()
        } else {
            dropDashboardConnectionStreamIfIntervalChanged()
            resumeDashboardMonitoringIfNeeded()
        }
    }

    func startMenuBarMonitoring() {
        dashboardMonitorConsumers.insert(.menuBar)
        resumeDashboardMonitoringIfNeeded()
    }

    func stopMenuBarMonitoring() {
        dashboardMonitorConsumers.remove(.menuBar)
        if dashboardMonitorConsumers.isEmpty { suspendDashboardMonitoring() }
    }

    func startLogMonitoring() {
        isLogsVisible = true
        resumeLogMonitoringIfNeeded()
    }

    /// 关掉日志页**不掐断日志流**——检测器还要靠它。只把攒着的行清干净，
    /// 之后收到的行在 `receiveLog` 里就地丢弃，不再进 `liveLogs`。
    func stopLogMonitoring() {
        isLogsVisible = false
        logFlushTask?.cancel()
        logFlushTask = nil
        flushPendingLogs()
    }

    func setLogLevel(_ level: CoreLogLevel) {
        guard [.info, .warning, .error].contains(level), level != logLevel else { return }
        logLevel = level
        // 只按展示等级过滤界面缓冲，绝不把内核日志流降级重订到 warning/error——
        // OutboundFailureDetector 与 ConnectivityPulse 需要持续读取 INFO 级连接行作失败率分母。
        liveLogs.removeAll { !Self.logLevel($0.entry.level, meets: level) }
        pendingLogs.removeAll { !Self.logLevel($0.entry.level, meets: level) }
    }

    private static func logLevel(_ actual: CoreLogLevel, meets minimum: CoreLogLevel) -> Bool {
        func rank(_ value: CoreLogLevel) -> Int {
            switch value {
            case .debug: 0
            case .info: 1
            case .warning: 2
            case .error: 3
            }
        }
        return rank(actual) >= rank(minimum)
    }

    func enableDiagnosticMode(duration: TimeInterval = 15 * 60) async {
        guard !isBusy, !isTestingAllDelays else { return }
        await setDiagnosticModeEndsAt(now().addingTimeInterval(duration), operation: "诊断模式")
    }

    func disableDiagnosticMode() async {
        guard !isBusy else { return }
        await setDiagnosticModeEndsAt(nil, operation: "恢复普通日志")
    }

    private func setDiagnosticModeEndsAt(_ deadline: Date?, operation: String) async {
        let previous = diagnosticModeEndsAt
        diagnosticModeEndsAt = deadline
        diagnosticModeTask?.cancel()
        diagnosticModeTask = nil

        if status == .on, !activeModes.isEmpty {
            guard await applyRoutingSettings(routingSettings, operation: operation) else {
                diagnosticModeEndsAt = previous
                scheduleDiagnosticModeExpiry()
                try? await persistSettings()
                return
            }
        }
        do {
            try await persistSettings()
            errorMessage = nil
        } catch {
            diagnosticModeEndsAt = previous
            errorMessage = "保存诊断模式失败：\(error.localizedDescription)"
        }
        scheduleDiagnosticModeExpiry()
    }

    private func scheduleDiagnosticModeExpiry() {
        diagnosticModeTask?.cancel()
        guard let deadline = diagnosticModeEndsAt, deadline > now() else {
            diagnosticModeTask = nil
            return
        }
        let delay = deadline.timeIntervalSince(now())
        diagnosticModeTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.diagnosticModeTask = nil
            await self.disableDiagnosticMode()
        }
    }

    func clearLiveLogs() {
        liveLogs.removeAll(keepingCapacity: false)
        discardPendingLogs()
    }

    func exportLogs() async throws -> String {
        try await kernelLogStore.exportText()
    }

    /// 导出诊断文本。不读取订阅 YAML、备份、节点缓存或运行时 API secret。
    ///
    /// - 完整版（默认）：去掉凭据，但保留内核日志（逐条访问目标）、节点地址与规则——自用排查、只发给信任的人。
    /// - 可公开分享版：再去掉内核日志，隐去节点地址 / SNI、规则内容、DNS 服务器，文本里的 IP、链接与
    ///   节点名（见 `DiagnosticRedactor`）。
    func exportDiagnostics(forSharing: Bool = false) async throws -> String {
        let root = storage.rootDirectory
        let configURL = root.appending(path: "config.json")
        let configText: String
        if let data = try await storage.readIfPresent(from: configURL) {
            let sanitized = forSharing
                ? try DiagnosticRedactor.shareableConfig(from: data)
                : try ConfigGenerator.diagnosticSnapshot(from: data)
            configText = String(decoding: sanitized, as: UTF8.self)
        } else {
            configText = "（尚未生成配置）"
        }
        let recoveryNames = ["proxy-recovery.json", "dns-recovery.json", "tun-recovery.json"]
        let recoveryState = recoveryNames.map {
            "\($0): \(FileManager.default.fileExists(atPath: root.appending(path: $0).path) ? "存在" : "无")"
        }.joined(separator: "\n")
        let modes = activeModes.map(\.displayName).sorted().joined(separator: " + ")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        let kernelLogs = forSharing
            ? "（可公开分享版不含内核日志：其中逐条记录了访问过的网站与地址。需要时导出完整版，只发给信任的人。）"
            : try await kernelLogStore.exportText()
        let diagnostics = """
        \(forSharing ? "kongshan 诊断（可公开分享版）" : "kongshan 脱敏诊断")
        导出时间：\(now().formatted(.iso8601))
        应用版本：\(version) (\(build))
        内核版本：\(coreVersion)
        状态：\(statusText)
        接管：\(modes.isEmpty ? "未开启" : modes)
        出站模式：\(outboundMode.displayName)
        当前配置：\(configItems.first { $0.id == activeConfigID }?.name ?? "无")

        ===== 恢复状态 =====
        \(recoveryState)

        ===== 当前消息 =====
        \(errorMessage ?? "无错误")
        \(warnings.isEmpty ? "无警告" : warnings.joined(separator: "\n"))

        ===== 运行事件 =====
        \(runtimeEventDiagnosticText)

        ===== 脱敏配置 =====
        \(configText)

        ===== 告警存档（不受「全部清除」影响）=====
        \(diagnosticsArchiveText)

        ===== 运行指标流水（每分钟一行，近 4 小时）=====
        \(metricsTableText)

        ===== 内核日志 =====
        \(kernelLogs)
        """
        let home = NSHomeDirectory()
        let text = diagnostics
            .replacingOccurrences(of: home, with: "~")
            // 配置段是 JSONSerialization 的输出，`/` 被转义成 `\/`：规则集路径里的用户名按原形换不掉，
            // 两版导出（含「可公开分享」）都会把 `\/Users\/<用户名>` 带出去。
            .replacingOccurrences(of: home.replacingOccurrences(of: "/", with: "\\/"), with: "~")
        guard forSharing else { return text }
        let names = nodes.enumerated().map { ($1.name, "节点#\($0 + 1)") }
            + configItems.enumerated().map { ($1.name, "配置#\($0 + 1)") }
        return DiagnosticRedactor.redactText(text, replacing: names)
    }

    /// 告警存档的可读渲染。只取最近 60 条——更久的在文件里，导出不必全带。
    private var diagnosticsArchiveText: String {
        let records = diagnosticsJournal.records().suffix(60)
        guard !records.isEmpty else { return "（无告警记录）" }
        return records.map { record in
            let time = record.t.formatted(.iso8601.timeZone(separator: .omitted))
            return "\(time) [\(record.level)] \(record.title)：\(record.detail ?? "")"
        }.joined(separator: "\n")
    }

    /// 指标流水的表格渲染。
    ///
    /// **这是为"事后定位"准备的**：光看某一时刻的快照说明不了问题，
    /// 要看的是"CPU 从什么时候开始涨、涨的时候在哪个页面、哪个刷新源在猛发"。
    /// 近 4 小时（240 行）够覆盖绝大多数"刚才怎么突然卡了"，
    /// 更久的历史在 metrics.ndjson 里。
    private var metricsTableText: String {
        let samples = metricsJournal.samples().suffix(240)
        guard !samples.isEmpty else { return "（尚无指标，应用启动不足一分钟）" }
        let header = "时刻      CPU%  峰值%  user 主线程  RSS  线程  连接  日志  网卡MB"
            + "  连接发布 流量发布 日志发布  页面 / 订阅 / 接管"
        let rows = samples.map { s -> String in
            let time = s.t.formatted(.dateTime.hour().minute().second())
            return String(
                format: "%@  %5.2f %6.2f %5.2f %6.2f %5d %5d %5d %5d %8.2f %9d %8d %8d  %@ / %@ / %@",
                time, s.cpu, s.peak, s.usr, s.main, s.rss, s.th, s.conns, s.logs, s.net,
                s.pubConn, s.pubTraffic, s.pubLogs,
                s.page ?? "无窗口", s.subs, s.mode
            )
        }
        return ([header] + rows).joined(separator: "\n")
    }

    /// 指标流水在磁盘上的位置，显示给用户看。
    var metricsArchivePath: String {
        Self.abbreviatedHomePath(metricsJournal.fileURL)
    }

    /// - Parameter password: 非空时整份备份按口令加密（`BackupEncryption`），留空导出明文 JSON（旧行为）。
    func exportBackup(password: String? = nil) async throws -> Data {
        var caches: [UUID: Data] = [:]
        for source in subscriptions {
            if let data = try await storage.readIfPresent(from: storage.cacheURL(for: source)) {
                caches[source.id] = data
            }
        }
        let settings = BackupSettings(
            selectedNodeID: selectedNodeID,
            testURL: testURLString,
            preferredMode: preferredMode,
            tunSettings: tunSettings,
            dnsSettings: dnsSettings,
            subscriptionUpdateSettings: subscriptionUpdateSettings,
            ruleSetSettings: ruleSetSettings,
            outboundMode: outboundMode,
            groupSelections: groupSelections,
            activeConfigID: activeConfigID,
            speedTestMethod: speedTestMethod,
            configSelections: Self.encodeSelectionMemory(configSelectionMemory)
        )
        let plain = try JSONEncoder.sorted.encode(KongshanBackup(
            version: KongshanBackup.currentVersion,
            createdAt: now(),
            subscriptions: subscriptions,
            manualNodes: manualNodes,
            settings: settings,
            routingSettings: routingSettings,
            subscriptionCaches: caches
        ))
        guard let password, !password.isEmpty else { return plain }
        return try BackupEncryption.seal(plain, password: password)
    }

    /// - Parameter password: 加密备份的口令；明文备份忽略它。
    func importBackup(_ data: Data, password: String? = nil) async {
        guard status == .off, !isBusy else {
            errorMessage = "请先停止代理和内核，再导入备份"
            return
        }
        do {
            var data = data
            if BackupEncryption.isEncrypted(data) {
                guard let password, !password.isEmpty else {
                    errorMessage = "这是加过密的备份，需要输入导出时设的口令"
                    return
                }
                data = try BackupEncryption.open(data, password: password)
            }
            let backup = try KongshanBackup.decodeValidated(from: data)
            let settings = backup.settings
            let persisted = PersistedSettings(
                selectedNodeID: settings.selectedNodeID,
                testURL: settings.testURL,
                preferredMode: settings.preferredMode,
                tunSettings: settings.tunSettings,
                dnsSettings: settings.dnsSettings,
                subscriptionUpdateSettings: settings.subscriptionUpdateSettings,
                ruleSetSettings: settings.ruleSetSettings,
                outboundMode: settings.outboundMode,
                groupSelections: settings.groupSelections,
                activeConfigID: settings.activeConfigID,
                latencyTestMethod: settings.speedTestMethod,
                menuBarIconStyle: menuBarIconStyle,
                // 备份不含端口：那是本机运行时状态，导入别的机器的备份不该顶掉本机端口。
                proxyRelayPort: preferredRelayPort,
                configSelections: settings.configSelections
            )

            var importedNodes = backup.manualNodes
            var importedGroups: [UUID: [PolicyGroup]] = [:]
            var importedRules: [UUID: [SubscriptionRule]] = [:]
            for source in backup.subscriptions {
                guard let yamlData = backup.subscriptionCaches[source.id],
                      let yaml = String(data: yamlData, encoding: .utf8) else { continue }
                let converted = try ClashSubscriptionConverter.convert(yaml: yaml, sourceID: source.id)
                importedNodes.append(contentsOf: converted.nodes)
                importedGroups[source.id] = converted.policyGroups
                importedRules[source.id] = converted.subscriptionRules
            }

            try await storage.prepare()
            let filePayloads: [(URL, Data)] = [
                (subscriptionsURL, try JSONEncoder.sorted.encode(backup.subscriptions)),
                (manualNodesURL, try JSONEncoder.sorted.encode(backup.manualNodes)),
                (settingsURL, try JSONEncoder.sorted.encode(persisted)),
                (rulesURL, try JSONEncoder.sorted.encode(backup.routingSettings))
            ] + backup.subscriptions.compactMap { source in
                backup.subscriptionCaches[source.id].map { (storage.cacheURL(for: source), $0) }
            }
            var snapshots: [FileSnapshot] = []
            for item in filePayloads {
                snapshots.append(FileSnapshot(
                    url: item.0,
                    data: try await storage.readIfPresent(from: item.0)
                ))
            }
            let oldRoutingSettings = routingSettings
            do {
                for (url, payload) in filePayloads {
                    try await storage.writeAtomically(payload, to: url)
                }
                try await syncSSHProxyConfiguration(for: backup.routingSettings)
            } catch {
                for snapshot in snapshots {
                    if let old = snapshot.data {
                        try? await storage.writeAtomically(old, to: snapshot.url)
                    } else {
                        try? FileManager.default.removeItem(at: snapshot.url)
                    }
                }
                try? await syncSSHProxyConfiguration(for: oldRoutingSettings)
                throw error
            }

            subscriptions = backup.subscriptions
            nodes = importedNodes
            discoveredPolicyGroups = importedGroups
            discoveredRules = importedRules
            selectedNodeID = settings.selectedNodeID
            testURLString = settings.testURL
            preferredMode = settings.preferredMode
            tunSettings = settings.tunSettings
            dnsSettings = settings.dnsSettings
            subscriptionUpdateSettings = settings.subscriptionUpdateSettings
            ruleSetSettings = settings.ruleSetSettings
            outboundMode = settings.outboundMode
            groupSelections = settings.groupSelections
            configSelectionMemory = Self.decodeSelectionMemory(settings.configSelections)
            activeConfigID = settings.activeConfigID
            speedTestMethod = settings.speedTestMethod
            routingSettings = backup.routingSettings
            delays = [:]
            ensureActiveConfig()
            await rescheduleSubscriptionUpdates()
            errorMessage = nil
        } catch {
            errorMessage = "导入备份失败：\(error.localizedDescription)"
        }
    }

    func dismissError() {
        errorMessage = nil
        if case .failed = status, activeModes.isEmpty { status = .off }
    }

    func clearWarnings() {
        warnings.removeAll(keepingCapacity: false)
    }

    /// 消息条数上限。App 常驻运行，断流重连、订阅刷新等都会产生消息，
    /// 不封顶的话消息页会无限增长（内存 + 列表渲染都吃亏）。
    private static let warningLimit = 200

    /// 唯一的告警写入口：**去重 + 封顶**。
    /// 别再写 `warnings = xxx`——那会把其它模块刚产生的消息一起抹掉（订阅刷新曾这样吞掉内核告警）。
    private func appendWarning(_ message: String) {
        appendWarnings([message])
    }

    /// 某类失败后来恢复了：按前缀清掉对应告警，免得列表里一直挂着早已不成立的失败。
    private func clearWarnings(withPrefix prefix: String) {
        warnings.removeAll { $0.hasPrefix(prefix) }
    }

    /// 订阅转换的兼容性提示不带订阅名，几个订阅一起刷新时分不清是谁的；补上名字。
    static func attributed(_ warnings: [String], to subscriptionName: String) -> [String] {
        warnings.map { warning in
            guard warning.hasPrefix("订阅兼容性：") else { return warning }
            return "订阅「\(subscriptionName)」兼容性：" + warning.dropFirst("订阅兼容性：".count)
        }
    }

    /// 订阅更新失败告警的统一前缀（与 `SubscriptionService` 的缓存兜底文案一致），成功后据此清除。
    static func subscriptionFailurePrefix(_ name: String) -> String {
        "订阅「\(name)」更新失败"
    }

    /// 某个订阅的规则集告警前缀。
    private func ruleSetWarningPrefix(for sourceID: UUID) -> String {
        let name = subscriptions.first { $0.id == sourceID }?.name ?? "未知订阅"
        return "订阅「\(name)」："
    }

    private func appendWarnings(_ messages: [String]) {
        for message in messages where !warnings.contains(message) {
            warnings.append(message)
        }
        if warnings.count > Self.warningLimit {
            warnings.removeFirst(warnings.count - Self.warningLimit)
        }
    }

    func nodes(for source: SubscriptionSource) -> [ProxyNode] {
        nodes.filter { $0.sourceID == source.id }
    }

    var manualNodes: [ProxyNode] {
        nodes.filter { $0.sourceID == nil }
    }

    private func rescheduleSubscriptionUpdates(notBefore: Date? = nil) async {
        nextSubscriptionUpdateAt = await subscriptionUpdateScheduler.schedule(
            sources: subscriptions.filter(\.autoUpdate),
            settings: subscriptionUpdateSettings,
            notBefore: notBefore
        ) { [weak self] in
            await self?.runScheduledSubscriptionRefresh()
        }
    }

    private func runScheduledSubscriptionRefresh() async {
        if isBusy {
            await rescheduleSubscriptionUpdates(notBefore: now().addingTimeInterval(15 * 60))
            return
        }
        // 没网（多半是睡眠中的暗唤醒，或刚醒 Wi-Fi 还没连上）：不去撞离线失败、也不弹通知，
        // 过 5 分钟再看。真正醒来联网后自然会更新。
        guard await networkAvailability() else {
            await rescheduleSubscriptionUpdates(notBefore: now().addingTimeInterval(5 * 60))
            return
        }
        let hadFailures = await performSubscriptionRefresh(notifyOnFailure: true, automaticOnly: true)
        await rescheduleSubscriptionUpdates(
            notBefore: hadFailures ? now().addingTimeInterval(15 * 60) : nil
        )
    }

    /// 读一个持久化文件并解码。
    ///
    /// F2：此前四个文件共用一个 `try`，任一损坏就整体抛出、启动停在"启动恢复失败"——
    /// 不说是哪个文件、不隔离、也不保留；而下一次正常写入会把它直接覆盖掉，
    /// 里面可能还有能人工救回的订阅链接与节点。
    ///
    /// 现在每个文件独立成败：解码失败 → **把原文改名保留** → 点名告警 → 该项回默认值 →
    /// 启动继续。读失败（权限等）只告警不隔离——文件可能完好，只是这一刻读不到。
    private func loadPersisted<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        label: String
    ) async -> T? {
        let data: Data?
        do {
            data = try await storage.readIfPresent(from: url)
        } catch {
            appendWarning("\(label)读取失败：\(error.localizedDescription)；该项这次使用默认值")
            return nil
        }
        guard let data else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let quarantined = try? await storage.quarantineCorrupt(url)
            let kept = quarantined.map { "，原文已保留为 \($0.lastPathComponent)" } ?? ""
            appendWarning("\(label)已损坏，无法解析\(kept)；该项已回到默认值")
            recordRuntimeEvent(
                level: .warning,
                title: "\(label)损坏",
                detail: "\(url.lastPathComponent)：\(error.localizedDescription)\(kept)"
            )
            return nil
        }
    }

    private func loadPersistedState() async throws {
        Task { await loadBundledCoreVersionIfNeeded() }   // 后台读内核版本，不阻塞加载
        if let decoded = await loadPersisted([SubscriptionSource].self, from: subscriptionsURL, label: "订阅列表") {
            subscriptions = decoded
        }
        // 在册清单已就绪、还没去读任何缓存——这是清孤儿的唯一安全时点。
        let orphans = await storage.removeOrphanSubscriptionCaches(keeping: subscriptions)
        if !orphans.isEmpty {
            recordRuntimeEvent(
                title: "已清理订阅缓存孤儿",
                detail: "移除 \(orphans.count) 个不再对应任何订阅的缓存文件"
            )
        }
        if let decoded = await loadPersisted([ProxyNode].self, from: manualNodesURL, label: "自建节点") {
            nodes = decoded
        }
        for source in subscriptions {
            guard let data = try await storage.readIfPresent(from: storage.cacheURL(for: source)),
                  let yaml = String(data: data, encoding: .utf8) else {
                continue
            }
            // 大订阅的 YAML（上百节点 + 数千规则）解析很重，放到后台线程做，
            // 别在主 actor 上同步解析，否则启动时界面会卡住转圈。
            let sourceID = source.id
            let converted = await Task.detached(priority: .userInitiated) {
                try? ClashSubscriptionConverter.convert(yaml: yaml, sourceID: sourceID)
            }.value
            guard let result = converted else { continue }
            nodes.append(contentsOf: result.nodes)
            appendWarnings(result.warnings)
            // 重启后配置自带的策略组与规则也要从缓存恢复，否则生效配置的策略/规则会是空的。
            discoveredPolicyGroups[source.id] = result.policyGroups
            discoveredRules[source.id] = result.subscriptionRules
            discoveredRuleProviders[source.id] = result.ruleProviders
            discoveredMatchTargets[source.id] = result.matchTarget
        }
        if let settings = await loadPersisted(PersistedSettings.self, from: settingsURL, label: "设置") {
            selectedNodeID = settings.selectedNodeID
            testURLString = settings.testURL
            speedTestMethod = settings.latencyTestMethod ?? .urlTest
            preferredMode = settings.preferredMode ?? .systemProxy
            tunSettings = settings.tunSettings ?? .defaults
            dnsSettings = settings.dnsSettings ?? .defaults
            subscriptionUpdateSettings = settings.subscriptionUpdateSettings ?? .defaults
            ruleSetSettings = settings.ruleSetSettings ?? .defaults
            outboundMode = settings.outboundMode ?? .rule
            groupSelections = settings.groupSelections ?? [:]
            configSelectionMemory = Self.decodeSelectionMemory(settings.configSelections)
            activeConfigID = settings.activeConfigID
            preferredRelayPort = settings.proxyRelayPort
            menuBarIconStyle = settings.menuBarIconStyle ?? .peak
            autoRestoreOnLaunch = settings.autoRestoreOnLaunch ?? false
            lanSharing = settings.lanSharing ?? .defaults
            lastActiveModes = settings.lastActiveModes ?? []
            if let deadline = settings.diagnosticModeEndsAt, deadline > now() {
                diagnosticModeEndsAt = deadline
                scheduleDiagnosticModeExpiry()
            } else {
                diagnosticModeEndsAt = nil
            }
        }
        if let decoded = await loadPersisted(RoutingSettings.self, from: rulesURL, label: "分流规则") {
            // `validated()` 会抛：文件解码得出来、但内容本身不合法（如非法 CIDR）。
            // 这跟"文件损坏"是两回事，所以**不隔离原文**——它是完好的、只是内容有问题，
            // 留在原处用户还能自己改。回默认规则并说清楚。
            do {
                routingSettings = try decoded.validated()
            } catch {
                appendWarning("分流规则未通过校验（\(error.localizedDescription)）；本次使用默认规则")
                recordRuntimeEvent(
                    level: .warning,
                    title: "分流规则未通过校验",
                    detail: error.localizedDescription
                )
            }
        }
        // 运行事件本来就是"有就读、没有算了"，损坏时静默回空即可——它不承载用户数据。
        if let data = try? await storage.readIfPresent(from: runtimeEventsURL),
           let decoded = try? JSONDecoder().decode([RuntimeEvent].self, from: data) {
            runtimeEvents = Array(decoded.suffix(Self.runtimeEventLimit))
        }
        ensureActiveConfig()
        await loadSubscriptionRuleSetCaches()
    }

    private static let runtimeEventLimit = 200

    /// 取证存档在磁盘上的位置，显示给用户看。用 `~` 缩写，界面上不铺开完整家目录。
    var diagnosticsArchivePath: String {
        Self.abbreviatedHomePath(diagnosticsJournal.fileURL)
    }

    /// 在访达里选中两份存档。文件还不存在（从未记过）时退到所在目录，别弹一个空选择。
    func revealArchivesInFinder() {
        let urls = [diagnosticsJournal.fileURL, metricsJournal.fileURL]
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting([diagnosticsJournal.fileURL.deletingLastPathComponent()])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(existing)
        }
    }

    static func abbreviatedHomePath(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// 只清界面上的事件列表。**取证存档（`diagnostics.ndjson`）刻意不清**：
    /// 2026-09-01 排查时，21 小时 CPU 异常的证据就是被这个按钮抹掉的，
    /// 只剩 0.20% 可归因。用户要的是"消息页清爽"，不是"销毁证据"。
    func clearRuntimeEvents() {
        runtimeEvents.removeAll(keepingCapacity: false)
        scheduleRuntimeEventsPersist()
    }

    func recordRuntimeEvent(
        level: RuntimeEvent.Level = .info,
        title: String,
        detail: String? = nil,
        previousPID: Int32? = nil,
        currentPID: Int32? = nil,
        announce: Bool = true
    ) {
        runtimeEvents.append(RuntimeEvent(
            timestamp: now(),
            level: level,
            title: title,
            detail: detail,
            previousPID: previousPID,
            currentPID: currentPID
        ))
        if runtimeEvents.count > Self.runtimeEventLimit {
            runtimeEvents.removeFirst(runtimeEvents.count - Self.runtimeEventLimit)
        }
        scheduleRuntimeEventsPersist()
        // 存档收全部告警，提醒则可以按 `announce` 关掉。两者刻意不对称：
        // 存档是给排查用的，漏一条就少一条线索；提醒会打断用户，
        // 自愈型事件和"已经另发过通知"的事件都不该再弹一次。
        guard level != .info else { return }
        archive(level: level, title: title, detail: detail, at: now())
        guard announce else { return }
        announceIfNotThrottled(title: title, detail: detail, at: now())
    }

    /// 落存档。**先于提醒、且不受提醒成败影响**：提醒可能因为未授权而抛错，
    /// 存档不能跟着一起丢——恰恰是没人看着的时候，存档才最重要。
    private func archive(
        level: RuntimeEvent.Level,
        title: String,
        detail: String?,
        at date: Date
    ) {
        diagnosticsJournal.append(DiagnosticsJournal.Record(
            t: date,
            level: level.rawValue,
            title: title,
            detail: detail
        ))
    }

    private func announceIfNotThrottled(title: String, detail: String?, at date: Date) {
        guard shouldNotify(title: title, at: date) else { return }
        let body = detail ?? "详情见消息页"
        Task { [notificationSender] in
            try? await notificationSender.send(title: title, body: body)
        }
    }

    /// 同一标题在冷却期内只提醒一次。返回 true 时**顺带记下时间**——
    /// 判断与记录分开写，早晚会漏掉一处。
    private func shouldNotify(title: String, at date: Date) -> Bool {
        if let last = lastNotifiedAt[title],
           date.timeIntervalSince(last) < Self.notificationCooldown {
            return false
        }
        lastNotifiedAt[title] = date
        return true
    }

    private func scheduleRuntimeEventsPersist() {
        persistRuntimeEventsTask?.cancel()
        persistRuntimeEventsTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.persistRuntimeEventsTask = nil
            try? await self.persistRuntimeEvents()
        }
    }

    private func persistRuntimeEvents() async throws {
        try await storage.writeAtomically(
            try JSONEncoder.sorted.encode(runtimeEvents),
            to: runtimeEventsURL
        )
    }

    private func flushRuntimeEventsIfNeeded() async {
        guard persistRuntimeEventsTask != nil else { return }
        persistRuntimeEventsTask?.cancel()
        persistRuntimeEventsTask = nil
        try? await persistRuntimeEvents()
    }

    private var runtimeEventDiagnosticText: String {
        guard !runtimeEvents.isEmpty else { return "无" }
        return runtimeEvents.map { event in
            var fields = [event.timestamp.formatted(.iso8601), event.title]
            if let detail = event.detail { fields.append(detail) }
            if event.previousPID != nil || event.currentPID != nil {
                fields.append("PID \(event.previousPID.map { String($0) } ?? "-") -> \(event.currentPID.map { String($0) } ?? "-")")
            }
            return fields.joined(separator: " | ")
        }.joined(separator: "\n")
    }

    /// 毫秒级耗时文案。事件里要能一眼看出是 0.4 秒还是 4 秒。
    static func elapsedText(_ duration: Duration) -> String {
        let ms = Double(duration.components.seconds) * 1000
            + Double(duration.components.attoseconds) / 1e15
        return ms < 1000
            ? String(format: "%.0f 毫秒", ms)
            : String(format: "%.1f 秒", ms / 1000)
    }

    private func runtimeModeDescription(_ modes: Set<ProxyMode>) -> String {
        let names = [ProxyMode.systemProxy, .tun].filter(modes.contains).map(\.displayName)
        return names.isEmpty ? "未接管" : names.joined(separator: " + ")
    }

    private func recordConfigurationApplied(operation: String) {
        recordRuntimeEvent(title: "\(operation)已应用", currentPID: monitoredCorePID)
    }

    private func persistSubscriptions() async throws {
        try await storage.writeAtomically(
            try JSONEncoder.sorted.encode(subscriptions),
            to: subscriptionsURL
        )
    }

    private func persistManualNodes() async throws {
        try await storage.writeAtomically(
            try JSONEncoder.sorted.encode(manualNodes),
            to: manualNodesURL
        )
    }

    private func persistSettings() async throws {
        try await storage.writeAtomically(
            try JSONEncoder.sorted.encode(PersistedSettings(
                selectedNodeID: selectedNodeID,
                testURL: testURLString,
                preferredMode: preferredMode,
                tunSettings: tunSettings,
                dnsSettings: dnsSettings,
                subscriptionUpdateSettings: subscriptionUpdateSettings,
                ruleSetSettings: ruleSetSettings,
                outboundMode: outboundMode,
                groupSelections: groupSelections,
                activeConfigID: activeConfigID,
                latencyTestMethod: speedTestMethod,
                menuBarIconStyle: menuBarIconStyle,
                proxyRelayPort: preferredRelayPort,
                diagnosticModeEndsAt: diagnosticModeEndsAt,
                autoRestoreOnLaunch: autoRestoreOnLaunch,
                lanSharing: lanSharing,
                lastActiveModes: lastActiveModes,
                configSelections: Self.encodeSelectionMemory(configSelectionMemory)
            )),
            to: settingsURL
        )
    }

    /// 切节点等高频操作 500ms 防抖落盘。立即生效靠 Clash API 的 select 已发出；
    /// 落盘只关乎重启后恢复——延迟 500ms 用户无感知，但能避免连续点选时每次都同步 IO。
    private func schedulePersistSettingsDebounced() {
        persistSettingsTask?.cancel()
        persistSettingsTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.persistSettingsTask = nil
            try? await self.persistSettings()
        }
    }

    /// 退出前调用：取消未完成的防抖并立即落盘，确保最后一次切节点不丢。
    private func flushPersistSettingsIfNeeded() async {
        if persistSettingsTask != nil {
            persistSettingsTask?.cancel()
            persistSettingsTask = nil
            try? await persistSettings()
        }
    }

    private func persistRoutingSettings() async throws {
        try await persistRoutingSettings(routingSettings)
    }

    private func persistRoutingSettings(_ settings: RoutingSettings) async throws {
        try await storage.writeAtomically(
            try JSONEncoder.sorted.encode(settings),
            to: rulesURL
        )
    }

    private func syncSSHProxyConfiguration() async throws {
        try await syncSSHProxyConfiguration(for: routingSettings)
    }

    private func syncSSHProxyConfiguration(for settings: RoutingSettings) async throws {
        let targets = settings.sshProxyTargets
        guard status == .on, runtime != nil, !targets.isEmpty else {
            try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
            if status != .on || !activeModes.contains(.systemProxy) { proxyRelay.stop() }
            return
        }
        let relayPort = try await proxyRelay.start(preferredPort: preferredRelayPort)
        if preferredRelayPort != relayPort {
            preferredRelayPort = relayPort
            try? await persistSettings()
        }
        await applySSHProxyTargets(targets, relayPort: relayPort)
    }

    static let sshProxyWarningPrefix = "SSH 代理规则未生效，代理照常运行："

    /// 写入 SSH 代理规则（~/.ssh/config 顶部的 Include 段与 kongshan-proxy.conf）。
    ///
    /// **写不进去只告警，不拖垮代理**：它只影响「连那几台机器的 ssh 走不走代理」，不是代理本身的前置条件。
    /// 2026-11-29 用户把 ~/.ssh/config 改成指向 dotfiles 的符号链接做两台同步，管理器按设计拒绝改链接、抛错，
    /// 原先启动路径直接 `try`，整个代理起不来；用户决定只告警，也不去改那个链接（方案 C）。
    private func applySSHProxyTargets(_ targets: [SSHProxyTarget], relayPort: UInt16) async {
        do {
            try await sshProxyConfigManager.apply(targets: targets, relayPort: relayPort)
            clearWarnings(withPrefix: Self.sshProxyWarningPrefix)
        } catch {
            clearWarnings(withPrefix: Self.sshProxyWarningPrefix)
            appendWarning(Self.sshProxyWarningPrefix + error.localizedDescription)
        }
    }

    private func restoreOldSystemConfiguration(
        config: Data,
        client: ClashAPIClient,
        updateError: Error,
        operation: String
    ) async {
        if activeModes.contains(.tun) {
            await restoreOldTUNConfiguration(
                config: config,
                client: client,
                updateError: updateError,
                operation: operation
            )
            return
        }
        do {
            try await singBoxProcess.restart(config: config)
            try await verifyKernel(client, config: config)
            currentConfig = config
            status = .on
            errorMessage = "应用\(operation)失败，已恢复旧配置：\(updateError.localizedDescription)"
            markRuntimeStarted()
            await armRunningSystemCoreIfAvailable()
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            recordRuntimeEvent(
                level: .warning,
                title: "\(operation)应用失败，已回滚",
                detail: updateError.localizedDescription,
                currentPID: monitoredCorePID
            )
        } catch {
            await singBoxProcess.stop()
            let restoreFailures = await restoreTakeoversDuringRollback()
            let restoreMessage = restoreFailures.isEmpty
                ? "系统代理已恢复"
                : "以下系统设置未能还原，请手工清空或重开 kongshan 自动重试：" + restoreFailures.joined(separator: "；")
            clearRuntimeState()
            setFailure(
                "\(operation)更新失败且旧配置无法恢复：\(updateError.localizedDescription)；\(error.localizedDescription)；\(restoreMessage)"
            )
            recordRuntimeEvent(
                level: .error,
                title: "\(operation)应用与回滚均失败",
                detail: "更新失败：\(updateError.localizedDescription)；回滚失败：\(error.localizedDescription)；\(restoreMessage)"
            )
        }
    }

    private func restoreOldTUNConfiguration(
        config: Data,
        client: ClashAPIClient,
        updateError: Error,
        operation: String
    ) async {
        let modes = activeModes
        let previousPID = monitoredCorePID
        await cancelCoreExitMonitoring()
        suspendDashboardMonitoring()
        suspendLogMonitoring()
        do {
            try await stopTUN()
            activeModes = []
            let record = try await startTUN(config: config)
            activeModes = modes
            try await verifyKernel(client, config: config)
            currentConfig = config
            status = .on
            errorMessage = "应用\(operation)失败，已恢复旧配置：\(updateError.localizedDescription)"
            markRuntimeStarted()
            await armCoreExitMonitoring(pid: record.pid)
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            recordRuntimeEvent(
                level: .warning,
                title: "\(operation)应用失败，已回滚",
                detail: updateError.localizedDescription,
                previousPID: previousPID,
                currentPID: record.pid
            )
        } catch {
            var restoreFailures: [String] = []
            do {
                try await stopTUN()
            } catch let stopError {
                restoreFailures.append("TUN 内核：\(stopError.localizedDescription)")
            }
            restoreFailures += await restoreTakeoversDuringRollback()
            clearRuntimeState()
            let restoreNote = rollbackRestoreNote(restoreFailures)
            setFailure(
                "\(operation)更新失败且旧 TUN 配置无法恢复：\(updateError.localizedDescription)；\(error.localizedDescription)\(restoreNote)"
            )
            recordRuntimeEvent(
                level: .error,
                title: "\(operation)应用与 TUN 回滚均失败",
                detail: "更新失败：\(updateError.localizedDescription)；回滚失败：\(error.localizedDescription)\(restoreNote)"
            )
        }
    }

    private func reloadTUNConfiguration(
        newConfig: Data,
        oldConfig: Data,
        client: ClashAPIClient,
        operation: String
    ) async -> Bool {
        let previousModes = activeModes
        let previousPID = monitoredCorePID
        await cancelCoreExitMonitoring()
        suspendDashboardMonitoring()
        suspendLogMonitoring()
        do {
            try await stopTUN()
            activeModes = []
        } catch {
            status = .on
            errorMessage = "应用\(operation)失败，旧 TUN 配置仍在运行：\(error.localizedDescription)"
            if let previousPID { await armCoreExitMonitoring(pid: previousPID) }
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            return false
        }

        var newConfigurationRecord: PrivilegedProcessRecord?
        do {
            let record = try await startTUN(config: newConfig)
            newConfigurationRecord = record
            activeModes = previousModes
            try await verifyKernel(client, config: newConfig)
            currentConfig = newConfig
            await armCoreExitMonitoring(pid: record.pid)
            recordRuntimeEvent(
                title: "\(operation)已重载",
                previousPID: previousPID,
                currentPID: record.pid
            )
            return true
        } catch {
            let updateError = error
            if let newConfigurationRecord {
                do {
                    try await stopTUN()
                    activeModes = []
                } catch let stopError {
                    currentConfig = newConfig
                    activeModes = previousModes
                    await armCoreExitMonitoring(pid: newConfigurationRecord.pid)
                    setFailure(
                        "新 TUN 配置健康检查失败且无法停止：\(updateError.localizedDescription)；\(stopError.localizedDescription)"
                    )
                    return false
                }
            }

            do {
                let record = try await startTUN(config: oldConfig)
                activeModes = previousModes
                try await verifyKernel(client, config: oldConfig)
                currentConfig = oldConfig
                status = .on
                errorMessage = "应用\(operation)失败，已恢复旧 TUN 配置：\(updateError.localizedDescription)"
                markRuntimeStarted()
                await armCoreExitMonitoring(pid: record.pid)
                resumeDashboardMonitoringIfNeeded()
                resumeLogMonitoringIfNeeded()
                recordRuntimeEvent(
                    level: .warning,
                    title: "\(operation)重载失败，已回滚",
                    detail: updateError.localizedDescription,
                    previousPID: previousPID,
                    currentPID: record.pid
                )
                return false
            } catch let rollbackError {
                var restoreFailures: [String] = []
                // start 失败时默认 launcher 也会清理临时记录；再次 stop 是幂等安全网。
                do {
                    try await stopTUN()
                } catch let stopError {
                    restoreFailures.append("TUN 内核：\(stopError.localizedDescription)")
                }
                // TUN 已经起不来了，接管的系统 DNS 不还原会导致全网解析瘫痪。
                restoreFailures += await restoreTakeoversDuringRollback()
                clearRuntimeState()
                let restoreNote = rollbackRestoreNote(restoreFailures)
                setFailure(
                    "\(operation)更新失败且旧 TUN 配置无法恢复：\(updateError.localizedDescription)；\(rollbackError.localizedDescription)\(restoreNote)"
                )
                recordRuntimeEvent(
                    level: .error,
                    title: "\(operation)重载与回滚均失败",
                    detail: "更新失败：\(updateError.localizedDescription)；回滚失败：\(rollbackError.localizedDescription)\(restoreNote)",
                    previousPID: previousPID
                )
                return false
            }
        }
    }

    private func replaceNodes(_ newNodes: [ProxyNode], for sourceID: UUID) {
        nodes.removeAll { $0.sourceID == sourceID }
        nodes.append(contentsOf: newNodes)
    }

    private func resumeDashboardMonitoringIfNeeded() {
        guard !dashboardMonitorConsumers.isEmpty,
              status == .on,
              let client = clashAPIClient else {
            return
        }
        // `/connections` 那条单独判断：连接页开合时要能精确接管 / 交还，
        // 不能因为流量流还在跑就整体跳过。
        defer { resumeDashboardConnectionStreamIfNeeded(client: client) }
        guard dashboardTasks.isEmpty else { return }

        let trafficTask = Task { [weak self] in
            do {
                let stream = await client.trafficStream()
                for try await sample in stream {
                    guard !Task.isCancelled else { return }
                    self?.receiveTraffic(sample)
                }
                if !Task.isCancelled {
                    self?.dashboardStreamEnded("流量推送已断开")
                }
            } catch {
                if !Task.isCancelled {
                    self?.dashboardStreamEnded("流量推送已断开：\(error.localizedDescription)")
                }
            }
        }
        let versionTask = Task { [weak self] in
            guard let version = try? await client.version(), !Task.isCancelled else { return }
            self?.coreVersion = Self.normalizedCoreVersion(version)
        }
        dashboardTasks = [trafficTask, versionTask]
    }

    /// 仪表盘不在屏幕上时（关窗、切到别的页，只剩菜单栏）`/connections` 的推送间隔。
    /// 这时这条流只喂会话累计量与每分钟指标：累计量是内核计数器，隔 5 秒取一次不丢字节；
    /// 连接数、内核内存只有仪表盘显示。每帧都是整张连接表的 JSON，1 秒一帧就是每秒全量解析一遍。
    static let backgroundConnectionStreamInterval = 5_000

    static func dashboardConnectionStreamInterval(dashboardOnScreen: Bool) -> Int {
        dashboardOnScreen ? 1_000 : backgroundConnectionStreamInterval
    }

    /// 仪表盘的 `/connections` 订阅。连接页开着时**不开**——那条流已经在供总量了，
    /// 同一份 payload 每秒解析两遍正是连接页 CPU 偏高的后台那一半。
    private func resumeDashboardConnectionStreamIfNeeded(client: ClashAPIClient) {
        guard !connectionsFeedActive, dashboardConnectionTask == nil else { return }
        let interval = Self.dashboardConnectionStreamInterval(
            dashboardOnScreen: dashboardMonitorConsumers.contains(.dashboard)
        )
        dashboardConnectionInterval = interval
        dashboardConnectionTask = Task { [weak self] in
            do {
                let stream = await client.connectionStream(intervalMilliseconds: interval)
                for try await snapshot in stream {
                    guard !Task.isCancelled else { return }
                    // 同样的等值判断：连接数和内存占用在空闲时经常一秒都不变。
                    self?.receiveConnectionSnapshot(snapshot)
                }
                if !Task.isCancelled {
                    self?.dashboardStreamEnded("连接推送已断开")
                }
            } catch {
                if !Task.isCancelled {
                    self?.dashboardStreamEnded("连接推送已断开：\(error.localizedDescription)")
                }
            }
        }
    }

    private func suspendDashboardMonitoring() {
        dashboardRetryTask?.cancel()
        dashboardRetryTask = nil
        // 退避间隔不在这里复位：重连路径会经过本方法，复位会退化成 2 秒死循环。
        // 只有真正收到数据（receiveTraffic）才回到起始间隔。
        dashboardTasks.forEach { $0.cancel() }
        dashboardTasks.removeAll()
        dashboardConnectionTask?.cancel()
        dashboardConnectionTask = nil
    }

    /// **不看 `isLogsVisible`**。这条流不只喂日志页，还是 DNS 停摆与出站失败两个检测器的
    /// 唯一输入。原来跟着日志页开关，等于检测器几乎全程没有输入——
    /// 真机 2026-09-02 22:41 节点连续 276 次建连全失败（100%），
    /// 消息页一条记录都没有，正是因为那一刻没人开着日志页。
    ///
    /// 代价只有 websocket 收流与两次字符串判断；真正贵的是把行并进 `liveLogs`
    /// 引发的视图失效，那部分仍然只在日志页可见时才做（见 `receiveLog`）。
    private func resumeLogMonitoringIfNeeded() {
        guard status == .on,
              let client = clashAPIClient,
              logTask == nil else {
            return
        }

        // 内核推流固定至少订阅 .info（诊断模式下 .debug），保证异常检测器永远拿到建连分母；
        // 用户在日志页选的 logLevel 只控制入队 liveLogs 的显示门槛。
        let streamLevel: CoreLogLevel = isDiagnosticModeActive ? .debug : .info
        logTask = Task { [weak self] in
            do {
                let stream = await client.logStream(level: streamLevel)
                for try await entry in stream {
                    guard !Task.isCancelled else { return }
                    self?.receiveLog(entry)
                }
                if !Task.isCancelled {
                    self?.logStreamEnded("内核日志推送已断开")
                }
            } catch {
                if !Task.isCancelled {
                    self?.logStreamEnded("内核日志推送已断开：\(error.localizedDescription)")
                }
            }
        }
    }

    private func suspendLogMonitoring() {
        logRetryTask?.cancel()
        logRetryTask = nil
        logTask?.cancel()
        logTask = nil
        // 停止前把攒着的行补上：日志页是用户主动打开看的，最后 200ms 不该凭空消失。
        // 退出/切等级路径会先清空 liveLogs 再走到这里，那时 pendingLogs 已被丢弃，不会复活。
        logFlushTask?.cancel()
        logFlushTask = nil
        flushPendingLogs()
    }

    /// 日志行先攒着，按 `logFlushInterval` 成批并入 `liveLogs`。
    ///
    /// 逐行 append 的代价：`@Observable` 每次写入都失效整棵视图图，而内核忙起来
    /// （开着 info 等级 + 连接量大）一秒能推几十行 → 一秒几十次全量重排。
    /// 这比之前修掉的"每秒一次"严重一个数量级，而且正好发生在用户盯着日志页的时候。
    /// 攒批**不丢行**，只是最多晚 200ms 显示——日志页本来就是滚动流，没人能分辨。
    private static let logFlushInterval = Duration.milliseconds(200)

    /// 这行是否**可能**被任一检测器用到。只做子串判断、不解析，宁可放宽也不能漏：
    /// 判据必须覆盖 `DNSStallDetector.isResolutionStall` 与
    /// `OutboundFailureDetector.isAttemptLine/isFailedAttempt` 认的全部形态。
    /// 「connection to」同时覆盖 `open connection to`（尝试/失败）与
    /// `outbound connection to`（尝试计数），后者是失败率的分母，漏掉会让比例失真。
    static func mayConcernDetectors(_ message: String) -> Bool {
        message.contains("connection to") || message.contains("context deadline exceeded")
    }

    /// internal 而非 private：**检测器的输入就在这里分叉**，
    /// 「日志页关着时还能不能检测」这条性质断了不会有任何报错，只会安静地不再留证
    /// （真机 2026-09-02 因此丢掉一次 100% 建连失败的全部证据），需回归覆盖。
    func receiveLog(_ entry: CoreLogEntry) {
        logRetryDelay = 2
        logLinesSinceDiagnosticsTick += 1
        // 「找不到进程」不进日志页也不进落盘副本：系统代理下每条连接都有一句，没有信息量。
        // 每分钟行数仍按内核实际推送的算（上一行），指标口径不变。
        if KernelLogFolder.isProcessLookupNoise(entry.message) { return }
        mirrorTUNLogIfNeeded(entry)
        // 日志页关着时走廉价路径：先用最便宜的判据挡掉绝大多数行，命中了才解析。
        // 这条流为了留证而常开，不该顺带把 CPU 也常开——`LiveLogEntry` 每行要分配一个 UUID
        // 并做完整解析（host/category），而内核忙时一秒几十行。
        guard isLogsVisible && windowContentIsVisible else {
            guard Self.mayConcernDetectors(entry.message) else { return }
            let parsed = CoreLogLine.parse(entry.message)
            inspectForDNSStall(parsed)
            inspectForOutboundFailure(parsed)
            return
        }
        let live = LiveLogEntry(entry: entry)
        inspectForDNSStall(live.parsed)
        inspectForOutboundFailure(live.parsed)
        guard Self.logLevel(entry.level, meets: logLevel) else { return }
        pendingLogs.append(live)
        // 单次爆发也不能无限攒：超过上限的部分横竖会被 trim 掉，留着只是白占内存。
        if pendingLogs.count > KernelLogStore.defaultBufferedLineLimit {
            pendingLogs.removeFirst(pendingLogs.count - KernelLogStore.defaultBufferedLineLimit)
        }
        scheduleLogFlush()
    }

    private func scheduleLogFlush() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.logFlushInterval)
            guard let self, !Task.isCancelled else { return }
            self.logFlushTask = nil
            self.flushPendingLogs()
        }
    }

    private func flushPendingLogs() {
        guard windowContentIsVisible else { return }
        guard !pendingLogs.isEmpty else { return }
        publishCountLogs += 1
        liveLogs.append(contentsOf: pendingLogs)
        pendingLogs.removeAll(keepingCapacity: true)
        if liveLogs.count > KernelLogStore.defaultBufferedLineLimit {
            liveLogs.removeFirst(liveLogs.count - KernelLogStore.defaultBufferedLineLimit)
        }
    }

    private static let tunLogMirrorInterval = Duration.seconds(1)
    /// 落盘卡住时的积压上限。超出部分横竖来不及写，丢最旧的，不让内存跟着涨。
    private static let tunLogMirrorBacklogLimit = 20_000

    /// TUN 内核的输出由助手直写进它自己的目录，App 无法逐行过滤；断网刷屏时那份文件几分钟就被
    /// 截断一轮，断网前后的上下文随之丢失（真机 2026-09-26）。这里用本来就常开的日志流，
    /// 在 App 目录里留一份经 `KernelLogFolder` 折叠的副本（`sing-box-tun-stream.log`）。
    ///
    /// 只开系统代理时内核由 App 自己起，输出本来就经 App 落盘（同样折叠），不再抄一份。
    /// internal 而非 private：接线断了不会报错，只会安静地不再留日志，需回归覆盖。
    func mirrorTUNLogIfNeeded(_ entry: CoreLogEntry) {
        guard activeModes.contains(.tun) else { return }
        pendingTUNLogMirror.append(entry)
        if pendingTUNLogMirror.count > Self.tunLogMirrorBacklogLimit {
            pendingTUNLogMirror.removeFirst(pendingTUNLogMirror.count - Self.tunLogMirrorBacklogLimit)
        }
        scheduleTUNLogMirrorFlush()
    }

    private func scheduleTUNLogMirrorFlush() {
        guard tunLogMirrorTask == nil else { return }
        tunLogMirrorTask = Task { [weak self] in
            // 被取消（内核停止时要求立刻写）就提前醒来，照常落盘。
            try? await Task.sleep(for: Self.tunLogMirrorInterval)
            await self?.flushTUNLogMirror()
        }
    }

    /// 取走当前批次落盘。任务在写完**之后**才清空，保证批次按顺序写入；
    /// 写的期间又攒了新行，就再排下一批。
    private func flushTUNLogMirror() async {
        let batch = pendingTUNLogMirror
        pendingTUNLogMirror.removeAll(keepingCapacity: true)
        if !batch.isEmpty {
            do {
                try await kernelLogStore.appendStream(batch)
            } catch {
                let message = "内核日志写入失败：\(error.localizedDescription)"
                if warnings.last != message { appendWarning(message) }
            }
        }
        tunLogMirrorTask = nil
        if !pendingTUNLogMirror.isEmpty { scheduleTUNLogMirrorFlush() }
    }

    /// 内核停止时：写完剩下的行，折叠中的话补一条总结。
    /// internal 同 `mirrorTUNLogIfNeeded`，测试需要等它落盘后再读文件。
    func finishTUNLogMirror() async {
        while let running = tunLogMirrorTask {
            running.cancel()
            await running.value
            // 正常情况下任务结束前已自行置空；万一没有（如 self 已释放），这里兜住，免得空转。
            if tunLogMirrorTask == running { tunLogMirrorTask = nil }
        }
        if !pendingTUNLogMirror.isEmpty { await flushTUNLogMirror() }
        do {
            try await kernelLogStore.finish(source: .tunStream)
        } catch {
            let message = "内核日志写入失败：\(error.localizedDescription)"
            if warnings.last != message { appendWarning(message) }
        }
    }

    /// 丢弃尚未并入的日志行。切等级/清空/停止监控都要调用——
    /// 否则待发的旧行会在下一次 flush 时"复活"到已经清空的列表里。
    private func discardPendingLogs() {
        logFlushTask?.cancel()
        logFlushTask = nil
        pendingLogs.removeAll(keepingCapacity: false)
    }

    /// 断流后**无论日志页开没开都要重连**：这条流是检测器的唯一输入，
    /// 断了不重连等于检测器从此失明，而内核重启、网络抖动都会断它。
    /// 警告只在日志页可见时冒泡——没人看着的时候弹一串"推送已断开"只是噪音。
    private func logStreamEnded(_ message: String) {
        guard status == .on else { return }
        if isLogsVisible, warnings.last != message { appendWarning(message) }
        scheduleLogReconnect()
    }

    private func scheduleLogReconnect() {
        guard logRetryTask == nil else { return }
        let delay = logRetryDelay
        logRetryDelay = min(logRetryDelay * 2, 30)
        logRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.logRetryTask = nil
            guard self.status == .on else { return }
            self.suspendLogMonitoring()
            self.resumeLogMonitoringIfNeeded()
        }
    }

    func receiveConnectionSnapshot(_ snapshot: ConnectionSnapshot) {
        latestConnectionSnapshot = snapshot
        // 会话累计流量。这条流是唯一的权威来源，无论仪表盘是否可见都要喂——
        // 断一秒就永久少一秒的量，不像速率那样只是显示滞后。
        sessionTraffic.record(
            uploadTotal: snapshot.uploadTotal,
            downloadTotal: snapshot.downloadTotal
        )
        guard windowContentIsVisible, dashboardMetrics.shouldPublishConnectionSnapshot(snapshot) else { return }
        if activeConnectionCount != snapshot.connectionCount {
            activeConnectionCount = snapshot.connectionCount
        }
        if coreMemory != snapshot.memory { coreMemory = snapshot.memory }
        if sessionUpload != sessionTraffic.upload { sessionUpload = sessionTraffic.upload }
        if sessionDownload != sessionTraffic.download { sessionDownload = sessionTraffic.download }
    }

    /// 离屏快照用：直接摆好流量历史，不必真跑内核推流。
    func applyTrafficSnapshotFixture(minutes: [TrafficMinute], recent: [TrafficPoint]) {
        trafficMinuteAccumulator = TrafficMinuteAccumulator(minutes: minutes)
        recentTrafficPoints = recent
        trafficHistory = []
        trafficMinutes = []
    }

    /// 测试用：仪表盘 Observation 作用域的行为测试要能从外面喂速率样本。
    func receiveTrafficForTesting(_ sample: TrafficSample) {
        receiveTraffic(sample)
    }

    private func receiveTraffic(_ sample: TrafficSample) {
        dashboardRetryDelay = 2
        // `@Observable` 赋同样的值也会通知观察者 → 失效整棵视图图。空闲时速率长时间是 0，
        // 无条件写就是每秒一次纯白工的全量重排。等值判断在这里几乎总是命中。
        if windowContentIsVisible, dashboardMetrics.shouldPublishTrafficRates() {
            if uploadRate != sample.up { uploadRate = sample.up }
            if downloadRate != sample.down { downloadRate = sample.down }
        }
        // trafficHistory 只有仪表盘的折线图在读，且每个点的时间戳都不同、等值判断救不了。
        // 会话累计量订阅的是同一条流但不看历史 → 仪表盘不在屏幕上时继续 append，
        // 等于每秒白白失效一次视图图。所以看不见时只往不参与观察的近况点与分钟桶里记，
        // 重开仪表盘时一次交给图表（见 `startDashboardMonitoring`）。
        let chartVisible = windowContentIsVisible && dashboardMonitorConsumers.contains(.dashboard)
        let sampledAt = now()
        if trafficMinuteAccumulator.record(upload: sample.up, download: sample.down, at: sampledAt), chartVisible {
            trafficMinutes = trafficMinuteAccumulator.minutes
        }
        recentTrafficSampleCount += 1
        if recentTrafficSampleCount == 1 || recentTrafficSampleCount.isMultiple(of: 4) {
            recentTrafficPoints.append(TrafficPoint(timestamp: sampledAt, upload: sample.up, download: sample.down))
            if recentTrafficPoints.count > 60 { recentTrafficPoints.removeFirst(recentTrafficPoints.count - 60) }
        }
        // 四秒一个趋势点；状态栏和速率数字仍按两秒发布，不影响可读性。
        guard dashboardMetrics.shouldPublishTrafficPoint(isDashboardVisible: chartVisible) else { return }
        publishCountTraffic += 1
        trafficHistory.append(TrafficPoint(
            timestamp: now(),
            upload: sample.up,
            download: sample.down
        ))
        if trafficHistory.count > 60 {
            trafficHistory.removeFirst(trafficHistory.count - 60)
        }
    }

    private func dashboardStreamEnded(_ message: String) {
        guard !dashboardMonitorConsumers.isEmpty, status == .on else { return }
        if warnings.last != message { appendWarning(message) }
        scheduleDashboardReconnect()
    }

    /// 不是轮询：仅在推流失败后重试，页面仍可见且内核在跑才继续。
    private func scheduleDashboardReconnect() {
        guard dashboardRetryTask == nil else { return }
        let delay = dashboardRetryDelay
        dashboardRetryDelay = min(dashboardRetryDelay * 2, 30)
        dashboardRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.dashboardRetryTask = nil
            guard !self.dashboardMonitorConsumers.isEmpty, self.status == .on else { return }
            self.suspendDashboardMonitoring()
            self.resumeDashboardMonitoringIfNeeded()
        }
    }

    /// 内核（重）启动后的统一检查：健康检查通过，再把各策略组的选择对齐到 App。
    ///
    /// **所有**启动 / 重载 / 回滚 / 崩溃自愈路径都必须走这里，不能直接调 `healthVerifier`：
    /// TUN 的 `cache_file` 会让内核恢复缓存里的旧选择、忽略配置 default，不对齐就会出现
    /// 「界面选 A、内核走 B」（见 `SelectorSync`）。源码守卫测试会拦住直接调用。
    private func verifyKernel(_ client: ClashAPIClient, config: Data) async throws {
        try await healthVerifier(client)
        await alignSelections(client, config: config)
    }

    private func alignSelections(_ client: ClashAPIClient, config: Data) async {
        // 以生成配置那一刻的选择为底，叠上此刻的最新选择：启动途中用户又点了别的节点时，
        // 那次点击只落了设置、还下发不了（内核没起来），在这里补上。
        var intended = SelectorSync.intendedSelections(inConfig: config)
        for (group, tag) in resolvedGroupDefaults() where intended[group] != nil {
            intended[group] = tag
        }
        guard !intended.isEmpty else { return }
        do {
            let outcome = try await SelectorSync.align(client, to: intended)
            if !outcome.corrected.isEmpty {
                let changes = outcome.corrected.sorted { $0.key < $1.key }.map { group, correction in
                    "\(group)：\(memberDisplayName(correction.from)) → \(memberDisplayName(correction.to))"
                }
                // info 级：这是修复后的例行动作（缓存恢复了旧选择就改回来），事件页可查，不弹系统通知。
                recordRuntimeEvent(
                    title: "已校正内核的节点选择",
                    detail: "内核恢复了缓存里的旧选择，已按当前设置改回：" + changes.joined(separator: "；")
                )
                // 校正前已经建立的连接还挂在旧节点上，断开让它们按新选择重连。
                try? await client.closeAllConnections()
            }
            if !outcome.failed.isEmpty {
                appendWarning(
                    "这些策略组的节点选择没能同步到内核，流量可能没走界面上选的节点："
                        + outcome.failed.joined(separator: "、")
                        + "。可在代理页重新选择一次"
                )
            }
        } catch {
            // 同一个 API 刚通过健康检查，这里几乎不会失败；真失败了下次启动会再对齐，不值得弹通知。
            recordRuntimeEvent(title: "读取内核的节点选择失败", detail: error.localizedDescription)
        }
    }

    /// 出站 tag → 界面上的名字（节点名 / 组名 / DIRECT）。
    private func memberDisplayName(_ tag: String) -> String {
        if let node = activeConfigNodes.first(where: { ConfigGenerator.outboundTag(for: $0) == tag }) {
            return node.name
        }
        switch tag {
        case "direct": return "DIRECT"
        case "reject": return "REJECT"
        default: return tag
        }
    }

    private func markRuntimeStarted() {
        latestConnectionSnapshot = nil
        runtimeStartedAt = now()
        uploadRate = 0
        downloadRate = 0
        activeConnectionCount = 0
        coreMemory = 0
        coreVersion = bundledCoreVersion ?? "—"
        trafficHistory.removeAll(keepingCapacity: true)
        recentTrafficPoints.removeAll(keepingCapacity: true)
        recentTrafficSampleCount = 0
    }

    private func clearDashboardRuntime() {
        latestConnectionSnapshot = nil
        suspendDashboardMonitoring()
        dashboardMetrics.reset()
        uploadRate = 0
        downloadRate = 0
        activeConnectionCount = 0
        coreMemory = 0
        coreVersion = bundledCoreVersion ?? "—"
        runtimeStartedAt = nil
        trafficHistory.removeAll(keepingCapacity: false)
        recentTrafficPoints.removeAll(keepingCapacity: false)
        recentTrafficSampleCount = 0
        trafficMinuteAccumulator = TrafficMinuteAccumulator()
        trafficMinutes.removeAll(keepingCapacity: false)
        // 会话累计只在**停止接管**时归零。内核重启（改设置 / 崩溃自愈 / 切配置）
        // 走的是 markRuntimeStarted，那里不能清——跨内核重启保持连续正是这个累计量的意义。
        sessionTraffic.reset()
        sessionUpload = 0
        sessionDownload = 0
    }

    /// 系统代理绕过表：在用户配置之外补上探测到的内网域名。
    ///
    /// TUN 模式靠 `dns-lan` + 直连路由解决内网访问；**系统代理模式必须靠绕过表**——
    /// 系统代理下 DNS 归 OS 管，内核只从 CONNECT 里拿到域名，若不绕过就会拿这个内网域名
    /// 去问 `dns-remote`（经代理的公共 DoH），公共 DNS 当然不知道你的内网主机。
    private func bypassEntries(for settings: RoutingSettings) -> [String] {
        let lan = LANResolver.effective(settings: tunSettings, detected: lanResolverSnapshot)
        let respectsForcedRules = outboundMode == .rule
        guard lan.isUsable else {
            return settings.systemProxyBypassEntries(
                including: [],
                respectingForcedProxyRules: respectsForcedRules
            )
        }
        var additionalDomains: [String] = []
        for suffix in lan.searchDomains {
            // 同时给通配和裸后缀：macOS 的 `*.corp.com` 不匹配 `corp.com` 本身。
            for entry in ["*.\(suffix)", suffix] where !additionalDomains.contains(entry) {
                additionalDomains.append(entry)
            }
        }
        return settings.systemProxyBypassEntries(
            including: additionalDomains,
            respectingForcedProxyRules: respectsForcedRules
        )
    }

    /// 探测内网 DNS。只在能读到有效结果时才覆盖已有快照——TUN 接管期间读到的
    /// 只有内核自己的地址（已被 excluding 排除），此时保留旧值而不是清空。
    private func refreshLANResolverIfPossible(tunSettings: TunSettings) async {
        // 关掉功能时**不清快照**：快照是探测到的原始事实，用不用由
        // `LANResolver.effective` 按开关决定。清掉会造成一个隐蔽故障——
        // TUN 运行中关掉再打开，重新生成配置时 DNS 已被接管、探不到东西，
        // 于是快照永久为空，功能看着开着却不起作用。
        guard tunSettings.lanDNSEnabled else { return }
        // TUN 自身地址落在 172.16.0.0/12 里，不排掉会把内核当成"内网 DNS"而自指。
        let probed = await lanResolverProbe(tunResolverExclusions(tunSettings))
        guard probed.isUsable else { return }
        lanResolverSnapshot = probed
    }

    private func tunResolverExclusions(_ settings: TunSettings) -> Set<String> {
        Set(settings.addresses.map { address in
            String(address.split(separator: "/").first ?? "")
        } + [settings.dnsServerAddress])
    }

    // MARK: - 订阅规则集

    /// 生成配置前取当前配置的订阅规则集：有缓存用缓存（哪怕过期），没有就用同路径的空占位。
    /// **不联网、不等下载**——启动不卡网络；缺的、过期的交给后台下载，下载完成后内核自己重载
    /// 被原子替换的文件，配置不用改、内核不用重启。
    private func prepareSubscriptionRuleSetsForConfiguration() async -> [String: PreparedSubscriptionRuleSet] {
        guard let sourceID = activeConfigID, sourceID != Self.localConfigID else { return [:] }
        let providers = activeRuleProviders
        guard !providers.isEmpty else { return [:] }
        let result = await subscriptionRuleSetService.prepareForConfiguration(
            providers: providers, sourceID: sourceID, now: now()
        )
        appendWarnings(result.warnings.map { ruleSetWarningPrefix(for: sourceID) + $0 })
        subscriptionRuleSetCache[sourceID] = result.prepared.filter { !$0.value.isPlaceholder }
        if !result.missing.isEmpty || !result.stale.isEmpty {
            scheduleRuleSetDownload(for: sourceID)
        }
        rescheduleRuleSetExpiryTimer()
        return result.prepared
    }

    /// 后台下载某个订阅的规则集：缺的与过期的，`force` 时全部重下。不阻塞调用方。
    /// 下载失败沿用旧缓存（告警说明），没有缓存的继续是空占位。
    @discardableResult
    private func scheduleRuleSetDownload(
        for sourceID: UUID, force: Bool = false
    ) -> Task<SubscriptionRuleSetService.Result, Never>? {
        guard let providers = discoveredRuleProviders[sourceID], !providers.isEmpty else { return nil }
        if let running = ruleSetDownloads[sourceID] {
            // 同一份清单的非强制请求并进进行中的那次；否则记下来，完成后按最新清单再跑一次。
            if force || running.providers != providers {
                pendingRuleSetDownloads[sourceID] = (pendingRuleSetDownloads[sourceID] ?? false) || force
            }
            return running.task
        }
        ruleSetDownloadingSources.insert(sourceID)
        let service = subscriptionRuleSetService
        let started = now()
        let task = Task { [weak self] in
            let result = await service.refresh(providers: providers, sourceID: sourceID, force: force, now: started)
            self?.finishRuleSetDownload(result, sourceID: sourceID)
            return result
        }
        ruleSetDownloads[sourceID] = RuleSetDownload(providers: providers, task: task)
        return task
    }

    private func finishRuleSetDownload(_ result: SubscriptionRuleSetService.Result, sourceID: UUID) {
        ruleSetDownloads[sourceID] = nil
        ruleSetDownloadingSources.remove(sourceID)
        // 下载期间订阅被删了：结果作废（目录由排在后面的 removeCache 清掉）。
        guard discoveredRuleProviders[sourceID] != nil else {
            pendingRuleSetDownloads[sourceID] = nil
            return
        }
        subscriptionRuleSetCache[sourceID] = result.prepared
        let prefix = ruleSetWarningPrefix(for: sourceID)
        if result.warnings.isEmpty || sourceID != activeConfigID {
            // 这次全部成功：之前「更新失败」的告警已经不成立，留着只会让人以为还没好。
            // 不是当前配置的（导入时预下载、或下载途中切走了）：失败了也不报，用不上；切过去时会重试。
            clearWarnings(withPrefix: prefix)
        }
        if sourceID == activeConfigID {
            appendWarnings(result.warnings.map { prefix + $0 })
            ruleSetExpiryRetryCount = result.warnings.isEmpty ? 0 : min(ruleSetExpiryRetryCount + 1, 4)
        }
        if !result.updated.isEmpty {
            recordRuntimeEvent(
                title: "订阅规则集已更新",
                detail: "\(result.updated.count) 份：\(result.updated.prefix(8).joined(separator: "、"))"
                    + (result.updated.count > 8 ? " 等" : "")
            )
        }
        if let force = pendingRuleSetDownloads.removeValue(forKey: sourceID) {
            scheduleRuleSetDownload(for: sourceID, force: force)
        } else if sourceID == activeConfigID {
            rescheduleRuleSetExpiryTimer()
        }
    }

    /// 当前配置里最早到期的规则集一到期就后台重下。只在内核运行时动手——没运行时不必更新，
    /// 下次启动生成配置时会发现过期并安排下载。连续失败按 60s → 300s → 900s → 1800s 退避，防断网死循环。
    private func rescheduleRuleSetExpiryTimer() {
        ruleSetExpiryTimer?.cancel()
        ruleSetExpiryTimer = nil
        guard let sourceID = activeConfigID,
              let earliest = activeSubscriptionRuleSets.values.map(\.expiresAt).min() else { return }
        let backoffSeconds: TimeInterval = switch ruleSetExpiryRetryCount {
        case 0: 60
        case 1: 300
        case 2: 900
        default: 1_800
        }
        let delay = max(earliest.timeIntervalSince(now()), backoffSeconds)
        ruleSetExpiryTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.status == .on, self.activeConfigID == sourceID else { return }
            guard await self.networkAvailability() else {
                self.ruleSetExpiryRetryCount = min(self.ruleSetExpiryRetryCount + 1, 4)
                self.rescheduleRuleSetExpiryTimer()
                return
            }
            self.scheduleRuleSetDownload(for: sourceID)
        }
    }

    /// 规则页「立即更新」：强制重下当前配置的全部订阅规则集。内核自动重载，无需重启。
    func updateSubscriptionRuleSetsNow() async {
        guard let sourceID = activeConfigID,
              let task = scheduleRuleSetDownload(for: sourceID, force: true) else { return }
        let result = await task.value
        errorMessage = result.warnings.isEmpty ? nil : "部分规则集更新失败，已保留可用缓存"
    }

    /// 启动时：清掉已删除订阅的规则集目录，读出各订阅已下载的规则集（只读、不联网）。
    /// 当前配置还有没下载的（比如刚从旧版本升级上来）就在后台下载，不等它。
    private func loadSubscriptionRuleSetCaches() async {
        let removed = await subscriptionRuleSetService.removeOrphanCaches(keeping: Set(subscriptions.map(\.id)))
        if removed > 0 {
            recordRuntimeEvent(title: "已清理规则集缓存孤儿", detail: "移除 \(removed) 个已删除订阅的规则集目录")
        }
        for source in subscriptions {
            guard let providers = discoveredRuleProviders[source.id], !providers.isEmpty else { continue }
            let result = await subscriptionRuleSetService.cached(providers: providers, sourceID: source.id, now: now())
            subscriptionRuleSetCache[source.id] = result.prepared
            if source.id == activeConfigID, !result.missing.isEmpty {
                scheduleRuleSetDownload(for: source.id)
            }
        }
    }

    /// 切到的配置还有没下载的规则集时，后台补上（内核没运行时也下，规则页才有条数可看）。
    private func downloadMissingRuleSets(for sourceID: UUID) {
        guard let providers = discoveredRuleProviders[sourceID], !providers.isEmpty else { return }
        let cached = subscriptionRuleSetCache[sourceID] ?? [:]
        if providers.contains(where: { cached[$0.name] == nil }) {
            scheduleRuleSetDownload(for: sourceID)
        }
    }

    private func generateConfiguration(
        runtime: RuntimeParameters,
        ruleSets: PreparedRuleSets,
        routingSettings: RoutingSettings,
        enabledModes: Set<ProxyMode>,
        outboundMode: OutboundMode,
        tunSettings: TunSettings,
        dnsSettings: DNSSettings
    ) async throws -> (Data, [String]) {
        // 只用当前生效配置里的节点与它自带的策略组来生成配置。
        var scoped = routingSettings
        scoped.policyGroups = activeConfigPolicyGroups
        // 物理网络没有全局 IPv6 时，TUN 不配 IPv6 地址——否则应用看到 TUN 的 IPv6
        // 会尝试 IPv6 直连，而 direct 出站到 IPv6 目标会因 en0 无全局 IPv6 报
        // "no route to host"，应用不快速回退 IPv4 → 用户感知"TUN 开了网断"。
        // dnsServerAddress 只看 IPv4，剥掉 IPv6 不影响系统 DNS 指向。
        let effectiveTun = enabledModes.contains(.tun) && !Self.physicalNetworkHasGlobalIPv6()
            ? tunSettings.stripIPv6()
            : tunSettings
        // 内网 DNS 必须在**接管系统 DNS 之前**探测：TUN 一接管，系统 DNS 就只剩内核
        // 自己的地址，再探什么都读不到。start() 里配置生成先于 systemDNSManager.enable，
        // 所以这里读到的还是 DHCP 下发的真实内网 DNS。
        // 重启内核时（崩溃自愈 / 改规则）DNS 已被接管，此时探测拿不到东西——
        // 保留上一次的结果，否则一次重启就把内网分流悄悄弄丢。
        await refreshLANResolverIfPossible(tunSettings: effectiveTun)
        let subscriptionRuleSets = routingSettings.useSubscriptionRules
            ? await prepareSubscriptionRuleSetsForConfiguration()
            : [:]
        let input = ConfigInput(
            nodes: activeConfigNodes,
            selectedNodeID: selectedNodeID,
            runtime: runtime,
            testURL: testURLString,
            routing: RoutingConfiguration(
                settings: scoped,
                ruleSets: ruleSets,
                subscriptionRules: subscriptionRules,
                subscriptionRuleSets: subscriptionRuleSets,
                matchTarget: activeMatchTarget
            ),
            enabledModes: enabledModes,
            outboundMode: outboundMode,
            tunSettings: effectiveTun,
            dnsSettings: dnsSettings,
            groupDefaults: resolvedGroupDefaults(),
            lanResolver: lanResolverSnapshot,
            coreLogLevel: isDiagnosticModeActive ? "debug" : "info"
        )
        // 生成 + JSON 编码大配置（几百出站、上千规则）很吃 CPU，放后台线程，别卡住主线程 UI。
        let result = try await Task.detached { try ConfigGenerator.generateWithWarnings(input) }.value
        return (result.config, result.warnings)
    }

    /// 写一份脱敏的 config.json 供排查用。脱敏要解析+重编码整份配置，也放后台线程，不卡 UI。
    private func writeDiagnosticConfig(_ config: Data) async throws {
        let diagnostic = try await Task.detached { try ConfigGenerator.diagnosticSnapshot(from: config) }.value
        try await storage.writeAtomically(
            diagnostic,
            to: storage.rootDirectory.appending(path: "config.json")
        )
    }

    /// 把持久化的「组名 → 成员名」翻译成配置里的出站 tag；解析不到的丢弃。
    private func resolvedGroupDefaults() -> [String: String] {
        var defaults: [String: String] = [:]
        for (group, name) in groupSelections {
            if let tag = memberTag(name) { defaults[group] = tag }
        }
        return defaults
    }

    /// `[UUID: _]` 与设置文件里的 `[String: _]` 互转。见 `PersistedSettings.configSelections`。
    static func encodeSelectionMemory(_ memory: [UUID: ConfigSelectionMemory]) -> [String: ConfigSelectionMemory] {
        Dictionary(uniqueKeysWithValues: memory.map { ($0.key.uuidString, $0.value) })
    }

    static func decodeSelectionMemory(_ raw: [String: ConfigSelectionMemory]?) -> [UUID: ConfigSelectionMemory] {
        guard let raw else { return [:] }
        // 解析不出 UUID 的键直接丢：宁可少记一个配置的选择，也不要让一处脏数据毁掉整份设置。
        return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        })
    }

    private func selectFirstNodeIfNeeded() {
        if !activeConfigNodes.contains(where: { $0.id == selectedNodeID }) {
            // 优先选真实节点，避免选中机场塞进来的套餐信息条目。
            selectedNodeID = (testableNodes.first ?? activeConfigNodes.first)?.id
        }
    }

    /// sing-box 的 mixed 与 Clash API 都是每代随机的内部端口。系统代理公开端口由
    /// `LocalTCPRelay` 跨内核重启稳定持有，避免 root/user 之间交接同一个 TCP PCB。
    nonisolated private static func makeRuntimeParameters(_: UInt16?) async throws -> RuntimeParameters {
        let mixedPort = try RuntimeSecrets.availableHighPort()
        var clashPort = try RuntimeSecrets.availableHighPort()
        while clashPort == mixedPort {
            clashPort = try RuntimeSecrets.availableHighPort()
        }
        return RuntimeParameters(
            mixedPort: mixedPort,
            clashPort: clashPort,
            secret: try RuntimeSecrets.secret()
        )
    }

    /// 这一代用户态内核最后报的致命错误（`FATAL[0000] start service: ...` 去掉前缀），没有就 nil。
    private func kernelFailureReason() async -> String? {
        let lines = await kernelLogStore.recentLines()
        guard let line = lines.last(where: { $0.contains("FATAL") }) else { return nil }
        let text = line.range(of: #"FATAL(\[\d+\])?\s*"#, options: .regularExpression)
            .map { String(line[$0.upperBound...]) } ?? line
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
    }

    nonisolated private static func waitUntilHealthy(_ client: ClashAPIClient) async throws {
        // 健康即返回，成功时几乎不耗时；上限给足，容忍首次建 TUN、大量出站时内核稍慢就绪，
        // 免得误判失败又回滚。最多 ~6 秒。
        var lastError: Error?
        for attempt in 0..<60 {
            do {
                try await client.health()
                return
            } catch {
                lastError = error
                if attempt < 59 { try await Task.sleep(for: .milliseconds(100)) }
            }
        }
        throw AppStateError.coreHealthFailed(lastError?.localizedDescription ?? "未知错误")
    }

    private func armCoreExitMonitoring(pid: Int32) async {
        await cancelCoreExitMonitoring()
        monitoredCorePID = pid
        do {
            try await processExitMonitor.monitor(pid: pid) { [weak self] exitedPID in
                Task { @MainActor [weak self] in
                    await self?.handleUnexpectedCoreExit(pid: exitedPID)
                }
            }
        } catch {
            if monitoredCorePID == pid { monitoredCorePID = nil }
            appendWarning("无法监控内核退出：\(error.localizedDescription)")
        }
    }

    private func armRunningSystemCoreIfAvailable() async {
        guard let pid = await singBoxProcess.currentPID else {
            appendWarning("无法监控内核退出：运行中的系统代理没有可用 PID")
            return
        }
        await armCoreExitMonitoring(pid: pid)
    }

    private func cancelCoreExitMonitoring() async {
        monitoredCorePID = nil
        await processExitMonitor.cancel()
    }

    private func handleUnexpectedCoreExit(pid: Int32) async {
        guard monitoredCorePID == pid,
              !isHandlingCoreCrash,
              status == .on,
              !activeModes.isEmpty,
              let config = currentConfig,
              let client = clashAPIClient else {
            return
        }

        isHandlingCoreCrash = true
        defer {
            isHandlingCoreCrash = false
            // 清掉中止信号，避免泄漏到下一次崩溃自愈。
            stopRequestedDuringCrashHandling = false
        }
        await cancelCoreExitMonitoring()
        // 上面让出过主线程：用户这时点停止，stop() 可能已经整个跑完（状态 .off、接管清空）。
        // 不在这里收手的话，下面会把状态改成 .starting 而再没人改回来，开关全部卡死。
        guard !stopRequestedDuringCrashHandling, status == .on else { return }
        suspendDashboardMonitoring()
        suspendLogMonitoring()

        let modes = activeModes
        guard crashRestartLimiter.allowsRestart(at: now()) else {
            await finishCoreCrash(
                modes: modes,
                message: "内核在 10 秒内连续崩溃，已达到最多 3 次自动重启限制"
            )
            return
        }

        appendWarning("检测到内核意外退出（PID \(pid)），正在自动重启")
        recordRuntimeEvent(
            level: .warning,
            title: "检测到内核意外退出",
            detail: "正在自动重启（第 \(crashRestartLimiter.recentRestartCount) 次，10 秒窗口内最多 3 次）",
            previousPID: pid,
            // 通常一秒内就自愈了，弹窗只会变成噪音；**存档照留**，
            // 排查"为什么内核反复重启"时那条记录仍在。真正该打扰用户的是重启用尽后的失败。
            announce: false
        )
        status = .starting
        errorMessage = nil
        do {
            let restartedPID: Int32
            if modes.contains(.tun) {
                try await recoverTUNIfNeeded()
                // 用户可能在此 await 期间点了 stop。
                if stopRequestedDuringCrashHandling { return }
                let record = try await startTUN(config: config)
                try await verifyKernel(client, config: config)
                restartedPID = record.pid
            } else {
                try await singBoxProcess.start(config: config)
                if stopRequestedDuringCrashHandling {
                    // 已起内核但用户要停：把刚起的内核停掉，让 stop() 的清理路径接手。
                    await singBoxProcess.stop()
                    return
                }
                try await verifyKernel(client, config: config)
                guard let pid = await singBoxProcess.currentPID else {
                    throw AppStateError.missingRuntimeState
                }
                restartedPID = pid
            }

            // 二次检查：start/healthVerify 期间用户可能点了 stop。
            if stopRequestedDuringCrashHandling {
                if modes.contains(.tun) {
                    try? await stopTUN()
                } else {
                    await singBoxProcess.stop()
                }
                return
            }

            activeModes = modes
            status = .on
            markRuntimeStarted()
            await armCoreExitMonitoring(pid: restartedPID)
            resumeDashboardMonitoringIfNeeded()
            resumeLogMonitoringIfNeeded()
            recordRuntimeEvent(title: "内核已自动恢复", previousPID: pid, currentPID: restartedPID)
        } catch {
            if stopRequestedDuringCrashHandling { return }
            await finishCoreCrash(
                modes: modes,
                message: "内核崩溃后自动重启失败：\(error.localizedDescription)"
            )
        }
    }

    private func finishCoreCrash(modes: Set<ProxyMode>, message: String) async {
        var cleanupMessages: [String] = []
        if modes.contains(.systemProxy) {
            do {
                let proxyOutcome = try await systemProxyManager.restore()
                await notePendingTakeover(kind: "系统代理", proxyOutcome.pending, elsewhere: proxyOutcome.elsewhere, trigger: "内核崩溃清理")
            } catch {
                cleanupMessages.append("系统代理恢复失败：\(error.localizedDescription)")
            }
        }
        if modes.contains(.tun) {
            do {
                try await recoverTUNIfNeeded()
            } catch {
                cleanupMessages.append("TUN 清理失败：\(error.localizedDescription)")
            }
            do {
                let dnsOutcome = try await systemDNSManager.restore()
                await notePendingTakeover(kind: "系统 DNS", dnsOutcome.pending, elsewhere: dnsOutcome.elsewhere, trigger: "内核崩溃清理")
            } catch {
                cleanupMessages.append("系统 DNS 恢复失败：\(error.localizedDescription)")
            }
        } else {
            if await singBoxProcess.currentPID != nil {
                await singBoxProcess.stop()
            }
        }
        do {
            try await sshProxyConfigManager.apply(targets: [], relayPort: nil)
        } catch {
            cleanupMessages.append("SSH 代理配置清理失败：\(error.localizedDescription)")
        }
        let cleanupMessage = cleanupMessages.isEmpty ? nil : cleanupMessages.joined(separator: "；")

        clearRuntimeState()
        let failureMessage = [message, cleanupMessage].compactMap { $0 }.joined(separator: "；")
        setFailure(failureMessage)
        // 紧接着有一条措辞更贴近用户的显式通知（「kongshan 内核已停止」），
        // 这里再弹一次就是同一件事提醒两遍。
        recordRuntimeEvent(
            level: .error,
            title: "内核自动恢复失败",
            detail: failureMessage,
            announce: false
        )
        do {
            try await notificationSender.send(
                title: "kongshan 内核已停止",
                body: failureMessage
            )
        } catch {
            appendWarning("通知未发送：\(error.localizedDescription)")
        }
    }

    // MARK: - 网络变化与睡眠唤醒

    /// macOS 的代理/DNS 设置按网络服务存储；新出现的服务（新 Wi-Fi、USB 共享、
    /// 雷雳网桥）不会继承设置，流量会静默直连。监听路径变化事件补挂，不轮询。
    private func startNetworkPathMonitoringIfNeeded() {
        guard monitorsSystemEvents, pathMonitor == nil, !activeModes.isEmpty else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isAvailable = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.networkPathChanged(isAvailable: isAvailable)
                self?.scheduleTakeoverReassert()
            }
        }
        monitor.start(queue: DispatchQueue(label: "kongshan.path-monitor"))
        pathMonitor = monitor
    }

    private func stopNetworkPathMonitoring() {
        networkPathIsAvailable = true
        pathMonitor?.cancel()
        pathMonitor = nil
        pathChangeTask?.cancel()
        pathChangeTask = nil
        pendingReassertTrigger = nil
        pendingReassertForcesIdentityChange = false
        pendingReassertResetsConnections = false
    }

    /// 不把掉线前的窗口留到重连后结算；原始日志仍照常留存。
    func networkPathChanged(isAvailable: Bool) {
        networkPathIsAvailable = isAvailable
        if !isAvailable { outboundFailureDetector.reset() }
    }

    /// 路径事件在切网时会连发多条，压到一次、等网络稳定 2 秒再补挂。
    ///
    /// - Parameters:
    ///   - trigger: 写进事件的触发点。
    ///   - forceIdentityChange: 按「换了网」处理（刷新内网 DNS、重载内核、断开旧连接）。切换网络位置时 IP
    ///     可能不变，但网关、DNS 已经换了一套。几次调度合并时只要有一次要求就保留。
    private func scheduleTakeoverReassert(
        trigger: String = "网络变化",
        forceIdentityChange: Bool = false,
        resetConnections: Bool = false
    ) {
        // 未接管时也要跑：VPN 类虚拟网络服务随其 App 启停出现/消失，快照里待还原的服务可能这会儿
        // 刚回到列表里；残留清扫也只有在换网点上才有机会发现。真正的分流在 reassertTakeoversAfterNetworkChange。
        if trigger != "网络变化" || pendingReassertTrigger == nil { pendingReassertTrigger = trigger }
        pendingReassertForcesIdentityChange = pendingReassertForcesIdentityChange || forceIdentityChange
        pendingReassertResetsConnections = pendingReassertResetsConnections || resetConnections
        pathChangeTask?.cancel()
        pathChangeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.pathChangeTask = nil
            let trigger = self.pendingReassertTrigger ?? "网络变化"
            let force = self.pendingReassertForcesIdentityChange
            let reset = self.pendingReassertResetsConnections
            self.pendingReassertTrigger = nil
            self.pendingReassertForcesIdentityChange = false
            self.pendingReassertResetsConnections = false
            await self.reassertTakeoversAfterNetworkChange(
                resetConnections: reset, trigger: trigger, forceIdentityChange: force
            )
        }
    }

    /// 补挂系统代理/DNS。`resetConnections` 为 true 时无条件重置全部连接
    /// （睡眠唤醒场景：连接必然已死，但客户端不知道）。
    func reassertTakeoversAfterNetworkChange(
        resetConnections: Bool = false,
        identityChangedForTesting: Bool? = nil,
        trigger: String = "网络变化",
        forceIdentityChange: Bool = false
    ) async {
        guard !isBusy else {
            // 正在热重载或启停时不能叠着做，但也不能丢：新网络服务的补挂、死连接的重置都只有这一次机会。
            // 稍后再来，直到不忙为止（2 秒一次，开销可忽略）。
            scheduleTakeoverReassert(
                trigger: trigger, forceIdentityChange: forceIdentityChange, resetConnections: resetConnections
            )
            return
        }
        guard status == .on else {
            await reconcileInactiveTakeovers(trigger: trigger)
            return
        }
        // 指纹必须先算（它顺带刷新记录），再看是否被要求强制按换网处理。
        let identityChanged = identityChangedForTesting ?? (networkIdentityChanged() || forceIdentityChange)
        if identityChanged {
            outboundFailureDetector.reset()
            recordRuntimeEvent(title: "物理网络已变更", detail: "正在刷新 LAN DNS 与 DoH 连接")
            if activeModes.contains(.tun) {
                lanResolverSnapshot = await lanResolverProbe(tunResolverExclusions(tunSettings))
                await applyTunSettings(tunSettings, operation: "网络变化")
            } else {
                await applyDNSSettings(dnsSettings, operation: "网络变化")
            }
            guard status == .on else { return }
        }
        if activeModes.contains(.systemProxy), runtime != nil {
            do {
                guard let relayPort = mixedPort else { throw AppStateError.missingRuntimeState }
                try await systemProxyManager.reassert(
                    port: Int(relayPort),
                    bypassDomains: bypassEntries(for: routingSettings)
                )
            } catch {
                appendWarning("网络变化后补挂系统代理失败：\(error.localizedDescription)")
            }
        }
        if activeModes.contains(.tun) {
            do {
                try await systemDNSManager.reassert(server: tunSettings.dnsServerAddress)
            } catch {
                appendWarning("网络变化后补挂系统 DNS 失败：\(error.localizedDescription)")
            }
        }
        // 只接管了一类时另一类可能有遗留（TUN 单开时残留的系统代理）；按类自检，不碰接管中的那类。
        await reconcileInactiveTakeovers(trigger: trigger)
        // 换网/唤醒后内核里的旧连接已经作废，但**本地客户端并不知道**：它们的 socket 仍是
        // ESTABLISHED，写进去石沉大海，要等 TCP 重传耗尽（可长达十几分钟）才报错；很多客户端
        // 还用长连接池反复复用这些死连接 → "网络明明恢复了，某个 App 却一直转圈，只能重启它"。
        // 主动关掉，客户端会立刻收到 RST 并重新拨号。
        //
        // **但绝不能见到路径事件就关**：`NWPathMonitor` 对 Wi-Fi 信号变化、IPv6 地址续租、
        // DNS 服务器更新这类无关抖动同样会回调，那样会在用户正常使用中途反复掐断长连接
        // （聊天流式响应、下载、SSH 全部遭殃）。只在**网络身份真的变了**时才重置。
        // 指纹**无条件**更新：写成 `resetConnections || networkIdentityChanged()` 会短路，
        // 唤醒那次就不会刷新指纹，下一次路径事件拿睡前的旧指纹比对，又白白多重置一次。
        if resetConnections || identityChanged, let clashAPIClient {
            try? await clashAPIClient.closeAllConnections()
        }
    }

    private static let locationChangeDebounce = Duration.seconds(1)

    /// 网络配置变了（可能是切换了网络位置）：去抖后读一次当前位置，真换了才处理。
    func networkLocationMayHaveChanged() {
        locationCheckTask?.cancel()
        locationCheckTask = Task { [weak self] in
            try? await Task.sleep(for: Self.locationChangeDebounce)
            guard !Task.isCancelled else { return }
            await self?.checkNetworkLocation()
        }
    }

    /// 切换了网络位置（Apple 菜单 → 位置）。macOS 每个位置各有一套网络服务设置，只能改当前位置：
    /// - 接管中：新位置的服务还没指向我们（系统代理模式会直连漏网、TUN 的 DNS 劫持不在），
    ///   按「换了网」补挂，并先把新位置的原值记进快照；原位置的设置留在快照里，切回去时还原。
    /// - 没在接管：还原这个位置上次留下的设置，再按「指向谁」兜底清扫。
    ///
    /// 真机 2026-10-06 23:29:56 接管中从「自动」切到另一个位置，5 秒后停止：旧实现把「自动」的快照
    /// 写进了新位置，「自动」里的残留却没人管，重启都没用。internal：测试直接调用，跳过去抖。
    func checkNetworkLocation() async {
        locationCheckTask = nil
        guard let current = networkLocations()?.current else { return }
        let previous = lastKnownNetworkLocation
        lastKnownNetworkLocation = current
        guard let previous, previous.id != current.id else { return }
        recordRuntimeEvent(
            title: "网络位置已切换",
            detail: "「\(previous.displayName)」→「\(current.displayName)」；"
                + (status == .on
                    ? "正在把接管挪到新位置，原位置的设置留待切回时还原"
                    : "正在还原 kongshan 在这个位置留下的设置")
        )
        scheduleTakeoverReassert(trigger: "切换网络位置", forceIdentityChange: true)
    }

    /// 物理网络身份是否变化：取 `en*` 接口的 IPv4 集合做指纹。
    /// 换 Wi-Fi、插拔网线、切热点都会变；信号强弱、IPv6 续租不会变。
    private func networkIdentityChanged() -> Bool {
        let signature = Self.physicalNetworkSignature()
        // 取不到（getifaddrs 偶发失败）时既不判定变化、也不覆盖上一次的有效指纹——
        // 否则一次瞬时失败会先误判成"换网"重置一次，恢复后再误判一次。
        guard !signature.isEmpty else { return false }
        defer { lastNetworkSignature = signature }
        guard let previous = lastNetworkSignature else { return false }  // 首次记录不算变化
        return previous != signature
    }

    nonisolated private static func physicalNetworkSignature() -> String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return "" }
        defer { freeifaddrs(head) }
        var entries: [String] = []
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            // **只认 en*（Wi-Fi / 以太网 / USB 网卡 / 网络共享）**。
            // 用"排除法"不够：`awdl0`、`llw0`（AirDrop、隔空播放）会频繁上下线，
            // `bridge0`（雷雳网桥）、`utun*`（隧道，含我们自己的）也会随代理启停变化，
            // 任何一个进了指纹都会被误判成"换网了"，白白掐断正在进行的长连接。
            guard name.hasPrefix("en") else { continue }
            guard let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let end = buffer.firstIndex(of: 0) ?? buffer.count
            let text = String(decoding: buffer[0..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            entries.append("\(name)=\(text)")
        }
        // 同一个 IP、只换了网关（手动改路由器、软路由与直连之间切换）也算换网：DNS 与出口都可能变了，
        // 只看 IP 时这种情况不重探 LAN DNS（2026-10-25 审计）。取各物理网卡**所属网络服务**的网关，
        // 不取全局默认网关——开 TUN 时全局默认路由指向 utun，取它会让每次开关 TUN 都被当成换网。
        entries.append(contentsOf: physicalRouters().map { "\($0.key)>\($0.value)" })
        return entries.sorted().joined(separator: ",")
    }

    /// en* 网卡 → 它所在网络服务的 IPv4 网关（SystemConfiguration 的 `State:/Network/Service/*/IPv4`）。
    nonisolated private static func physicalRouters() -> [String: String] {
        guard let store = SCDynamicStoreCreate(nil, "kongshan.network-signature" as CFString, nil, nil),
              let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String]
        else { return [:] }
        var routers: [String: String] = [:]
        for key in keys {
            guard let value = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  let interface = value["InterfaceName"] as? String, interface.hasPrefix("en"),
                  let router = value["Router"] as? String else { continue }
            routers[interface] = router
        }
        return routers
    }

    /// 睡眠唤醒后：网络多半已变、核心可能假死（进程还在但拒绝连接）。
    /// 稳定 3 秒后做一次健康检查并补挂接管；真正的进程退出由退出监控兜底。
    private func handleDidWake() {
        guard status == .on else { return }
        // macOS 会发出没有对应真实唤醒的 didWake：真机 2026-08-26 14:13–14:19 收到 5 条，
        // 只有 3 条能在 `pmset -g log` 里找到对应唤醒。**只压事件、不压检查**——
        // 健康检查很便宜且幂等，漏做才有代价；重复的事件只会淹掉消息页里真正要看的东西。
        if let last = lastWakeEventAt, now().timeIntervalSince(last) < Self.wakeEventCoalescingWindow {
            scheduleWakeVerification()
            return
        }
        lastWakeEventAt = now()
        recordRuntimeEvent(title: "系统已唤醒", detail: "正在检查内核与接管")
        scheduleWakeVerification()
    }

    /// 还在等「稳定 3 秒」的那次检查。连续唤醒时后来的顶掉先前的，只留最后一次——原先每次 didWake 各开一个任务，
    /// 连续几次唤醒就叠出几次检查，各自把连接重置一遍（2026-11-10 审计）。
    @ObservationIgnored private var pendingWakeVerification: Task<Void, Never>?

    private func scheduleWakeVerification() {
        // 只取消还在等待的；已经开始检查的不打断——取消会让检查里的请求报错，被当成内核假死。
        pendingWakeVerification?.cancel()
        pendingWakeVerification = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pendingWakeVerification = nil
            await self.verifyCoreAfterWake()
        }
    }

    private func verifyCoreAfterWake() async {
        guard status == .on, let clashAPIClient else { return }
        do {
            try await clashAPIClient.health()
        } catch {
            let message = "睡眠唤醒后内核控制接口无响应：\(error.localizedDescription)。若持续异常，请关闭再开启接管。"
            if warnings.last != message { appendWarning(message) }
        }
        // 控制接口健康 ≠ 隧道还在。macOS 睡眠会拆掉 utun 设备，内核进程仍活着、
        // Clash API 照常应答，但 TUN 网卡已经消失——用户看到的是"显示已开启却完全没网"。
        // 这里按"TUN 地址是否还挂在某块网卡上"直接判定，没了就当内核已死，走崩溃自愈重建隧道。
        if activeModes.contains(.tun), !Self.tunInterfaceIsUp(address: tunSettings.dnsServerAddress) {
            appendWarning("睡眠唤醒后 TUN 网卡已消失，正在重建隧道")
            await handleTunnelLostAfterWake()
            return
        }
        // 睡眠期间所有连接都已经死了，只是客户端不知道 → 无条件重置。
        await reassertTakeoversAfterNetworkChange(resetConnections: true)
    }

    /// 某块网卡上是否还挂着给定的 IPv4 地址（即 TUN 是否仍然存在）。
    nonisolated private static func tunInterfaceIsUp(address: String) -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return false }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let sockaddrPointer = current.pointee.ifa_addr,
                  sockaddrPointer.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard getnameinfo(
                sockaddrPointer,
                socklen_t(sockaddrPointer.pointee.sa_len),
                &buffer,
                socklen_t(buffer.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else { continue }
            let end = buffer.firstIndex(of: 0) ?? buffer.count
            let text = String(decoding: buffer[0..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if text == address { return true }
        }
        return false
    }

    /// 唤醒后隧道没了：内核进程可能还活着但已经不工作。复用崩溃自愈路径重建，
    /// 它会先 recoverTUNIfNeeded 停掉残留内核（信号会升级到 SIGKILL），再用同一份配置重起。
    private func handleTunnelLostAfterWake() async {
        guard let pid = monitoredCorePID else { return }
        await handleUnexpectedCoreExit(pid: pid)
    }

    private func setFailure(_ message: String) {
        status = .failed(message)
        errorMessage = message
    }

    private func clearRuntimeState() {
        exitRetryTask?.cancel()
        exitRetryTask = nil
        exitDiagnosticsIsStale = false
        exitDiagnosticsError = nil
        cancelAIRoutingTest()
        if aiRoutingCheckedAt != nil { aiRoutingIsStale = true }
        proxyRelay.setTarget(port: nil)
        stopNetworkPathMonitoring()
        monitoredCorePID = nil
        clearDashboardRuntime()
        suspendLogMonitoring()
        runtime = nil
        clashAPIClient = nil
        currentConfig = nil
        mixedPort = nil
        activeModes = []
    }

    private var subscriptionsURL: URL {
        storage.rootDirectory.appending(path: "subscriptions.json")
    }

    private var manualNodesURL: URL {
        storage.rootDirectory.appending(path: "manual-nodes.json")
    }

    private var settingsURL: URL {
        storage.rootDirectory.appending(path: "settings.json")
    }

    private var rulesURL: URL {
        storage.rootDirectory.appending(path: "rules.json")
    }

    private var runtimeEventsURL: URL {
        storage.rootDirectory.appending(path: "runtime-events.json")
    }

    // MARK: - 开机自启后恢复接管

    /// 等待网络可达的上限。开机时 Wi-Fi 关联要几秒，等不到就**不接管**——
    /// 带着"无网时探测到的空内网 DNS"启动会生成降级配置，而那份配置会一直用到下次重启内核。
    private static let autoRestoreNetworkTimeout = Duration.seconds(20)

    func setAutoRestoreOnLaunch(_ enabled: Bool) async {
        guard autoRestoreOnLaunch != enabled else { return }
        autoRestoreOnLaunch = enabled
        // 关掉时一并清空快照：留着旧快照，等用户下次再打开开关就会恢复一个很久以前的状态。
        if !enabled { lastActiveModes = [] }
        try? await persistSettings()
    }

    /// 正常退出时把当时的接管方式落盘，供下次开机恢复。
    private func recordActiveModesSnapshot() async {
        let snapshot = Array(activeModes).sorted { $0.rawValue < $1.rawValue }
        guard snapshot != lastActiveModes else { return }
        lastActiveModes = snapshot
        try? await persistSettings()
    }

    /// 开机自启后按上次状态恢复接管。三条约束缺一不可，详见各自的 guard。
    /// 决策与执行分离：`shouldRestoreSystemProxy` 是纯判断，可单测每条约束；
    /// 真正的启动与网络等待留在 `restoreTakeoverIfNeeded`。
    enum AutoRestoreDecision: Equatable {
        /// 按快照恢复到关机前的那一组接管方式。
        case restore(Set<ProxyMode>)
        case skipDisabled
        case skipNotLoginLaunch
        case skipNoSnapshot
        /// 快照里有 TUN，但免密码助手此刻不可用——恢复 TUN 会在登录时弹密码框，不能这么干。
        case skipTUNNeedsHelper
        /// 当前跑的不是 `/Applications` 里那份，而 `/Applications` 里确实装着一份。
        /// 这种"开机自启拉起了构建目录副本"的现场真机出现过（2026-09-06 00:40）：
        /// 它会接管系统网络，却因为不是安装助手时的那份而用不了免密码助手，每次开 TUN 都弹密码。
        case skipForeignBundle
    }

    /// 当前运行的 bundle 是不是"该跑的那一份"。
    /// `/Applications` 里没装时不判（开发/便携运行是合法场景）；装了就必须是它。
    /// 测试与 M4 校验跑的是构建目录副本，用与单实例保护同一个旁路开关放行。
    nonisolated static func isCanonicalBundle(
        bundleURL: URL = Bundle.main.bundleURL,
        installedURL: URL = URL(fileURLWithPath: "/Applications/kongshan.app"),
        fileManager: FileManager = .default,
        verifierBypass: Bool = AppIdentity.releaseVerificationSupportDirectory() != nil
    ) -> Bool {
        if verifierBypass { return true }
        guard fileManager.fileExists(atPath: installedURL.path) else { return true }
        return bundleURL.standardizedFileURL.path == installedURL.standardizedFileURL.path
    }

    /// 纯判断，不含副作用，便于单测每条约束。**助手是否可用要另外查**（异步），
    /// 由 `autoRestoreDecision(helperIsHealthy:)` 合成最终决策。
    func autoRestoreDecision(
        helperIsHealthy: Bool,
        isCanonicalBundle: Bool = AppState.isCanonicalBundle()
    ) -> AutoRestoreDecision {
        guard autoRestoreOnLaunch else { return .skipDisabled }
        // 放在最前面：非正装副本连"该不该接管"都不该参与判断。
        guard isCanonicalBundle else { return .skipForeignBundle }
        guard loginItemStatus == .enabled else { return .skipNotLoginLaunch }
        guard !lastActiveModes.isEmpty else { return .skipNoSnapshot }
        let modes = Set(lastActiveModes)
        // TUN 要走特权助手。助手不可用时**整组都不恢复**，而不是只恢复系统代理——
        // 只恢复一半会让用户处在与关机前不同的网络姿态却毫无察觉（这条约束一直保留）。
        // 更不能退到 osascript 兜底：那会在开机自启时凭空弹一个密码框。
        if modes.contains(.tun), !helperIsHealthy { return .skipTUNNeedsHelper }
        return .restore(modes)
    }

    /// 测试用：注入登录项状态（真实值来自 SMAppService，单测不能依赖宿主注册情况）。
    /// 测试：直接灌入日志行（跳过日志页可见与 200 ms 批量刷新），切页基准用它模拟满载的 2000 行。
    func appendLiveLogsForTesting(_ entries: [CoreLogEntry]) {
        liveLogs.append(contentsOf: entries.map { LiveLogEntry(entry: $0) })
        if liveLogs.count > KernelLogStore.defaultBufferedLineLimit {
            liveLogs.removeFirst(liveLogs.count - KernelLogStore.defaultBufferedLineLimit)
        }
    }

    func setLoginItemStatusForTesting(_ status: LoginItemStatus) {
        loginItemStatus = status
    }

    /// 测试用：直接设置/读取正常退出快照。
    var activeModesSnapshotForTesting: [ProxyMode] {
        get { lastActiveModes }
        set { lastActiveModes = newValue }
    }

    /// 测试用：标记为「正在以这些方式接管」，不触发任何接管动作。
    func setRunningForTesting(modes: Set<ProxyMode>) {
        activeModes = modes
        status = .on
    }

    /// 测试用：直接设定当前接管方式，不触发任何接管动作。
    func setActiveModesForTesting(_ modes: Set<ProxyMode>) {
        activeModes = modes
    }

    /// 测试用：模拟"带着这些接管方式正常退出"。传入的是**实时 activeModes**，
    /// 因为快照正是从它取的——直接塞快照字段测不到取值逻辑。
    func recordActiveModesSnapshotForTesting(exitingWith modes: Set<ProxyMode>) async {
        activeModes = modes
        await recordActiveModesSnapshot()
    }

    private func restoreTakeoverIfNeeded() async {
        guard isReady, status == .off, activeModes.isEmpty else { return }
        // 决策见 `autoRestoreDecision`：只在开机自启场景恢复（手动打开应用不该顺带改动
        // 系统网络设置），且第一阶段只恢复系统代理——快照含 TUN 时整体跳过而非只恢复一半，
        // 部分恢复会让用户处在与关机前不同的网络姿态却毫无察觉。
        let modes: Set<ProxyMode>
        switch autoRestoreDecision(helperIsHealthy: await helperIsHealthy()) {
        case let .restore(snapshot):
            modes = snapshot
        case .skipTUNNeedsHelper:
            recordRuntimeEvent(
                level: .warning,
                title: "已跳过自动恢复接管",
                detail: "上次使用了 TUN，但免密码助手当前不可用；自动恢复不会弹密码框，请手动开启（或到设置里重新安装助手）"
            )
            await notifyAutoRestoreFailure(reason: "免密码助手不可用，未自动恢复 TUN")
            return
        case .skipForeignBundle:
            recordRuntimeEvent(
                level: .warning,
                title: "未自动恢复接管：运行的不是已安装副本",
                detail: "当前运行的是 \(Bundle.main.bundleURL.path)，而 /Applications 里装着另一份。"
                    + "这一份用不了免密码助手（开 TUN 会反复要密码），也不该替已安装版接管网络。"
                    + "请退出它并从「应用程序」里打开 kongshan。"
            )
            await notifyAutoRestoreFailure(reason: "运行的不是 /Applications 里那份")
            return
        case .skipDisabled, .skipNotLoginLaunch, .skipNoSnapshot:
            return
        }

        guard await waitForNetwork() else {
            recordRuntimeEvent(
                level: .warning,
                title: "已跳过自动恢复接管",
                detail: "开机后 \(Self.autoRestoreNetworkTimeout) 内网络仍不可达；未接管，可手动开启"
            )
            await notifyAutoRestoreFailure(reason: "开机时网络不可达")
            return
        }

        let names = modes.map(\.displayName).sorted().joined(separator: " + ")
        recordRuntimeEvent(title: "正在自动恢复接管", detail: "\(names)（开机自启）")
        await start(modes: modes)

        // 登录场景下主窗口不显示，`errorMessage` 这类 UI 提示没人看得见；
        // 失败必须走系统通知，否则用户开机即断网却毫无线索。
        if status != .on {
            let reason = errorMessage ?? "未知原因"
            await notifyAutoRestoreFailure(reason: reason)
        }
    }

    private func notifyAutoRestoreFailure(reason: String) async {
        try? await notificationSender.send(
            title: "kongshan 未能自动开启代理",
            body: "\(reason)。系统网络设置已保持原样，可打开 kongshan 手动开启。"
        )
    }

    /// 等网络可达。`NWPathMonitor` 首次回调就带当前状态，已联网时立即返回。
    private func waitForNetwork() async -> Bool {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        let queue = DispatchQueue(label: "kongshan.auto-restore-path")

        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let gate = PathGate(continuation: continuation)
                    monitor.pathUpdateHandler = { path in
                        if path.status == .satisfied { gate.resume(true) }
                    }
                    monitor.start(queue: queue)
                }
            }
            group.addTask {
                try? await Task.sleep(for: Self.autoRestoreNetworkTimeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    // MARK: - 运行期自诊断

    /// 采样间隔。取 15 秒是权衡：足够短到能把「持续异常」和「测延迟那种十几秒的正常尖峰」
    /// 分开，又足够长到自诊断本身的开销可以忽略（一次 getrusage + 两次 mach 调用）。
    private static let selfDiagnosticsInterval = Duration.seconds(15)

    /// 全程运行，**不跟随代理开关**。2026-08-18 复盘中那 929 分钟累计 CPU 是 App 侧的，
    /// 与内核是否在跑无关；只在代理开启时采样会正好错过这类异常。
    private func startSelfDiagnostics() {
        guard selfDiagnosticsTask == nil else { return }
        selfDiagnosticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.selfDiagnosticsInterval)
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.tickSelfDiagnostics() }
                guard self != nil else { return }
            }
        }
    }

    func tickSelfDiagnostics() {
        // 没有日志行时也要按时观测，醒来 15 秒内就进入安静期。
        if sleepWakeTracker.observe(sleepClockReading(), at: now()) {
            outboundFailureDetector.reset()
        }
        let logLines = logLinesSinceDiagnosticsTick
        logLinesSinceDiagnosticsTick = 0
        metricsLogLines += logLines

        let physicalBytes = Self.physicalByteTotal()
        if let sample = ProcessResourceSampler.current(now: now()) {
            accumulateMetrics(sample, physicalBytes: physicalBytes)
            ingestCPUSample(sample, logLinesInWindow: logLines)
        }
        if let report = dnsStallDetector.flush(at: now(), physicalBytes: physicalBytes) {
            record(report)
        }
        if let report = chronicDNSStallDetector.flush(at: now(), physicalBytes: physicalBytes) {
            record(report)
        }
        if let report = outboundFailureDetector.flush(at: now()) {
            record(report)
        }
        scheduleStallCheck()
    }

    /// 接管中每拍（15 秒）取一次连接快照，找「发出请求后一直收不到回应」的节点。
    /// 没在接管时不取：不碰内核，也不增加空闲开销。上一次还没回来就跳过这一拍。
    /// 连接页开着时它那条流每秒都带着整张明细，直接拿最近一帧，省掉一次请求和一遍解析。
    private func scheduleStallCheck() {
        guard status == .on, !activeModes.isEmpty else { return }
        if connectionsFeedActive, let details = latestFeedDetails {
            checkStalledConnections(details.map(StalledConnectionDetector.Sample.init))
            return
        }
        guard let client = clashAPIClient, stallCheckTask == nil else { return }
        stallCheckTask = Task { [weak self] in
            let details = try? await client.connectionsSnapshot()
            // 被取消（停止接管 / 换内核）时状态已由 `finishAnomalyWindows` 清掉，别把新排的任务覆盖了。
            guard let self, !Task.isCancelled else { return }
            self.stallCheckTask = nil
            guard let details, self.status == .on else { return }
            self.checkStalledConnections(details.map(StalledConnectionDetector.Sample.init))
        }
    }

    /// internal：测试直接喂快照。刚睡醒、或同期直连也在大面积失败（本机断网）时，卡住与节点无关，判定作废。
    func checkStalledConnections(_ samples: [StalledConnectionDetector.Sample]) {
        let at = now()
        // 刚启代理前 20 秒处于批量重连与握手风暴期，不计入卡住告警，避开冷启动偶发误报。
        if let started = runtimeStartedAt, at.timeIntervalSince(started) < 20 {
            stalledConnectionDetector.discardPending()
            return
        }
        let reports = stalledConnectionDetector.ingest(samples, at: at)
        let direct = connectivityPulse.tallies(from: at.addingTimeInterval(-120), to: at).direct
        if isRecoveringFromSleep() || (direct.attempts >= 3 && direct.failureRate >= 0.5) {
            stalledConnectionDetector.discardPending()
            return
        }
        for report in reports {
            let name = activeConfigNodes.first { ConfigGenerator.outboundTag(for: $0) == report.outboundTag }?.name
                ?? "当前节点"
            recordCoalescedAlert(
                key: "节点卡住|\(report.outboundTag)",
                cooldown: Self.nodeAlertCooldown,
                title: "节点连接卡住",
                detail: "「\(name)」\(Self.spanText(from: report.windowStart, to: report.windowEnd))内有 \(report.stalled) 条加密连接"
                    + "发出请求后 \(Int(StalledConnectionDetector.stallAge)) 秒以上没收到任何回应"
                    + "（同期采样到收到回应的 \(report.healthy) 条）。多半是节点远端那一跳断了——这种情况内核不报错，只表现为卡。"
                    + "可以换个节点；自建节点请查服务器到出口这一段"
            )
        }
    }

    /// 攒进当前指标窗口；跨过 `metricsInterval` 就落一行并开新窗口。
    ///
    /// **无条件记录，不看阈值**——这正是与告警互补的地方：告警回答"出事了吗"，
    /// 流水账回答"从什么时候开始变的、当时在做什么"。后者才是 2026-08-28 那 21 小时
    /// 与 2026-09-03 那持续 5~7% 缺掉的东西。
    /// internal 而非 private：**这条流水账断掉不会有任何报错**，只会在下次排查时
    /// 才发现又只剩下阈值告警，需回归覆盖。
    func accumulateMetrics(_ sample: ProcessResourceSample, physicalBytes: UInt64?) {
        defer { metricsPrevSample = sample }
        guard let windowStart = metricsWindowStart else {
            metricsWindowStart = sample
            metricsWindowStartBytes = physicalBytes
            return
        }
        // 单次采样间隔内的瞬时占用，用来取峰值。上一拍缺失时跳过，不猜。
        if let previous = metricsPrevSample {
            let elapsed = sample.capturedAt.timeIntervalSince(previous.capturedAt)
            if elapsed > 0 {
                let percent = (sample.totalSeconds - previous.totalSeconds) / elapsed * 100
                metricsPeakPercent = max(metricsPeakPercent, percent)
            }
        }
        metricsPeakResident = max(metricsPeakResident, sample.residentBytes)
        metricsPeakThreads = max(metricsPeakThreads, sample.threadCount)

        let span = sample.capturedAt.timeIntervalSince(windowStart.capturedAt)
        guard span >= Self.metricsInterval else { return }

        let cpuSeconds = sample.totalSeconds - windowStart.totalSeconds
        let userSeconds = sample.userSeconds - windowStart.userSeconds
        let mainSeconds = sample.mainThreadSeconds - windowStart.mainThreadSeconds
        var netMB = 0.0
        if let start = metricsWindowStartBytes, let end = physicalBytes, end >= start {
            netMB = Double(end - start) / 1_048_576
        }
        let metricsSample = MetricsJournal.Sample(
            t: sample.capturedAt,
            win: (span * 10).rounded() / 10,
            cpu: ((cpuSeconds / span * 100) * 100).rounded() / 100,
            peak: (metricsPeakPercent * 100).rounded() / 100,
            usr: cpuSeconds > 0 ? ((userSeconds / cpuSeconds) * 100).rounded() / 100 : 0,
            main: cpuSeconds > 0 ? ((mainSeconds / cpuSeconds) * 100).rounded() / 100 : 0,
            rss: Int(metricsPeakResident / 1_048_576),
            th: metricsPeakThreads,
            page: visiblePageTitle,
            subs: activeMonitorSummary,
            mode: status == .on
                ? (activeModes.isEmpty ? "on" : activeModes.map(\.displayName).sorted().joined(separator: "+"))
                : "off",
            conns: latestConnectionSnapshot?.connectionCount ?? activeConnectionCount,
            logs: metricsLogLines,
            net: (netMB * 100).rounded() / 100,
            pubConn: publishCountConnections,
            pubTraffic: publishCountTraffic,
            pubLogs: publishCountLogs
        )
        metricsJournal.append(metricsSample)
        lastMetrics = metricsSample

        metricsWindowStart = sample
        metricsWindowStartBytes = physicalBytes
        metricsPeakPercent = 0
        metricsPeakResident = 0
        metricsPeakThreads = 0
        metricsLogLines = 0
        publishCountConnections = 0
        publishCountTraffic = 0
        publishCountLogs = 0
    }

    /// 退出前把仍开着的异常段落盘。没有这一步，「一直烧到用户退出」的那类异常
    /// 会一条记录都不留——这正是上一次无法归因的原因。
    private func finishSelfDiagnostics() {
        selfDiagnosticsTask?.cancel()
        selfDiagnosticsTask = nil
        if let report = cpuAnomalyDetector.finish(at: now()) {
            record(report, logLinesInWindow: logLinesSinceDiagnosticsTick)
        }
    }

    /// internal 而非 private：接线本身需要回归覆盖（日志行 → 聚合 → 脱敏事件），
    /// 这条链路一旦断掉不会有任何报错，只会安静地不再留证。
    func inspectForDNSStall(_ line: CoreLogLine) {
        guard DNSStallDetector.isResolutionStall(line), !isRecoveringFromSleep() else { return }
        let physicalBytes = Self.physicalByteTotal()
        if let report = dnsStallDetector.ingest(line, at: now(), physicalBytes: physicalBytes) {
            record(report)
        }
        if let report = chronicDNSStallDetector.ingest(line, at: now(), physicalBytes: physicalBytes) {
            record(report)
        }
    }

    /// internal 同 `inspectForDNSStall`：接线断掉不会报错，只会安静地不再留证，需回归覆盖。
    func inspectForOutboundFailure(_ line: CoreLogLine) {
        guard !isRecoveringFromSleep() else { return }
        connectivityPulse.ingest(line, at: now())
        guard networkPathIsAvailable else { return }
        if let report = outboundFailureDetector.ingest(line, at: now()) {
            record(report)
        }
    }

    /// 刚从睡眠（含暗唤醒）醒来的安静期里，行一概不进检测器——尝试与失败都不收，比例才不失真。
    /// 每行都先观测一次时钟：醒来后的第一行就能察觉，不必等下一次自诊断。
    private func isRecoveringFromSleep() -> Bool {
        let current = now()
        if sleepWakeTracker.observe(sleepClockReading(), at: current) {
            outboundFailureDetector.reset()
        }
        return sleepWakeTracker.isQuiet(at: current)
    }

    /// 出站 tag → 用户看得懂的节点名。翻不出来时退回 tag 尾号，不暴露完整 UUID。
    private func displayName(forOutboundTag tag: String) -> String {
        if let node = nodes.first(where: { ConfigGenerator.outboundTag(for: $0) == tag }) {
            return node.name
        }
        return "节点 …\(tag.suffix(6))"
    }

    /// internal 而非 private：「本机没网」与「节点坏了」分流错了会给出**误导性建议**，
    /// 比不报还糟（真机 2026-09-03 就建议用户去换一个其实没问题的节点），需回归覆盖。
    func record(_ report: OutboundFailureReport) {
        let name = displayName(forOutboundTag: report.outboundTag)
        let span = Self.spanText(from: report.windowStart, to: report.windowEnd)
        let counts = "\(name) 在\(span)内 \(report.failures)/\(report.attempts) 次建连失败"
            + String(format: "（%.0f%%）", report.failureRate * 100)
        let reason = "主要原因：\(report.dominantReason)（共 \(report.distinctReasonCount) 类）"

        // 直连也在大面积失败时，这就不是节点的锅——建议换节点会把用户引向错误方向。
        if report.localNetworkLooksDown {
            let evidence: String
            if report.directSaysLocalNetworkDown {
                evidence = "但同期直连也有 \(report.directFailures)/\(report.directAttempts) 次失败"
            } else if report.hasEnoughDirectSamples {
                evidence = "失败原因是本机网络不可达（同期直连 \(report.directAttempts) 次中也失败 \(report.directFailures) 次）"
            } else {
                evidence = "失败原因是本机网络不可达（同期直连 \(report.directAttempts) 次，样本不足）"
            }
            let detail = [
                counts,
                reason,
                evidence + "，说明本机网络当时不通（断网、休眠或切换网络），换节点无用"
            ].joined(separator: "；")
            recordCoalescedAlert(key: "本机网络不通", cooldown: Self.outageAlertCooldown,
                                 title: "本机网络不通，期间建连大量失败", detail: detail)
            return
        }

        // 直连样本不够时不能说「本机网络正常」——0 次直连什么也证明不了；
        // 直连也有两成以上失败时同样不能说正常，换节点未必有用。
        let directNote: String
        let advice: String
        if report.directResolutionLooksSignificant {
            directNote = "同期直连有 \(report.directResolutionFailures)/\(report.directAttempts) 次解析超时，无法确认本机网络是否可用"
            advice = "先检查本机网络与 DNS；网络正常后若仍失败，再测延迟或换节点"
        } else if report.directResolutionFailures > 0 {
            // 一两次解析超时不足以把锅甩给本机网络，但也不能说直连「失败 N 次」——那是把
            // 解析超时重复算了一遍。如实说明，仍给节点侧建议。
            directNote = "同期直连 \(report.directAttempts) 次中有 \(report.directResolutionFailures) 次解析超时，不足以判定本机网络有问题"
            advice = "多为节点或线路问题，可到代理页测延迟后换一个节点；若反复出现再检查本机 DNS"
        } else if !report.hasEnoughDirectSamples {
            directNote = "同期直连仅 \(report.directAttempts) 次，样本不足，无法据此判断本机网络"
            advice = "多为节点或线路问题，可到代理页测延迟后换一个节点"
        } else if report.directSaysLocalNetworkUnstable {
            let rate = Int((Double(report.directFailures) / Double(report.directAttempts) * 100).rounded())
            directNote = "同期直连 \(report.directAttempts) 次中也失败 \(report.directFailures) 次（\(rate)%），本机网络不稳定"
            advice = "可能正在切换网络或信号不好，先确认本机网络，换节点未必有用"
        } else {
            directNote = "同期直连 \(report.directAttempts) 次中失败 \(report.directFailures) 次，本机网络正常"
            advice = "多为节点或线路问题，可到代理页测延迟后换一个节点"
        }
        let detail = [counts, reason, directNote, advice].joined(separator: "；")
        recordCoalescedAlert(key: "节点|\(report.outboundTag)|\(report.dominantReason)",
                             cooldown: Self.nodeAlertCooldown,
                             title: "节点建连失败偏多", detail: detail)
    }

    private static let proxyChangeDebounce = Duration.seconds(2)

    /// 系统代理设置变了（SCDynamicStore 通知）：去抖后清一次残留。
    ///
    /// 启动、换网、停止、自检之外冒出来的残留原先没人管——真机 2026-09-29 重启后代理又指回 36815，
    /// 一直留到次日手动自检（见 `SystemProxyChangeObserver`）。我们自己写代理时同样会触发通知，
    /// 去抖 2 秒后按「此刻是否在接管」判断：接管中或正在启停一律不动；没在接管就只清指向本机中转端口的设置。
    func systemProxySettingsChanged() {
        guard proxyResidueSweepTask == nil else { return }
        proxyResidueSweepTask = Task { [weak self] in
            try? await Task.sleep(for: Self.proxyChangeDebounce)
            await self?.sweepAfterProxyChange()
        }
    }

    /// internal：测试直接调用，跳过去抖。
    func sweepAfterProxyChange() async {
        proxyResidueSweepTask = nil
        guard isReady, !isBusy, !(status == .on && activeModes.contains(.systemProxy)) else { return }
        _ = await sweepTakeoverResidue(trigger: "系统代理设置被改动", includeDNS: false)
    }

    /// 同一件事持续发生时，检测窗口每 10 分钟结算一次就会报一次：
    /// 真机 2026-09-26 断网两小时报了 14 条、09-29 报了 12 条，同一句话刷满消息页。
    /// 同类告警在冷却期内只记一次；冷却后再报时注明合并了多少条，不丢「还在持续」这个信息。
    static let outageAlertCooldown: TimeInterval = 3_600
    static let nodeAlertCooldown: TimeInterval = 1_800

    /// internal：合并逻辑断了只会安静地重新刷屏，需回归覆盖。
    func recordCoalescedAlert(key: String, cooldown: TimeInterval, title: String, detail: String) {
        let at = now()
        if let last = lastCoalescedAlertAt[key], at.timeIntervalSince(last) < cooldown {
            suppressedAlertCounts[key, default: 0] += 1
            return
        }
        var text = detail
        if let merged = suppressedAlertCounts.removeValue(forKey: key), merged > 0 {
            text += "；此前 \(Self.cooldownText(cooldown)) 内同类提示另有 \(merged) 条，已合并"
        }
        lastCoalescedAlertAt[key] = at
        recordRuntimeEvent(level: .warning, title: title, detail: text)
    }

    private static func cooldownText(_ seconds: TimeInterval) -> String {
        seconds >= 3_600 ? "\(Int(seconds / 3_600)) 小时" : "\(Int(seconds / 60)) 分钟"
    }

    /// 时间跨度的可读写法。**不足 1 分钟必须写秒**：`%.0f 分钟` 会把 20 秒四舍五入成
    /// 「0 分钟内」，真机 2026-09-03 07:20 就出过这种读不懂的记录。
    static func spanText(from start: Date, to end: Date) -> String {
        let seconds = max(end.timeIntervalSince(start), 0)
        if seconds < 60 { return String(format: "%.0f 秒", max(seconds, 1)) }
        return String(format: "%.0f 分钟", seconds / 60)
    }

    private static func physicalByteTotal() -> UInt64? {
        guard let counters = NetworkThroughput.physicalCounters() else { return nil }
        return counters.inputBytes &+ counters.outputBytes
    }

    /// internal 而非 private：归因字段一旦漏掉不会有任何报错，只会在下次排查时
    /// 才发现又缺了一条线索（2026-09-01 缺的就是"哪个页面在渲染"），需回归覆盖。
    func record(_ report: CPUAnomalyReport, logLinesInWindow: Int) {
        let title = report.phase == .ongoing ? "CPU 占用持续偏高" : "CPU 占用已回落"
        // 归因线索一次性写全：下次复现时不必再回头猜。域名、节点名一律不进这里。
        var parts = [
            String(format: "平均 %.1f%%，峰值 %.1f%%，持续 %.0f 秒",
                   report.averagePercent, report.peakPercent, report.duration),
            String(format: "消耗 CPU %.1f 秒，user 占比 %.0f%%（接近 100%% 为纯计算，偏低为 I/O 密集）",
                   report.cpuSecondsConsumed, report.userShare * 100),
            String(format: "峰值内存 %.0f MB，峰值线程 %d",
                   Double(report.peakResidentBytes) / 1_048_576, report.peakThreadCount),
            String(format: "主线程占本段 CPU 的 %.0f%%（高=界面渲染，低=后台并发线程）",
                   report.mainThreadShare * 100),
            // 用 activeConnectionCount 而不是 connections.count：后者是连接页的明细列表，
            // 只有该页在流式订阅时才有数据。2026-08-20 的爆发事件里代理明明开着却记成
            // "活跃连接 0"，正是读错了这个字段，白丢一条归因线索。
            "窗口可见 \(windowContentIsVisible ? "是" : "否")，活跃连接 \(activeConnectionCount)，"
                + "本段日志流入 \(logLinesInWindow) 行",
            // 「哪个页面在渲染」是主线程占比高时唯一还缺的一环。同时记下正在跑的推送订阅：
            // 它们才是真正驱动重绘的源头，页面标题只说明用户看着哪儿。
            "当前页面 \(visiblePageTitle ?? "无窗口")，活跃订阅 \(activeMonitorSummary)",
            "代理状态 \(status == .on ? "开启" : "非开启")，接管方式 \(activeModes.count) 项"
        ]
        // 上面这些说得出"主线程在渲染仪表盘"，说不出主线程具体在跑什么；只有调用栈说得出。
        // 异常**持续**时采（回落时已经不在烧了），10 分钟最多一份，见 `CPUSampleCapture`。
        if let early = cpuSampleForCurrentAnomaly {
            parts.append("本段的调用栈采样：\(early.path)")
        } else if report.phase == .ongoing, let output = cpuSampleCapture.claim(now: now()) {
            parts.append("正在保存调用栈采样（\(CPUSampleCapture.durationSeconds) 秒）：\(output.path)")
            captureCPUSample(to: output)
            cpuSampleForCurrentAnomaly = output
        }
        if report.phase != .ongoing { cpuSampleForCurrentAnomaly = nil }
        recordRuntimeEvent(level: .warning, title: title, detail: parts.joined(separator: "；"))
    }

    /// 异常开始约 30 秒仍在烧就抓一份调用栈（仍受 `CPUSampleCapture` 的 10 分钟限频）。
    ///
    /// 原先只在「持续偏高」的中途报告时采，而那份报告要等开段 10 分钟后才出：真机 2026-09-30 20:19
    /// （31.7%）、10-01 14:56（13%）几次爆发都只烧了 2~3 分钟，一份调用栈都没留下，事后只能猜。
    private static let earlySampleDelay: TimeInterval = 30

    /// internal 而非 private：「短时爆发也要留下调用栈」靠这里的接线，断了不会报错。
    func ingestCPUSample(_ sample: ProcessResourceSample, logLinesInWindow: Int) {
        if let report = cpuAnomalyDetector.ingest(sample) {
            record(report, logLinesInWindow: logLinesInWindow)
        }
        captureEarlyCPUSampleIfNeeded()
    }

    private func captureEarlyCPUSampleIfNeeded() {
        guard cpuSampleForCurrentAnomaly == nil,
              let started = cpuAnomalyDetector.openAnomalyStartedAt,
              now().timeIntervalSince(started) >= Self.earlySampleDelay,
              let output = cpuSampleCapture.claim(now: now()) else { return }
        cpuSampleForCurrentAnomaly = output
        captureCPUSample(to: output)
    }

    private func captureCPUSample(to output: URL) {
        let directory = output.deletingLastPathComponent()
        let arguments = CPUSampleCapture.arguments(pid: ProcessInfo.processInfo.processIdentifier, output: output)
        let runner = cpuSampleRunner
        cpuSampleTask = Task.detached(priority: .utility) { [weak self] in
            let result = Result<Void, Error> {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try runner(arguments)
                CPUSampleCapture.prune(directory: directory)
            }
            await self?.finishCPUSample(output: output, result: result)
        }
    }

    private func finishCPUSample(output: URL, result: Result<Void, Error>) {
        cpuSampleTask = nil
        switch result {
        case .success:
            recordRuntimeEvent(
                title: "已保存 CPU 调用栈采样",
                detail: "文件：\(output.path)。可直接发给开发者定位；只保留最近 \(CPUSampleCapture.keepCount) 份。",
                announce: false
            )
        case let .failure(error):
            recordRuntimeEvent(
                level: .warning,
                title: "CPU 调用栈采样失败",
                detail: error.localizedDescription,
                announce: false
            )
        }
    }

    /// 局域网共享的当前设置。
    /// internal setter：渲染快照要能摆出"已开启且有客户端"的样子。
    var lanSharing = LANSharingSettings.defaults
    /// 实际绑定的局域网端口。与设置里的端口一致；没在监听时为 nil。
    var lanSharingBoundPort: UInt16?
    /// 共享开着却没能监听的原因（端口被占用等），共享页据此提示用户换端口。
    /// internal setter：渲染快照要能摆出失败状态。
    var lanSharingFailure: String?
    /// 局域网客户端的实时用量，共享页可见时每秒刷新。
    var lanClients: [LANClientLiveStats] = []
    @ObservationIgnored private var lanClientTracker = LANClientRateTracker()
    @ObservationIgnored private var lanClientsTask: Task<Void, Never>?
    @ObservationIgnored private var isSharingPageVisible = false

    /// 应用共享设置。**独立监听独立端口**，开关它完全不碰系统代理走的那条 loopback 监听，
    /// 因此不会掐断正在走代理的连接。
    func applyLANSharing(_ settings: LANSharingSettings) async {
        let validated: LANSharingSettings
        do {
            validated = try settings.validated()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let previous = lanSharing
        lanSharing = validated
        try? await persistSettings()
        guard previous != validated else { return }

        // 关掉、或改了端口/白名单，都先收掉旧监听再按新设置起。
        lanSharingFailure = nil
        if previous.enabled {
            proxyRelay.stopLANSharing()
            lanSharingBoundPort = nil
            lanClientTracker.reset()
            lanClients = []
        }
        guard validated.enabled else {
            if previous.enabled {
                recordRuntimeEvent(title: "已关闭局域网共享", detail: "代理入口恢复为仅本机可用")
            }
            return
        }
        await startLANSharingIfNeeded()
    }

    /// 起局域网监听。中转层没在跑时不起——那时起了也没有后端可转发。
    func startLANSharingIfNeeded() async {
        guard lanSharing.enabled, status == .on, currentRelayPort != nil else { return }
        guard lanSharingBoundPort == nil else { return }
        do {
            let port = try await proxyRelay.startLANSharing(
                port: lanSharing.port,
                policy: LANPeerPolicy(allowedCIDRs: lanSharing.allowedCIDRs)
            )
            lanSharingBoundPort = port
            lanSharingFailure = nil
            recordRuntimeEvent(
                title: "已开启局域网共享",
                detail: "监听 \(port) 端口；"
                    + (lanSharing.allowedCIDRs.isEmpty
                       ? "允许全部私网来源"
                       : "仅允许 \(lanSharing.allowedCIDRs.joined(separator: "、"))")
            )
        } catch LocalTCPRelayError.portInUse(let port) {
            // 不另选端口：别的设备存的是这个端口，悄悄换掉等于让它们全部失联。
            let message = "局域网共享没有启动：端口 \(port) 已被其他程序占用。请在共享页换一个端口后点「应用」"
            lanSharingFailure = message
            appendWarning(message)
        } catch {
            let message = "局域网共享启动失败：\(error.localizedDescription)"
            lanSharingFailure = message
            appendWarning(message)
        }
    }

    func startLANClientsMonitoring() {
        isSharingPageVisible = true
        guard lanClientsTask == nil else { return }
        lanClientsTask = Task { [weak self] in
            while !Task.isCancelled {
                let visible = await MainActor.run { () -> Bool in
                    guard let self else { return false }
                    if self.windowContentIsVisible {
                        self.refreshLANClients()
                    }
                    return self.windowContentIsVisible
                }
                guard self != nil else { return }
                try? await Task.sleep(for: .seconds(visible ? 1 : 5))
            }
        }
    }

    func stopLANClientsMonitoring() {
        isSharingPageVisible = false
        lanClientsTask?.cancel()
        lanClientsTask = nil
    }

    private func refreshLANClients() {
        // 共享没开时清空，避免关掉后还挂着上一批客户端。
        guard lanSharing.enabled, lanSharingBoundPort != nil else {
            if !lanClients.isEmpty { lanClients = [] }
            return
        }
        let snapshot = proxyRelay.lanClients()
        let updated = lanClientTracker.update(snapshot, at: now())
        // `@Observable` 不做等值判断，无条件写会让这条每秒的循环变成每秒一次全量视图失效。
        if updated != lanClients { lanClients = updated }
    }

    /// 供其他设备填写的本机地址。    /// 供其他设备填写的本机地址。只列私网 IPv4——用户要填进别的设备的代理设置里，
    /// 链路本地与 IPv6 填了多半连不上，列出来只会误导。
    var lanProxyAddresses: [String] {
        var result: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var current: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let addressPointer = entry.pointee.ifa_addr,
                  addressPointer.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                addressPointer, socklen_t(addressPointer.pointee.sa_len),
                &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let end = buffer.firstIndex(of: 0) ?? buffer.count
            let text = String(decoding: buffer[0..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // utun（TUN 自己的地址）和链路本地不是别人能填的地址。
            guard !text.hasPrefix("169.254"), !text.hasPrefix("172.19."), !result.contains(text) else { continue }
            result.append(text)
        }
        return result.sorted()
    }

    /// internal 测试入口：`finishAnomalyWindows` 的返回值被就地消费掉了，
    /// 回归需要拿到出站那条报告来断言"日志页关着时也统计到了"。
    func finishAnomalyWindowsForTesting() -> OutboundFailureReport? {
        outboundFailureDetector.finish(at: now())
    }

    /// internal 测试入口：内核停止时的 DNS 窗口结算（突发在前、慢性在后，扣除才生效）。
    func finishDNSStallWindowsForTesting() {
        let at = now()
        if let report = dnsStallDetector.finish(at: at, physicalBytes: nil) { record(report) }
        if let report = chronicDNSStallDetector.finish(at: at, physicalBytes: nil) { record(report) }
    }

    /// 内核停止前结算三个检测窗口。达不到阈值仍然不出报告，不会凭空多报。
    private func finishAnomalyWindows() {
        // 连接 ID 跟着内核走，换了内核就全部作废。
        stalledConnectionDetector.reset()
        stallCheckTask?.cancel()
        stallCheckTask = nil
        latestFeedDetails = nil
        let at = now()
        if let report = outboundFailureDetector.finish(at: at) { record(report) }
        let physicalBytes = Self.physicalByteTotal()
        if let report = dnsStallDetector.finish(at: at, physicalBytes: physicalBytes) { record(report) }
        if let report = chronicDNSStallDetector.finish(at: at, physicalBytes: physicalBytes) { record(report) }
    }

    /// 正在运行的推送订阅。每个都会把新数据写进 `@Observable` 状态从而触发重绘，
    /// 是主线程 CPU 的直接来源，比页面标题更能说明问题。
    private var activeMonitorSummary: String {
        var running: [String] = []
        if connectionsTask != nil { running.append("连接流") }
        if dashboardMonitorConsumers.contains(.dashboard) { running.append("仪表盘") }
        if dashboardMonitorConsumers.contains(.menuBar) { running.append("菜单栏") }
        if logTask != nil { running.append("日志流") }
        return running.isEmpty ? "无" : running.joined(separator: "+")
    }

    private func record(_ report: DNSStallReport) {
        let throughput: String
        switch report.kind {
        case .burst:
            // 突发报过的超时从慢性窗口里扣掉，6 小时后不再拿同一件事补报一次。
            chronicDNSStallDetector.discount(report)
            throughput = dnsStallCauseText(for: report)
        case .chronic:
            // 慢性窗口跨几个小时，建连记账只留 15 分钟，仍按网卡收发量判断（几小时里网络大体是通的）。
            throughput = Self.throughputText(report.physicalBytesDelta, conclusive: true)
        }
        // 跨度必须写进去：两种形状的窗口差 30 倍，「超时 10 次」在 2 分钟里和在 1 小时里
        // 是完全不同的两件事，不带跨度的计数没法判断严重程度。
        let span = Self.spanText(from: report.windowStart, to: report.windowEnd)
        let detail = [
            "\(span)内：节点域名解析超时 \(report.outboundServerDomainStalls) 次"
                + "（这类会让整条代理停摆），普通域名 \(report.generalStalls) 次",
            "涉及 \(report.distinctTargetCount) 个不同目标（目标本身不记录）",
            throughput
        ].joined(separator: "；")
        switch report.kind {
        case .burst:
            // 突发窗口只有 2 分钟，一段持续十几分钟的解析故障会拆成一串告警：真机 2026-10-05 22:24–22:39
            // 同一个节点域名解析不了，15 分钟里连报 7 条。节点域名（整条代理停摆）与普通域名分开合并。
            let key = report.outboundServerDomainStalls > 0 ? "DNS突发|节点域名" : "DNS突发|普通域名"
            recordCoalescedAlert(key: key, cooldown: Self.dnsBurstAlertCooldown, title: "DNS 解析持续超时", detail: detail)
        case .chronic:
            recordRuntimeEvent(level: .warning, title: "DNS 解析长期零星超时", detail: detail)
        }
    }

    static let dnsBurstAlertCooldown: TimeInterval = 30 * 60

    /// 突发超时的成因：看同一时段（前后各放宽 10 秒）直连与经节点的建连成败。
    ///
    /// 只看网卡收发量会误判：Wi-Fi 连着、外网断了时局域网照样有流量。真机 2026-10-05 04:00 断网约 1.5 分钟，
    /// 告警却写「链路正常，问题在被查询的解析器」，同期直连与节点建连其实全在超时。
    func dnsStallCauseText(for report: DNSStallReport) -> String {
        let (direct, proxied) = connectivityPulse.tallies(
            from: report.windowStart.addingTimeInterval(-10),
            to: report.windowEnd.addingTimeInterval(10)
        )
        func counts() -> String {
            var parts = ["直连 \(direct.failures)/\(direct.attempts) 次失败"]
            if proxied.attempts > 0 { parts.append("经节点 \(proxied.failures)/\(proxied.attempts) 次失败") }
            return parts.joined(separator: "、")
        }
        switch DNSStallCause.classify(direct: direct, proxied: proxied) {
        case .networkDown:
            return "同期\(counts())，是本机网络整体不通（断网、路由器重启或宽带重新拨号），不是解析器的问题，换解析器无用"
        case .resolver:
            return "同期建连基本正常（\(counts())），问题在被查询的解析器"
        case .undetermined:
            return Self.throughputText(report.physicalBytesDelta, conclusive: false)
        }
    }

    /// 只凭网卡收发量下的结论。`conclusive` 为 false 时不下「链路正常」的断语：
    /// 局域网流量也算在网卡里，外网断了它照样不为 0。
    static func throughputText(_ delta: UInt64?, conclusive: Bool) -> String {
        guard let delta else { return "网卡计数不可用" }
        guard delta > 0 else { return "期间网卡收发为 0，更像整机链路中断而非解析器故障" }
        let megabytes = String(format: "%.1f MB", Double(delta) / 1_048_576)
        return conclusive
            ? "期间网卡仍收发 \(megabytes)，链路正常，问题在被查询的解析器"
            : "期间网卡收发 \(megabytes)，但同期建连样本不足，分不清是解析器还是整机网络的问题"
    }

    // MARK: - 特权助手（零弹窗 TUN）

    private func helperIsHealthy() async -> Bool {
        guard let response = await helperClient.status() else { return false }
        // 助手版本落后或 root 内核副本不是 App 内置的这份：按「需重装」处理，不拿旧内核跑新配置。
        return response.matches(bundledSingBoxCDHashHex: await PrivilegedHelperInstaller.bundledSingBoxCDHashHex())
    }

    /// 轮询等待助手就绪。bootstrap 之后 helper 建 socket 有几十到几百毫秒的空档，
    /// 慢机器上更久；固定 sleep 会误判。返回是否在超时前就绪。
    private func waitForHelperHealthy(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await helperIsHealthy() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func startTUN(config: Data) async throws -> PrivilegedProcessRecord {
        let backend: TUNBackend
        if let activeTUNBackend {
            backend = activeTUNBackend
        } else {
            backend = await helperIsHealthy() ? .helper : .fallback
        }
        let record: PrivilegedProcessRecord
        switch backend {
        case .helper:
            // 助手可能还握着上一次遗留的内核：App 崩溃后残留、助手重启时认领回来的、
            // 或旧版本留下的僵尸内核。不先清掉的话这次会被助手以 "kernel already running"
            // 顶回来，用户在界面上就是个死胡同——只能去终端 sudo 杀进程。
            // recoverIfNeeded 没有残留时是一次 status 往返的空操作，代价可以忽略。
            try? await helperClient.recoverIfNeeded()
            do {
                record = try await helperClient.start(config: config)
            } catch PrivilegedHelperClientError.receiveFailed {
                // 没收到回应 ≠ 没起来：助手可能在我们放弃等待之后才把内核拉起来。调用方把这当成「TUN 没起」，
                // 不会去停它——于是一个 App 不知情的 root 内核接管着路由，系统 DNS 却没接管
                // （2026-10-26 iMac 实测）。让助手把它可能起好的内核收掉，再如实报失败。
                try? await helperClient.recoverIfNeeded()
                throw PrivilegedHelperClientError.receiveFailed
            }
        case .fallback:
            // 免密码助手不可用时才走这条——它每次都会弹系统密码框。
            // 必须说清楚原因：用户看到的是"装过助手了怎么又要密码"，而线索只在这里。
            //
            // **每次运行只记一条、且不发通知**：密码框本身已经是最醒目的提示，
            // 再推一条通知只是重复打扰；每次开 TUN 都记一条则会把消息页刷满
            // （待还原提示刚踩过这个坑）。
            if !notedFallbackAuthorization {
                notedFallbackAuthorization = true
                recordRuntimeEvent(
                    level: .warning,
                    title: "本次 TUN 使用一次性授权",
                    detail: "免密码助手不可用（未安装、或当前运行的 App 副本不是安装助手时的那一个），"
                        + "改用系统授权启动 TUN，因此需要输入密码。到设置页重新安装助手可恢复免密码。",
                    announce: false
                )
            }
            record = try await privilegedLauncher.start(config: config)
        }
        activeTUNBackend = backend
        return record
    }

    private func stopTUN() async throws {
        let backend: TUNBackend
        if let activeTUNBackend {
            backend = activeTUNBackend
        } else {
            backend = await helperIsHealthy() ? .helper : .fallback
        }
        switch backend {
        case .helper:
            try await helperClient.stop()
        case .fallback:
            try await privilegedLauncher.stop()
        }
        activeTUNBackend = nil
    }

    private func recoverTUNIfNeeded() async throws {
        if let backend = activeTUNBackend {
            switch backend {
            case .helper:
                try await helperClient.recoverIfNeeded()
            case .fallback:
                try await privilegedLauncher.recoverIfNeeded()
            }
            activeTUNBackend = nil
            return
        }

        var failures: [String] = []
        if let status = await helperClient.status(), status.ok, status.kernelPID != nil {
            do {
                try await helperClient.stop()
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        do {
            try await privilegedLauncher.recoverIfNeeded()
        } catch {
            failures.append(error.localizedDescription)
        }
        guard failures.isEmpty else {
            throw AppStateError.tunCleanupFailed(failures.joined(separator: "；"))
        }
    }

    /// 刷新助手安装状态（启动时、安装/卸载后、进入设置页时调用）。
    func refreshHelperInstallStatus() async {
        helperInstallStatus = PrivilegedHelperInstaller.currentStatus(
            isReachable: await helperIsHealthy()
        )
    }

    /// 安装免密码助手（一条 osascript 提权）。开 TUN 时若助手未装会自动触发（首次弹一次密码，
    /// 后续零弹窗）；也可由用户在设置页手动触发。
    func installHelper() async {
        guard !isHelperOperationInProgress else { return }
        isHelperOperationInProgress = true
        defer { isHelperOperationInProgress = false }
        helperOperationError = nil
        do {
            try await PrivilegedHelperInstaller.install(authorizer: { script, timeout in
                try await OSAScriptAuthorizer.run(script: script, timeout: timeout)
            })
            // launchctl bootstrap 之后 helper 才开始建 socket，快慢取决于机器负载。
            // 只等固定 500ms 会在慢机器上误判成"装了但没生效"，让用户反复重装。
            // 改成最多轮询 5 秒，healthy 即返回。
            if await waitForHelperHealthy(timeout: 5) {
                helperInstallStatus = .installed
            } else {
                await refreshHelperInstallStatus()
                appendWarning(
                    "助手已安装但自检未通过。请确认 kongshan.app 位于 /应用程序 下；"
                        + "若刚更新过 App，请再点一次「重新安装」（内核或助手更新后需要重新授权）"
                )
            }
        } catch {
            helperOperationError = "安装助手失败：\(error.localizedDescription)"
            appendWarning("安装助手失败：\(error.localizedDescription)")
        }
    }

    /// 卸载免密码助手（一条 osascript 提权）。
    ///
    /// 卸载会 bootout helper 并删掉 socket 与整个 state 目录——内核不先停就成了 App 再也
    /// 停不掉的残留 root 进程。UI 已在 TUN 运行时禁用本按钮，这里再兜一层：先让 helper
    /// 停掉它起的内核（不可达时由卸载脚本里的 pkill 兜底）。
    func uninstallHelper() async {
        guard !isHelperOperationInProgress else { return }
        isHelperOperationInProgress = true
        defer { isHelperOperationInProgress = false }
        helperOperationError = nil
        try? await helperClient.recoverIfNeeded()
        do {
            try await PrivilegedHelperInstaller.uninstall(authorizer: { script, timeout in
                try await OSAScriptAuthorizer.run(script: script, timeout: timeout)
            })
            await refreshHelperInstallStatus()
        } catch {
            helperOperationError = "卸载助手失败：\(error.localizedDescription)"
            appendWarning("卸载助手失败：\(error.localizedDescription)")
        }
    }

    private static func singBoxBinaryURL() -> URL {
        if let bundled = Bundle.main.url(forResource: "sing-box", withExtension: nil) {
            return bundled
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: VendoredKernel.relativePath)
    }

    /// 物理网络是否有全局（非链路本地）IPv6 地址。
    /// 排除 utun/lo/bridge/gif/stf 等虚拟/隧道接口——只看真实网卡（en/eth/pdp/ipsec）。
    /// 用于决定 TUN 是否配 IPv6 地址：物理网络无 IPv6 时给 TUN 配 IPv6 会让应用
    /// 尝试 IPv6 直连然后失败（"no route to host"），所以这种情况要剥掉 TUN 的 IPv6。
    nonisolated private static func physicalNetworkHasGlobalIPv6() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var cursor = first
        while true {
            let name = String(cString: cursor.pointee.ifa_name)
            let addr = cursor.pointee.ifa_addr
            // 虚拟/隧道接口不算物理网络——utun 是其它 VPN，lo 是回环，bridge/gif/stf 是隧道。
            let isPhysical = !name.hasPrefix("utun")
                && !name.hasPrefix("lo")
                && !name.hasPrefix("bridge")
                && !name.hasPrefix("gif")
                && !name.hasPrefix("stf")
                && !name.hasPrefix("llw")
                && !name.hasPrefix("awdl")
            if isPhysical, let addr, addr.pointee.sa_family == sa_family_t(AF_INET6) {
                let inet6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                // 链路本地 fe80::/10 不算全局 IPv6——没有它物理网络仍不可达 IPv6 目标。
                let bytes = inet6.sin6_addr.__u6_addr.__u6_addr8
                if Self.isGloballyRoutableIPv6(bytes.0, bytes.1) { return true }
            }
            guard let next = cursor.pointee.ifa_next else { break }
            cursor = next
        }
        return false
    }

    /// 这个 IPv6 地址是否**可全球路由**。只看前两个字节就够判定。
    ///
    /// 真机事故（2026-07-30）：用户开 TUN 后微信发不出图片。内核日志里全是
    /// `dial tcp [240e:...]:80: connect: no route to host`——微信的 CDN 有 AAAA 记录，
    /// 应用因此优先走 IPv6，而物理链路根本到不了全局 IPv6。
    ///
    /// 本该由 `stripIPv6()` 兜住（物理网络没 IPv6 就不给 TUN 配 IPv6，应用自然回落 IPv4），
    /// 但判定只排除了链路本地 `fe80::/10`，**把 ULA `fc00::/7` 当成了全局地址**。
    /// ULA 是 IPv6 版的 `192.168.x.x`：路由器普遍下发（用户机器上是 `fd7e:...`），
    /// 但不可全球路由。于是判定为"有 IPv6"→ TUN 配上 IPv6 → 应用尝试 IPv6 → 全数失败。
    ///
    /// `internal` 而非 `private`：这段判定值得被单测钉住，真机复现一次代价太大。
    nonisolated static func isGloballyRoutableIPv6(_ byte0: UInt8, _ byte1: UInt8) -> Bool {
        // fe80::/10 链路本地：只在本网段有意义。
        if byte0 == 0xfe && (byte1 & 0xc0) == 0x80 { return false }
        // fc00::/7 唯一本地地址（ULA）：私有段，不可全球路由。
        if (byte0 & 0xfe) == 0xfc { return false }
        // fec0::/10 站点本地：已废弃，出现了也不该当全局。
        if byte0 == 0xfe && (byte1 & 0xc0) == 0xc0 { return false }
        return true
    }
}

/// 某个配置最后一次用的选择：主节点 + 各策略组选中的成员。
///
/// 切配置原本把 `selectedNodeID` 与 `groupSelections` **一起清空**再选第一个节点，
/// 于是 A→B→A 回来后选择全丢，用户得重新找一遍自己刚才在用的节点。
struct ConfigSelectionMemory: Codable, Equatable, Sendable {
    var nodeID: UUID?
    var groupSelections: [String: String]

    init(nodeID: UUID?, groupSelections: [String: String]) {
        self.nodeID = nodeID
        self.groupSelections = groupSelections
    }
}

private struct PersistedSettings: Codable {
    let selectedNodeID: UUID?
    let testURL: String
    let preferredMode: ProxyMode?
    let tunSettings: TunSettings?
    let dnsSettings: DNSSettings?
    let subscriptionUpdateSettings: SubscriptionUpdateSettings?
    let ruleSetSettings: RuleSetSettings?
    let outboundMode: OutboundMode?
    /// 各策略组当前选中的成员（组名 → 成员名），旧版设置文件没有该字段。
    let groupSelections: [String: String]?
    /// 当前生效配置 ID 与测延迟方式，旧版设置文件没有这些字段。
    var activeConfigID: UUID?
    /// 键名换过：旧键 `speedTestMethod` 存的多是当年的默认 TCP 握手，换键让升级后一律从默认的真实延迟起步。
    var latencyTestMethod: SpeedTestMethod?
    /// 菜单栏图标样式。旧版设置文件没有该字段。
    var menuBarIconStyle: MenuBarIconStyle?
    /// 旧版 sing-box mixed 端口。保留仅为向后解码；新版不再写入，避免回滚版本把稳定
    /// 用户态入口重新交给 root 内核。
    var mixedPort: UInt16? = nil
    /// App 用户态 TCP relay 的公开端口。属于本机运行时状态，不进备份。
    var proxyRelayPort: UInt16? = nil
    var diagnosticModeEndsAt: Date? = nil
    /// 用户意图：开机自启后是否恢复上次的接管。旧设置文件没有该字段，缺省关闭。
    var autoRestoreOnLaunch: Bool? = nil
    /// 局域网共享设置。旧设置文件没有该字段，**缺省关闭**——
    /// 打开等于让同网段任何设备都能用你的出口，必须是用户显式选择。
    var lanSharing: LANSharingSettings? = nil
    /// **正常退出时**记下的接管方式快照。只在 `prepareForTermination` 写入——
    /// 崩溃或断电不会经过那里，于是不会把一次异常当成"用户想要的状态"反复恢复。
    var lastActiveModes: [ProxyMode]? = nil
    /// 配置 ID（字符串）→ 上次离开该配置时的选择。旧设置文件没有该字段，缺省为空。
    /// 键用字符串而不是 UUID：`[UUID: T]` 会被 JSONEncoder 编成 [k,v,k,v] 数组，
    /// 设置文件与备份都是用户可读的，键值对形式才看得懂。
    var configSelections: [String: ConfigSelectionMemory]? = nil
}

private struct FileSnapshot {
    let url: URL
    let data: Data?
}

private enum AppStateError: Error, LocalizedError {
    case coreCheckFailed(String)
    case coreHealthFailed(String)
    case invalidTestURL
    case missingRuntimeState
    case tunCleanupFailed(String)
    case localPortCollision

    var errorDescription: String? {
        switch self {
        case let .coreCheckFailed(message):
            "sing-box 配置校验失败：\(message)"
        case let .coreHealthFailed(message):
            "sing-box 控制接口未就绪：\(message)"
        case .invalidTestURL:
            "测延迟地址必须是 HTTP 或 HTTPS URL"
        case .missingRuntimeState:
            "运行时状态不完整，无法更新分流规则"
        case let .tunCleanupFailed(message):
            "清理旧 TUN 失败：\(message)"
        case .localPortCollision:
            "无法为系统代理入口和 sing-box 后端分配不同的本地端口"
        }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
