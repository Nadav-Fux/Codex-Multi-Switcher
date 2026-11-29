import Cocoa
import CodexProfileCore

/// A separate badge keeps Claude account selection independent of Codex.
enum ClaudeIconRenderer {
    static func render(snapshot: ClaudeUsageSnapshot?, primaryShowsUsed: Bool,
                       secondaryShowsUsed: Bool, fableShowsUsed: Bool = false,
                       showFable: Bool = true, showResetCountdown: Bool = true,
                       now: Date = Date()) -> NSImage {
        let usable = snapshot.map { $0.accountVerified && now.timeIntervalSince($0.observedAt) <= 86400 } ?? false
        let cached = snapshot?.isStale == true
        func current(_ window: ClaudeUsageWindow?) -> ClaudeUsageWindow? {
            guard usable, let window, window.usedPercentage.isFinite,
                  window.resetsAt.map({ $0 > now }) ?? true else { return nil }
            return window
        }
        let windows = [current(snapshot?.fiveHour), current(snapshot?.sevenDay)]
        let fableWindow = showFable ? current(snapshot?.fable) : nil
        if windows.allSatisfy({ $0 == nil }) && fableWindow == nil { return Self.renderUnavailable() }
        let modes = [primaryShowsUsed, secondaryShowsUsed]
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        let labelFont = NSFont.systemFont(ofSize: 7.5, weight: .medium)
        let rows = windows.enumerated().map { index, window -> NSAttributedString in
            let value = window.map { modes[index] ? $0.usedPercentage : $0.remainingPercentage }
            let display = value.map { (cached ? "~" : "") + String(format: "%02d%%", Int(min(100, max(0, $0)).rounded())) } ?? "—"
            let color = cached ? IconRenderer.cachedQuotaColor
                : window.map { IconRenderer.color(for: Int($0.remainingPercentage.rounded())) } ?? IconRenderer.cachedQuotaColor
            return NSAttributedString(string: display, attributes: IconRenderer.quotaTextAttributes(
                font: numberFont, color: color))
        }
        let labels = ["5h", "w"].map { NSAttributedString(string: $0, attributes: IconRenderer.quotaTextAttributes(
            font: labelFont, color: Self.providerColor)) }
        let countdowns: [NSAttributedString?] = [
            nil,
            IconRenderer.menuBarResetCountdown(resetAt: windows[1]?.resetsAt, now: now,
                cached: cached, show: showResetCountdown),
        ]
        let labelNumberGap: CGFloat = 2
        let countdownGap: CGFloat = 2
        let baseLabelWidth = max(labels[0].size().width, labels[1].size().width)
        let baseNumberWidth = max(rows[0].size().width, rows[1].size().width)
        let baseCountdownWidth = countdowns.compactMap { $0?.size().width }.max() ?? 0
        let baseColumnWidth = baseLabelWidth + labelNumberGap + baseNumberWidth
            + (baseCountdownWidth > 0 ? countdownGap + baseCountdownWidth : 0)

        var fableLabel: NSAttributedString?
        var fableNumber: NSAttributedString?
        var fableCountdown: NSAttributedString?
        var fableColumnWidth: CGFloat = 0
        if let fableWindow {
            let value = fableShowsUsed ? fableWindow.usedPercentage : fableWindow.remainingPercentage
            let display = (cached ? "~" : "") + String(format: "%02d%%", Int(min(100, max(0, value)).rounded()))
            let color = cached ? IconRenderer.cachedQuotaColor
                : IconRenderer.color(for: Int(fableWindow.remainingPercentage.rounded()))
            let label = NSAttributedString(string: "F", attributes: IconRenderer.quotaTextAttributes(
                font: labelFont, color: Self.providerColor))
            let number = NSAttributedString(string: display, attributes: IconRenderer.quotaTextAttributes(
                font: numberFont, color: color))
            let countdown = IconRenderer.menuBarResetCountdown(resetAt: fableWindow.resetsAt, now: now,
                cached: cached, show: showResetCountdown)
            fableLabel = label
            fableNumber = number
            fableCountdown = countdown
            fableColumnWidth = label.size().width + labelNumberGap
                + max(number.size().width, countdown?.size().width ?? 0)
        }

        let columnGap: CGFloat = 5
        let hasFableColumn = fableNumber != nil
        let width = ceil(20 + baseColumnWidth + 2
            + (hasFableColumn ? columnGap + fableColumnWidth : 0))
        let size = NSSize(width: width, height: 23)
        let image = NSImage(size: size, flipped: true) { _ in
            Self.drawIdentifier()
            let rowHeight: CGFloat = 11.5
            let baseX: CGFloat = 20
            let numberX = baseX + baseLabelWidth + labelNumberGap
            let countdownX = numberX + baseNumberWidth + countdownGap
            for index in 0..<2 {
                let y = CGFloat(index) * rowHeight
                labels[index].draw(at: NSPoint(x: baseX,
                    y: y + (rowHeight - labels[index].size().height) / 2))
                rows[index].draw(at: NSPoint(x: numberX + baseNumberWidth - rows[index].size().width,
                    y: y + (rowHeight - rows[index].size().height) / 2))
                if let countdown = countdowns[index] {
                    countdown.draw(at: NSPoint(x: countdownX,
                        y: y + (rowHeight - countdown.size().height) / 2))
                }
            }
            if let fableLabel, let fableNumber {
                let fableX = baseX + baseColumnWidth + columnGap
                let fableNumberX = fableX + fableLabel.size().width + labelNumberGap
                fableLabel.draw(at: NSPoint(x: fableX,
                    y: (rowHeight - fableLabel.size().height) / 2))
                fableNumber.draw(at: NSPoint(x: fableNumberX,
                    y: (rowHeight - fableNumber.size().height) / 2))
                if let fableCountdown {
                    fableCountdown.draw(at: NSPoint(x: fableNumberX,
                        y: rowHeight + (rowHeight - fableCountdown.size().height) / 2))
                }
            }
            return true
        }
        image.isTemplate = false
        var parts: [String] = []
        for (index, window) in windows.enumerated() {
            let period = index == 0 ? "5 hours" : "week"
            guard let window else {
                parts.append("\(period) unavailable")
                continue
            }
            let amount = modes[index] ? window.usedPercentage : window.remainingPercentage
            let reset = IconRenderer.resetAccessibility(window.resetsAt, now: now)
            parts.append("\(period) \(Int(amount.rounded())) percent \(modes[index] ? "used" : "remaining")\(reset)")
        }
        if let fableWindow {
            let amount = fableShowsUsed ? fableWindow.usedPercentage : fableWindow.remainingPercentage
            let reset = IconRenderer.resetAccessibility(fableWindow.resetsAt, now: now)
            parts.append("Fable week \(Int(amount.rounded())) percent \(fableShowsUsed ? "used" : "remaining")\(reset)")
        }
        image.accessibilityDescription = (cached ? "Claude Code cached quota: " : "Claude Code quota: ")
            + parts.joined(separator: ", ")
        return image
    }

    private static let providerColor = NSColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 1)

    // A warm asterisk is a compact Claude identifier, not official logo artwork.
    private static func drawIdentifier() {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.8)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = .zero
        shadow.set()
        NSColor(srgbRed: 1, green: 0.67, blue: 0.45, alpha: 1).setStroke()
        let rays = NSBezierPath()
        for index in 0..<12 {
            let angle = CGFloat(index) * .pi / 6
            rays.move(to: NSPoint(x: 9 + cos(angle) * 2, y: 11.5 + sin(angle) * 2))
            rays.line(to: NSPoint(x: 9 + cos(angle) * 7, y: 11.5 + sin(angle) * 7))
        }
        rays.lineWidth = 1.7
        rays.lineCapStyle = .round
        rays.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func renderUnavailable() -> NSImage {
        let text = NSAttributedString(string: "?", attributes: IconRenderer.quotaTextAttributes(
            font: .systemFont(ofSize: 10, weight: .semibold), color: IconRenderer.cachedQuotaColor))
        let image = NSImage(size: NSSize(width: ceil(text.size().width + 22), height: 23), flipped: true) { _ in
            Self.drawIdentifier()
            text.draw(at: NSPoint(x: 20, y: (23 - text.size().height) / 2))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Claude Code usage unavailable: 5 hours unavailable, week unavailable"
        return image
    }
}
