import KongshanCore
import SwiftUI

/// 「AI 分流测试」页：逐站看 ChatGPT、Claude 等 AI 站点实际从哪个出口、哪个 Cloudflare 机房被访问。
/// 代理开着时显式经 kongshan 本地代理测，测的就是当前分流规则的结果（见 `AppState.refreshAIRouting`）。
struct AIRoutingTestView: View {
    @Environment(AppState.self) private var state
    @AppStorage("aiRoutingHidesIP") private var hidesIP = false
    @State private var copiedFeedback = false

    var body: some View {
        TilePage {
            TileCard("AI 分流测试", symbol: "sparkles", detail: detail, height: nil) {
                HStack(spacing: 10) {
                    if state.aiRoutingIsStale, !state.isTestingAIRouting, !state.aiRoutingResults.isEmpty {
                        StatusBadge(text: "切换前", style: Theme.warning)
                            .fixedSize()
                    }
                    Toggle("隐藏 IP", isOn: $hidesIP)
                        .toggleStyle(.checkbox)
                        .help("截图或复制分享时把出口 IP 打码")
                    if let summary = state.aiRoutingPlainTextSummary(hidesIP: hidesIP) {
                        Button(copiedFeedback ? "已复制" : "复制结果") {
                            state.copyToPasteboard(summary)
                            copiedFeedback = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedFeedback = false
                            }
                        }
                        .buttonStyle(.pill)
                        .help("复制纯文本分流测试结果")
                    }
                    if state.isTestingAIRouting {
                        Button("取消") {
                            state.cancelAIRoutingTest()
                        }
                        .buttonStyle(.pill)
                        .keyboardShortcut(.cancelAction)
                        .help("取消正在进行的 AI 分流测试")
                    } else {
                        Button {
                            Task { await state.refreshAIRouting() }
                        } label: {
                            Text("重新测试")
                        }
                        .buttonStyle(.pillProminent)
                        .keyboardShortcut("r", modifiers: .command)
                        .help("重新检测全部站点（⌘R）")
                    }
                }
            } content: {
                AIRoutingTable(hidesIP: hidesIP)
                Text("IP 与 Trace 取自各站点 Cloudflare 节点的 /cdn-cgi/trace，归属地来自 ip.sb；延迟含经代理建连与 TLS 握手。")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
        }
        .pageTopBar {}
        // 和网页版一样进页即测；代理没开时不自动测（结果只是系统直连，容易误读），点「重新测试」照样能测。
        .onAppear {
            if state.isOn, state.aiRoutingCheckedAt == nil, !state.isTestingAIRouting {
                Task { await state.refreshAIRouting() }
            }
        }
    }

    private var detail: String? {
        if state.isTestingAIRouting { return "检测中…" }
        guard let checkedAt = state.aiRoutingCheckedAt else {
            return state.isOn ? nil : "代理未开启，测的是系统当前网络"
        }
        let time = checkedAt.formatted(date: .omitted, time: .standard)
        return state.aiRoutingViaProxy ? "经 kongshan 分流 · \(time)" : "代理未开启，按系统当前网络 · \(time)"
    }
}

/// 列宽：内容区 772 宽时 Trace 列约 190，六个标签排两行；窗口放宽时只有 Trace 列变宽。
private enum AIRoutingColumn {
    static let spacing: CGFloat = 10
    static let site: CGFloat = 128
    static let status: CGFloat = 52
    static let ip: CGFloat = 128
    static let geolocation: CGFloat = 124
}

private struct AIRoutingTable: View {
    @Environment(AppState.self) private var state
    let hidesIP: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ForEach(Array(AIRoutingSite.defaultSites.enumerated()), id: \.element.id) { index, site in
                if index > 0 { Divider().overlay(Theme.separator) }
                AIRoutingRow(
                    site: site,
                    result: state.aiRoutingResults[site.name],
                    isTesting: state.isTestingAIRouting,
                    hidesIP: hidesIP
                )
            }
        }
    }

    private var header: some View {
        HStack(spacing: AIRoutingColumn.spacing) {
            Text("网站").frame(width: AIRoutingColumn.site, alignment: .leading)
            Text("状态").frame(width: AIRoutingColumn.status, alignment: .leading)
            Text("IP").frame(width: AIRoutingColumn.ip, alignment: .leading)
            Text("归属地").frame(width: AIRoutingColumn.geolocation, alignment: .leading)
            Text("Trace").frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct AIRoutingRow: View {
    let site: AIRoutingSite
    let result: AIRoutingSiteResult?
    let isTesting: Bool
    let hidesIP: Bool

    var body: some View {
        HStack(alignment: .center, spacing: AIRoutingColumn.spacing) {
            siteCell.frame(width: AIRoutingColumn.site, alignment: .leading)
            statusCell.frame(width: AIRoutingColumn.status, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(site.domains.enumerated()), id: \.element) { index, domain in
                    if index > 0 {
                        Divider().overlay(Theme.separator).padding(.vertical, 8)
                    }
                    domainRow(domain, result: result?.domains.first { $0.domain == domain })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
    }

    private var siteCell: some View {
        HStack(spacing: 8) {
            Text(String(site.name.prefix(1)))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Self.tint(site.name), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(site.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text(site.domains.joined(separator: " + "))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var statusCell: some View {
        if let result {
            switch result.status {
            case .success: StatusBadge(text: "成功", style: Theme.success)
            case .partial: StatusBadge(text: "部分", style: Theme.warning)
            case .failure: StatusBadge(text: "失败", style: Theme.danger)
            }
        } else if isTesting {
            ProgressView().controlSize(.small)
        } else {
            StatusBadge(text: "未测", style: Theme.neutral)
        }
    }

    private func domainRow(_ domain: String, result: AIRoutingDomainResult?) -> some View {
        HStack(alignment: .center, spacing: AIRoutingColumn.spacing) {
            VStack(alignment: .leading, spacing: 2) {
                if site.domains.count > 1 {
                    Text(domain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Text(ipText(result))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(width: AIRoutingColumn.ip, alignment: .leading)

            Text(geolocationText(result))
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: AIRoutingColumn.geolocation, alignment: .leading)

            traceCell(result)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func traceCell(_ result: AIRoutingDomainResult?) -> some View {
        switch result?.outcome {
        case let .success(trace, _):
            ChipFlowLayout(spacing: 5) {
                if let loc = trace.loc { TraceChip(text: "loc \(loc)") }
                if let colo = trace.colo { TraceChip(text: "colo \(colo)") }
                if let http = trace.http { TraceChip(text: http) }
                if let tls = trace.tls { TraceChip(text: tls) }
                if let warp = trace.warp { TraceChip(text: "warp \(warp)") }
                if let ms = result?.latencyMilliseconds {
                    TraceChip(text: "\(ms) ms", tint: Theme.delayColor(ms))
                }
            }
        case let .failure(reason):
            Text(reason)
                .font(.system(size: 12))
                .foregroundStyle(Theme.danger.text)
                .fixedSize(horizontal: false, vertical: true)
        case nil:
            Text("—").font(.system(size: 12)).foregroundStyle(Theme.textTertiary)
        }
    }

    private func ipText(_ result: AIRoutingDomainResult?) -> String {
        guard case let .success(trace, _) = result?.outcome else { return "—" }
        return hidesIP ? Self.masked(trace.ip) : trace.ip
    }

    private func geolocationText(_ result: AIRoutingDomainResult?) -> String {
        guard case let .success(_, geolocation) = result?.outcome else { return "—" }
        let summary = geolocation?.summary ?? ""
        return summary.isEmpty ? "查不到" : summary
    }

    /// 打码：IPv4 留前两段，IPv6 留前两组。
    static func masked(_ ip: String) -> String {
        if ip.contains(":") {
            return ip.split(separator: ":").prefix(2).joined(separator: ":") + ":****"
        }
        return ip.split(separator: ".").prefix(2).joined(separator: ".") + ".*.*"
    }

    /// 首字母方块的底色：区分站点即可，不用品牌标识。
    static func tint(_ name: String) -> Color {
        switch name {
        case "ChatGPT": Color(red: 0.45, green: 0.67, blue: 0.61)
        case "Sora": Color(red: 0.42, green: 0.48, blue: 0.95)
        case "OpenAI": Color(red: 0.10, green: 0.10, blue: 0.12)
        case "Claude": Color(red: 0.85, green: 0.47, blue: 0.34)
        case "Grok": Color(red: 0.20, green: 0.22, blue: 0.24)
        case "Anthropic": Color(red: 0.49, green: 0.36, blue: 0.30)
        case "Perplexity": Color(red: 0.13, green: 0.72, blue: 0.80)
        default: Theme.accent
        }
    }
}

private struct TraceChip: View {
    let text: String
    var tint: Color = Theme.textSecondary

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// 标签按行排，放不下就换行。
private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, maxWidth: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, maxWidth: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if !current.indices.isEmpty, needed > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
