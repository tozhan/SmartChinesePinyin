import SwiftUI
import SmartPinyinCore

private enum StatsMetricFilter: String, CaseIterable, Identifiable {
    case both = "both"
    case zhOnly = "zh"
    case enOnly = "en"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .both: return "中英合计"
        case .zhOnly: return "仅中文"
        case .enOnly: return "仅英文"
        }
    }
}

/// Interactive typing statistics dashboard supporting Day / Week / Month / Year views.
struct TypingStatsView: View {
    let refreshToken: UInt64
    let onLoadReport: (TypingStatsGranularity, Int) -> TypingStatsReport
    let onClearAll: () -> Void

    @State private var granularity: TypingStatsGranularity = .day
    @State private var dayRange: Int = 14
    @State private var weekRange: Int = 12
    @State private var monthRange: Int = 12 // 0 = all history
    @State private var metricFilter: StatsMetricFilter = .both
    @State private var report: TypingStatsReport = .empty
    @State private var hoveredBucketID: String? = nil
    @State private var showClearConfirm: Bool = false

    private let zhColor = Color(red: 0.14, green: 0.50, blue: 0.96)
    private let enColor = Color(red: 0.95, green: 0.52, blue: 0.16)

    private var activeLimit: Int {
        switch granularity {
        case .day: return dayRange
        case .week: return weekRange
        case .month: return monthRange
        case .year: return 0
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            kpiSummaryRow
                .padding(.horizontal, 18)
                .padding(.top, 12)

            controlsBar
                .padding(.horizontal, 18)

            chartCard
                .padding(.horizontal, 18)

            detailTable
                .padding(.horizontal, 18)

            footerBar
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
        }
        .onAppear { reload() }
        .onChange(of: refreshToken) { _, _ in reload() }
        .onChange(of: granularity) { _, _ in
            hoveredBucketID = nil
            reload()
        }
        .onChange(of: dayRange) { _, _ in reload() }
        .onChange(of: weekRange) { _, _ in reload() }
        .onChange(of: monthRange) { _, _ in reload() }
        .alert("确认清空所有输入统计？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                onClearAll()
                reload()
            }
        } message: {
            Text("将清除本地保存的全部按天与按月统计记录（不会影响个人词库）。")
        }
    }

    private func reload() {
        report = onLoadReport(granularity, activeLimit)
    }

    // MARK: - KPI Summary Row

    private var kpiSummaryRow: some View {
        let s = report.summary
        return HStack(spacing: 10) {
            kpiCard(title: "今日", zh: s.todayZh, en: s.todayEn)
            kpiCard(title: "本周", zh: s.thisWeekZh, en: s.thisWeekEn)
            kpiCard(title: "本月", zh: s.thisMonthZh, en: s.thisMonthEn)
            kpiCard(title: "历史累计", zh: s.allTimeZh, en: s.allTimeEn)
        }
    }

    private func kpiCard(title: String, zh: Int, en: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(zh)")
                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundColor(zhColor)
                Text("字")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer(minLength: 2)
                Text("\(en)")
                    .font(.system(size: 14, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundColor(enColor)
                Text("词")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    // MARK: - Controls Bar

    private var controlsBar: some View {
        HStack(spacing: 10) {
            Picker("维度", selection: $granularity) {
                ForEach(TypingStatsGranularity.allCases) { g in
                    Text(g.displayName).tag(g)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 210)

            if granularity == .day {
                Picker("范围", selection: $dayRange) {
                    Text("近 14 天").tag(14)
                    Text("近 30 天").tag(30)
                    Text("近 90 天").tag(90)
                    Text("近一年").tag(365)
                }
                .labelsHidden()
                .frame(width: 96)
            } else if granularity == .week {
                Picker("范围", selection: $weekRange) {
                    Text("近 12 周").tag(12)
                    Text("近 26 周").tag(26)
                    Text("近 52 周").tag(52)
                }
                .labelsHidden()
                .frame(width: 96)
            } else if granularity == .month {
                Picker("范围", selection: $monthRange) {
                    Text("近 12 月").tag(12)
                    Text("全部月份").tag(0)
                }
                .labelsHidden()
                .frame(width: 96)
            }

            Spacer()

            Picker("指标", selection: $metricFilter) {
                ForEach(StatsMetricFilter.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 196)

            Button {
                reload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help("刷新统计数据")
        }
    }

    // MARK: - Stacked Bar Chart

    private var chartCard: some View {
        let buckets = report.buckets
        let maxVal = max(1, buckets.map(displayedValue(for:)).max() ?? 1)
        let activeBucket = hoveredBucketID.flatMap { id in buckets.first(where: { $0.id == id }) }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                if let b = activeBucket {
                    Text(b.detailLabel)
                        .font(.caption.weight(.semibold))
                    Text("中文 \(b.zhChars) 字")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(zhColor)
                    Text("英文 \(b.enWords) 词")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(enColor)
                } else {
                    Text("当前范围：中文 \(report.periodZhTotal) 字 · 英文 \(report.periodEnTotal) 词")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Spacer()
                legendDot(color: zhColor, text: "中文字数")
                legendDot(color: enColor, text: "英文单词")
            }

            GeometryReader { geo in
                let barAreaHeight = max(40, geo.size.height - 20)
                let count = max(1, buckets.count)
                let spacing: CGFloat = count > 60 ? 0.5 : (count > 24 ? 2 : 5)
                let labelStep = max(1, Int(ceil(Double(count) / 10.0)))

                ZStack(alignment: .topLeading) {
                    // Horizontal reference lines (100%, 50%, 0%)
                    VStack {
                        gridLine(value: maxVal)
                        Spacer()
                        gridLine(value: maxVal / 2)
                        Spacer()
                        gridLine(value: 0)
                    }
                    .frame(height: barAreaHeight)

                    // Bars + X-axis labels
                    HStack(alignment: .bottom, spacing: spacing) {
                        ForEach(Array(buckets.enumerated()), id: \.element.id) { idx, bucket in
                            let (zhH, enH) = barHeights(for: bucket, maxVal: maxVal, barAreaHeight: barAreaHeight)
                            let isHovered = (hoveredBucketID == bucket.id)

                            VStack(spacing: 3) {
                                Spacer(minLength: 0)
                                VStack(spacing: 0) {
                                    if enH > 0 {
                                        Rectangle()
                                            .fill(enColor.opacity(isHovered ? 1.0 : 0.86))
                                            .frame(height: enH)
                                    }
                                    if zhH > 0 {
                                        Rectangle()
                                            .fill(zhColor.opacity(isHovered ? 1.0 : 0.88))
                                            .frame(height: zhH)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: count > 60 ? 1 : 3, style: .continuous))
                                .frame(maxWidth: count <= 6 ? 42 : .infinity)

                                Group {
                                    if idx % labelStep == 0 || idx == count - 1 {
                                        Text(bucket.label)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundColor(isHovered ? .primary : .secondary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    } else {
                                        Text(" ")
                                            .font(.system(size: 9))
                                    }
                                }
                                .frame(height: 14)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                hoveredBucketID = hovering ? bucket.id : (hoveredBucketID == bucket.id ? nil : hoveredBucketID)
                            }
                        }
                    }
                    .padding(.leading, 38)
                }
            }
            .frame(height: 150)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    private func displayedValue(for bucket: TypingStatsBucket) -> Int {
        switch metricFilter {
        case .both: return bucket.total
        case .zhOnly: return bucket.zhChars
        case .enOnly: return bucket.enWords
        }
    }

    private func barHeights(
        for bucket: TypingStatsBucket,
        maxVal: Int,
        barAreaHeight: CGFloat
    ) -> (zh: CGFloat, en: CGFloat) {
        let val = displayedValue(for: bucket)
        guard val > 0, maxVal > 0 else { return (0, 0) }
        let totalBarH = max(3, barAreaHeight * (CGFloat(val) / CGFloat(maxVal)))
        switch metricFilter {
        case .both:
            let zhH = totalBarH * (CGFloat(bucket.zhChars) / CGFloat(val))
            return (zhH, totalBarH - zhH)
        case .zhOnly:
            return (totalBarH, 0)
        case .enOnly:
            return (0, totalBarH)
        }
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption2).foregroundColor(.secondary)
        }
    }

    private func gridLine(value: Int) -> some View {
        HStack(spacing: 6) {
            Text(formatCompact(value))
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 32, alignment: .trailing)
            Rectangle()
                .fill(Color.secondary.opacity(0.15))
                .frame(height: 0.7)
        }
    }

    private func formatCompact(_ n: Int) -> String {
        if n >= 10_000 {
            return String(format: "%.1fw", Double(n) / 10_000.0)
        }
        if n >= 1_000 {
            return String(format: "%.1fk", Double(n) / 1_000.0)
        }
        return "\(n)"
    }

    // MARK: - Detail Table

    private var detailTable: some View {
        let nonEmptyOrRecent = report.buckets.reversed().filter { $0.total > 0 }
        let rows = nonEmptyOrRecent.isEmpty ? Array(report.buckets.reversed().prefix(7)) : nonEmptyOrRecent

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("时间区间")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("中文字数")
                    .frame(width: 82, alignment: .trailing)
                Text("英文单词")
                    .frame(width: 82, alignment: .trailing)
                Text("合计")
                    .frame(width: 88, alignment: .trailing)
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(.secondary)
            .padding(.leading, 14)
            .padding(.trailing, 24)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            List(rows) { row in
                HStack(spacing: 8) {
                    Text(row.detailLabel)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(row.zhChars)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(row.zhChars > 0 ? zhColor : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(width: 82, alignment: .trailing)
                    Text("\(row.enWords)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(row.enWords > 0 ? enColor : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(width: 82, alignment: .trailing)
                    Text("\(row.total)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(width: 88, alignment: .trailing)
                }
                .padding(.trailing, 10)
                .padding(.vertical, 1)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        let s = report.summary
        return HStack {
            Text("本地离线保存（密码框自动跳过）· 最近 365 天按天缓存（已存 \(s.cachedDailyCount) 天），1 年前自动聚合为月度数据（已归档 \(s.archivedMonthCount) 个月）")
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer()
            Button("清空统计") {
                showClearConfirm = true
            }
            .controlSize(.mini)
            .disabled(s.allTimeZh == 0 && s.allTimeEn == 0)
        }
    }
}
