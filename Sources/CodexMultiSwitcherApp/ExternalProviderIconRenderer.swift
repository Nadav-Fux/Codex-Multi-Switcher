import Cocoa
import CodexProfileCore

/// Compact quota rows retain the provider's separate model/window semantics.
enum ExternalProviderIconRenderer {
    static let antigravityLogo: NSImage? = {
        let name = "antigravity-menu.png"
        for url in [Bundle.main.resourceURL?.appendingPathComponent(name),
                    Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(name)].compactMap({ $0 }) {
            if let image = NSImage(contentsOf: url) { return image }
        }
        return nil
    }()

    private struct Row {
        let number: NSAttributedString
        let label: NSAttributedString
        let countdown: NSAttributedString?
    }

    static func menuBarColumns(provider: ProviderID, buckets: [ProviderUsageBucket]) -> [[ProviderUsageBucket]] {
        func chunked(_ input: [ProviderUsageBucket]) -> [[ProviderUsageBucket]] {
            stride(from: 0, to: input.count, by: 2).map { start in
                Array(input[start..<min(start + 2, input.count)])
            }
        }
        guard provider == .antigravity else { return chunked(buckets) }
        if buckets.count <= 2 { return chunked(Self.fiveHourFirst(buckets)) }
        var columns: [[ProviderUsageBucket]] = []
        for group in [ProviderUsageBucketGroup.gemini, .other] {
            columns.append(contentsOf: chunked(Self.fiveHourFirst(buckets.filter { $0.group == group })))
        }
        columns.append(contentsOf: chunked(Self.fiveHourFirst(buckets.filter { $0.group != .gemini && $0.group != .other })))
        return columns
    }

    private static func fiveHourFirst(_ buckets: [ProviderUsageBucket]) -> [ProviderUsageBucket] {
        buckets.enumerated().sorted { left, right in
            let leftRank = Self.periodRank(left.element)
            let rightRank = Self.periodRank(right.element)
            return leftRank == rightRank ? left.offset < right.offset : leftRank < rightRank
        }.map(\.element)
    }

    private static func periodRank(_ bucket: ProviderUsageBucket) -> Int {
        let title = bucket.title.lowercased()
        return title.contains("5") || title.contains("hour") ? 0 : 1
    }

    static func render(provider: ProviderID, snapshot: ProviderUsageSnapshot?,
                       showResetCountdown: Bool = true, now: Date = Date()) -> NSImage {
        let buckets = ProviderQuotaPresentation.selectedBuckets(snapshot)
        let columnRows = Self.menuBarColumns(provider: provider, buckets: buckets).map { column in
            column.map { bucket -> Row in
                let remaining = ProviderQuotaPresentation.remaining(bucket, snapshot: snapshot, at: now)
                let used = UserDefaults.standard.bool(forKey: ProviderQuotaPresentation.modeKey(provider, bucket))
                let amount = remaining.map { used ? 100 - $0 : $0 }
                let value = amount.map { "\(Int($0.rounded()))%" } ?? "?"
                let color = remaining.map { IconRenderer.color(for: Int($0.rounded())) } ?? IconRenderer.cachedQuotaColor
                let text = NSAttributedString(string: value, attributes: IconRenderer.quotaTextAttributes(
                    font: .monospacedDigitSystemFont(ofSize: 10, weight: .bold), color: color))
                let label = NSAttributedString(string: labelFor(bucket, provider: provider), attributes: IconRenderer.quotaTextAttributes(
                    font: .systemFont(ofSize: 7.5, weight: .medium), color: .white))
                let countdown = Self.countdown(for: bucket, snapshot: snapshot,
                    showResetCountdown: showResetCountdown, now: now)
                return Row(number: text, label: label, countdown: countdown)
            }
        }
        let rows = columnRows.flatMap { $0 }
        let identifier = NSAttributedString(string: provider == .antigravity ? "AG" : "Z", attributes: IconRenderer.quotaTextAttributes(
            font: .systemFont(ofSize: 10, weight: .bold), color: .white))
        let logo = provider == .antigravity ? antigravityLogo : nil
        let prefixWidth = logo != nil ? CGFloat(26) : identifier.size().width + 5
        let columnGap: CGFloat = 6
        let columnCount = max(1, columnRows.count)
        let labelNumberGap: CGFloat = 2
        let countdownGap: CGFloat = 2
        var columnWidths: [CGFloat] = []
        var columnMetrics: [(labelWidth: CGFloat, numberWidth: CGFloat, countdownWidth: CGFloat)] = []
        for column in 0..<columnCount {
            let rowsInColumn = column < columnRows.count ? columnRows[column] : []
            let labelWidth = rowsInColumn.map { $0.label.size().width }.max() ?? 0
            let numberWidth = rowsInColumn.map { $0.number.size().width }.max() ?? 8
            let countdownWidth = rowsInColumn.compactMap { $0.countdown?.size().width }.max() ?? 0
            columnMetrics.append((labelWidth: labelWidth, numberWidth: numberWidth, countdownWidth: countdownWidth))
            columnWidths.append(labelWidth + labelNumberGap + numberWidth
                + (countdownWidth > 0 ? countdownGap + countdownWidth : 0))
        }
        let columnsWidth = columnWidths.reduce(0, +) + columnGap * CGFloat(columnCount - 1)
        let size = NSSize(width: ceil(prefixWidth + columnsWidth + 2), height: 23)
        let image = NSImage(size: size, flipped: true) { _ in
            if let logo {
                logo.draw(in: NSRect(x: 0, y: 0, width: 23, height: 23), from: .zero,
                          operation: .sourceOver, fraction: 1, respectFlipped: true,
                          hints: [.interpolation: NSImageInterpolation.high])
            } else {
                identifier.draw(at: NSPoint(x: 0, y: (23 - identifier.size().height) / 2))
            }
            if rows.isEmpty {
                let unknown = NSAttributedString(string: "?", attributes: IconRenderer.quotaTextAttributes(
                    font: .systemFont(ofSize: 10, weight: .semibold), color: IconRenderer.cachedQuotaColor))
                unknown.draw(at: NSPoint(x: prefixWidth, y: (23 - unknown.size().height) / 2))
            }
            var columnX: [CGFloat] = []
            var x = prefixWidth
            for width in columnWidths {
                columnX.append(x)
                x += width + columnGap
            }
            let rowHeight: CGFloat = rows.count == 1 ? 23 : 11.5
            for (column, rowsInColumn) in columnRows.enumerated() {
                let metrics = columnMetrics[column]
                let rowX = columnX[column]
                let numberX = rowX + metrics.labelWidth + labelNumberGap
                for (rowIndex, row) in rowsInColumn.enumerated() {
                    let y = CGFloat(rowIndex) * rowHeight
                    row.label.draw(at: NSPoint(x: rowX,
                        y: y + (rowHeight - row.label.size().height) / 2))
                    row.number.draw(at: NSPoint(x: numberX + metrics.numberWidth - row.number.size().width,
                        y: y + (rowHeight - row.number.size().height) / 2))
                    if let countdown = row.countdown {
                        countdown.draw(at: NSPoint(x: numberX + metrics.numberWidth + countdownGap,
                            y: y + (rowHeight - countdown.size().height) / 2))
                    }
                }
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = provider.displayName + ": " + (buckets.isEmpty ? "usage unavailable" : buckets.map { bucket in
            let remaining = ProviderQuotaPresentation.remaining(bucket, snapshot: snapshot, at: now)
            let used = UserDefaults.standard.bool(forKey: ProviderQuotaPresentation.modeKey(provider, bucket))
            let amount = remaining.map { " \(Int((used ? 100 - $0 : $0).rounded())) percent \(used ? "used" : "remaining")" } ?? " unavailable"
            let reset = IconRenderer.resetAccessibility(bucket.resetAt, now: now)
            return bucket.title + amount + reset
        }.joined(separator: ", "))
        return image
    }

    private static func countdown(for bucket: ProviderUsageBucket,
                                  snapshot: ProviderUsageSnapshot?, showResetCountdown: Bool,
                                  now: Date) -> NSAttributedString? {
        IconRenderer.menuBarResetCountdown(resetAt: bucket.resetAt, now: now,
            cached: snapshot?.isCurrent(at: now) != true, show: showResetCountdown)
    }

    private static func labelFor(_ bucket: ProviderUsageBucket, provider: ProviderID) -> String {
        if provider == .antigravity {
            let family = bucket.group == .gemini ? "G" : "O"
            let period = bucket.title.lowercased().contains("week") ? "w" : bucket.title.contains("5") ? "5h" : ""
            return family + (period.isEmpty ? "" : "·" + period)
        }
        let title = bucket.title.lowercased()
        if title.contains("5") || title.contains("hour") { return "5h" }
        if title.contains("week") { return "w" }
        return "m"
    }
}
