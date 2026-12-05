import Cocoa
import CodexProfileCore
import Foundation

@main
struct AppFeatureSmoke {
    struct Failure: Error { let message: String }
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        let ideAccount = Data(#"{"userStatus":{"email":"fixture@example.test"}}"#.utf8)
        let changedIDEAccount = Data(#"{"userStatus":{"email":"other@example.test"}}"#.utf8)
        let ideQuota = Data(#"{"response":{"groups":[{"buckets":[{"bucketId":"gemini-weekly","remainingFraction":0.9226,"resetTime":"2027-01-02T12:00:00Z"},{"bucketId":"gemini-5h","remainingFraction":0.9904,"resetTime":"2027-01-01T12:00:00Z"},{"bucketId":"3p-weekly","remainingFraction":1,"resetTime":"2027-01-02T12:00:00Z"},{"bucketId":"3p-5h","remainingFraction":0,"resetTime":"2027-01-01T12:00:00Z"}]}]}}"#.utf8)
        let ideSnapshot = try AntigravityIDEQuotaReader.snapshot(quota: ideQuota, before: ideAccount, after: ideAccount)
        try Self.require(ideSnapshot.accountVerified && ideSnapshot.buckets.count == 4
            && ideSnapshot.buckets.filter { $0.group == .gemini }.count == 2,
            "The IDE source retains Gemini and partner-model quotas independently")
        try Self.require(ideSnapshot.buckets.first { $0.id == "gemini-weekly" }?.remainingFraction == 0.9226
            && ideSnapshot.buckets.first { $0.id == "3p-5h" }?.remainingFraction == 0,
            "Preserve exact fractions and genuine zero remaining quota")
        do {
            _ = try AntigravityIDEQuotaReader.snapshot(quota: ideQuota, before: ideAccount, after: changedIDEAccount)
            throw Failure(message: "IDE account changes must discard quota")
        } catch AntigravityUsageError.accountChanged {}
        for malformed in ["true", "1.1", "-0.1"] {
            let invalid = Data(String(decoding: ideQuota, as: UTF8.self).replacingOccurrences(of: "0.9226", with: malformed).utf8)
            do {
                _ = try AntigravityIDEQuotaReader.snapshot(quota: invalid, before: ideAccount, after: ideAccount)
                throw Failure(message: "Malformed IDE fractions must fail closed")
            } catch AntigravityUsageError.invalidResponse {}
        }
        // Antigravity 2.34 omits resetTime on an unused (full) window. That must not
        // discard the whole response; a partly used window without one still fails closed.
        let unusedPartner = Data(#"{"groups":[{"buckets":[{"bucketId":"gemini-weekly","remainingFraction":0.99,"resetTime":"2027-01-02T12:00:00Z"},{"bucketId":"3p-weekly","remainingFraction":1},{"bucketId":"3p-5h","remainingFraction":1}]}]}"#.utf8)
        let unusedSnapshot = try AntigravityIDEQuotaReader.snapshot(quota: unusedPartner, before: ideAccount, after: ideAccount)
        try Self.require(unusedSnapshot.buckets.count == 3
            && unusedSnapshot.buckets.first { $0.id == "3p-5h" }?.resetAt == nil
            && ProviderQuotaPresentation.remaining(unusedSnapshot.buckets.first { $0.id == "3p-5h" }!, snapshot: unusedSnapshot) == 100,
            "An unused window without a reset time reads as 100 percent remaining")
        do {
            let partlyUsed = Data(String(decoding: unusedPartner, as: UTF8.self)
                .replacingOccurrences(of: #""bucketId":"3p-5h","remainingFraction":1"#, with: #""bucketId":"3p-5h","remainingFraction":0.5"#).utf8)
            _ = try AntigravityIDEQuotaReader.snapshot(quota: partlyUsed, before: ideAccount, after: ideAccount)
            throw Failure(message: "A partly used window without a reset time must fail closed")
        } catch AntigravityUsageError.invalidResponse {}
        let partnerOnly = ProviderUsageSnapshot(provider: .antigravity,
            buckets: ideSnapshot.buckets.filter { $0.group == .other }, observedAt: Date(),
            source: "fixture", accountVerified: true)
        try Self.require(ProviderQuotaPresentation.message(partnerOnly, provider: .antigravity).contains("Gemini quota is not reported"),
            "An incomplete fallback cannot imply Gemini has 100 percent remaining")
        try Self.require(ProviderQuotaPresentation.message(partnerOnly, provider: .antigravity).contains("Open Antigravity IDE"),
            "A closed IDE is the only case that asks the user to open it")
        // Current IDE servers keep the connection token on stdin. That is not a
        // closed IDE, so the message must explain the version change instead.
        let unsupportedIDE = ProviderUsageSnapshot(provider: .antigravity,
            buckets: partnerOnly.buckets, observedAt: Date(),
            source: "fixture", accountVerified: true, ideServerAuthUnsupported: true)
        let unsupportedMessage = ProviderQuotaPresentation.message(unsupportedIDE, provider: .antigravity)
        try Self.require(unsupportedMessage.contains("no longer exposes Gemini quota to other apps")
            && unsupportedMessage.contains("Showing Claude + GPT quota only")
            && !unsupportedMessage.contains("Open Antigravity IDE"),
            "A running IDE with the new server layout is not reported as closed")
        // A renamed Gemini id is still the same family/window. Each family/window
        // is accepted once even if the server lists both the old and new ids.
        let renamedIDEQuota = Data(#"{"response":{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.9904,"resetTime":"2027-01-01T12:00:00Z"},{"bucketId":"gemini-pro-5h","remainingFraction":0.5,"resetTime":"2027-01-01T12:00:00Z"},{"bucketId":"gemini_pro-weekly","remainingFraction":0.9226,"resetTime":"2027-01-02T12:00:00Z"},{"bucketId":"3p-weekly","remainingFraction":1},{"bucketId":"antigravity-experimental","remainingFraction":0.5}]}]}}"#.utf8)
        let renamedIDE = try AntigravityIDEQuotaReader.snapshot(quota: renamedIDEQuota, before: ideAccount, after: ideAccount)
        try Self.require(renamedIDE.buckets.filter { $0.group == .gemini }.map(\.title).sorted() == ["5 hour", "Weekly"]
            && renamedIDE.buckets.filter { $0.group == .gemini && $0.title == "5 hour" }.count == 1
            && renamedIDE.buckets.filter { $0.group == .other }.count == 1,
            "Renamed Gemini ids are mapped once per family/window and unknown ids are ignored")
        try Self.require(IconRenderer.render(primaryRemainingPercent: 74, secondaryRemainingPercent: 4).size.height == 23,
            "Menu bar digits enlarged without unbounded height")
        let mixed = IconRenderer.render(primaryRemainingPercent: 74, secondaryRemainingPercent: 4,
            primaryShowsUsed: true, secondaryShowsUsed: false)
        try Self.require(mixed.accessibilityDescription?.contains("26 percent used") == true, "Independent used mode")
        try Self.require(mixed.accessibilityDescription?.contains("4 percent remaining") == true, "Independent remaining mode")
        try Self.require(!mixed.isTemplate && mixed.size.width < 85, "Colored compact badge")
        try Self.require(IconRenderer.color(for: 50) == IconRenderer.highQuotaColor, "50 percent threshold")
        try Self.require(IconRenderer.color(for: 20) == IconRenderer.midQuotaColor, "20 percent threshold")
        try Self.require(IconRenderer.color(for: 19) == IconRenderer.lowQuotaColor, "Low quota threshold")
        let missingCodex = IconRenderer.render(primaryRemainingPercent: nil, secondaryRemainingPercent: 95)
        try Self.require(missingCodex.accessibilityDescription?.contains("5 hours unavailable") == true &&
            missingCodex.accessibilityDescription?.contains("week 95 percent remaining") == true,
            "Weekly-only Codex quota never fabricates five-hour availability")
        let weeklyReset = Date().addingTimeInterval(6 * 86400 + 20 * 3600)
        let weeklyBadge = IconRenderer.render(primaryRemainingPercent: nil, secondaryRemainingPercent: 95,
            weeklyOnly: true, weeklyResetAt: weeklyReset)
        let weeklyCompact = IconRenderer.render(primaryRemainingPercent: nil, secondaryRemainingPercent: 95,
            weeklyOnly: true, weeklyResetAt: weeklyReset, showResetCountdown: false)
        try Self.require(weeklyBadge.size.height == 23 && weeklyBadge.size.width < 120 &&
            weeklyBadge.accessibilityDescription?.contains("week 95 percent remaining") == true &&
            weeklyBadge.accessibilityDescription?.contains("5 hours") == false &&
            weeklyBadge.accessibilityDescription?.contains("resets") == true,
            "Weekly-only badge is a compact two-line number and countdown without a five-hour label")
        try Self.require(weeklyCompact.size.width <= weeklyBadge.size.width &&
            weeklyCompact.accessibilityDescription?.contains("resets") == true,
            "The visual weekly countdown can be hidden while the exact reset remains accessible")
        try Self.require(IconRenderer.render(primaryRemainingPercent: nil, secondaryRemainingPercent: 95,
            secondaryShowsUsed: true, weeklyOnly: true).accessibilityDescription?.contains("week 5 percent used") == true,
            "Weekly-only badge respects its independent used preference")
        let countdownNow = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try Self.require(IconRenderer.menuBarResetCountdown(resetAt: countdownNow.addingTimeInterval(2 * 3600 + 10 * 60),
            now: countdownNow)?.string == "2h10m", "Compact countdown uses hours and minutes")
        try Self.require(IconRenderer.menuBarResetCountdown(resetAt: countdownNow.addingTimeInterval(-1),
            now: countdownNow) == nil, "Past resets omit their menu-bar countdown")
        try Self.require(IconRenderer.menuBarResetCountdown(resetAt: nil, now: countdownNow) == nil,
            "Missing resets omit their menu-bar countdown")
        try Self.require(IconRenderer.menuBarResetCountdown(resetAt: countdownNow.addingTimeInterval(3600),
            now: countdownNow, show: false) == nil, "The menu-bar countdown preference hides every window")
        func menuBarCountdownColor(_ resetAt: Date) -> NSColor? {
            IconRenderer.menuBarResetCountdown(resetAt: resetAt, now: countdownNow)?
                .attributes(at: 0, effectiveRange: nil)[.foregroundColor] as? NSColor
        }
        let shortCountdownColor = menuBarCountdownColor(countdownNow.addingTimeInterval(2 * 3600))
        let weeklyCountdownColor = menuBarCountdownColor(countdownNow.addingTimeInterval(2 * 86400 + 3 * 3600))
        try Self.require(shortCountdownColor != nil && shortCountdownColor?.isEqual(weeklyCountdownColor) == true,
            "Every menu-bar countdown uses the same legible dimmed colour")
        let claudeUsage = ClaudeUsageSnapshot(fiveHour: ClaudeUsageWindow(usedPercentage: 25),
            sevenDay: nil, observedAt: Date(), source: .nativeBridge, isStale: false, accountVerified: true)
        let claudeBadge = ClaudeIconRenderer.render(snapshot: claudeUsage, primaryShowsUsed: false, secondaryShowsUsed: true)
        try Self.require(claudeBadge.size.height == 23 && claudeBadge.size.width < 100 && !claudeBadge.isTemplate,
            "Claude badge stays compact and colored")
        try Self.require(claudeBadge.accessibilityDescription?.contains("75 percent remaining") == true &&
            claudeBadge.accessibilityDescription?.contains("week unavailable") == true,
            "Claude missing weekly quota stays unavailable")
        let staleClaude = ClaudeUsageSnapshot(fiveHour: claudeUsage.fiveHour, sevenDay: nil,
            observedAt: Date().addingTimeInterval(-1000), source: .nativeBridge, isStale: true, accountVerified: true)
        try Self.require(ClaudeIconRenderer.render(snapshot: staleClaude, primaryShowsUsed: false, secondaryShowsUsed: false)
            .accessibilityDescription?.contains("cached quota") == true, "Historical Claude quota is explicitly labelled as cached")
        let expiredClaude = ClaudeUsageSnapshot(fiveHour: ClaudeUsageWindow(usedPercentage: 25, resetsAt: Date().addingTimeInterval(-1)),
            sevenDay: ClaudeUsageWindow(usedPercentage: 30, resetsAt: Date().addingTimeInterval(3600)),
            observedAt: Date(), source: .nativeBridge, isStale: false, accountVerified: true)
        let expiredBadge = ClaudeIconRenderer.render(snapshot: expiredClaude, primaryShowsUsed: false, secondaryShowsUsed: false)
        try Self.require(expiredBadge.accessibilityDescription?.contains("5 hours unavailable") == true &&
            expiredBadge.accessibilityDescription?.contains("week 70 percent remaining") == true,
            "Expired window stays unavailable without hiding a current independent window")
        let weeklyClaudeReset = Date().addingTimeInterval(2 * 86400 + 3 * 3600)
        let fableClaude = ClaudeUsageSnapshot(
            fiveHour: ClaudeUsageWindow(usedPercentage: 25, resetsAt: Date().addingTimeInterval(2 * 3600)),
            sevenDay: ClaudeUsageWindow(usedPercentage: 57, resetsAt: weeklyClaudeReset),
            fable: ClaudeUsageWindow(usedPercentage: 40, resetsAt: weeklyClaudeReset),
            observedAt: Date(), source: .nativeBridge, isStale: false, accountVerified: true)
        let fableBadge = ClaudeIconRenderer.render(snapshot: fableClaude,
            primaryShowsUsed: false, secondaryShowsUsed: false, fableShowsUsed: false,
            showFable: true)
        let hiddenFableBadge = ClaudeIconRenderer.render(snapshot: fableClaude,
            primaryShowsUsed: false, secondaryShowsUsed: false, fableShowsUsed: false,
            showFable: false)
        try Self.require(fableBadge.size.height == 23 &&
            fableBadge.accessibilityDescription?.contains("Fable week 60 percent remaining") == true &&
            fableBadge.accessibilityDescription?.contains("resets") == true &&
            hiddenFableBadge.accessibilityDescription?.contains("Fable") == false &&
            hiddenFableBadge.size.width < fableBadge.size.width,
            "Fable forms a second optional Claude menu-bar column with reset accessibility")
        let usedFableBadge = ClaudeIconRenderer.render(snapshot: fableClaude,
            primaryShowsUsed: false, secondaryShowsUsed: false, fableShowsUsed: true,
            showFable: true)
        try Self.require(usedFableBadge.accessibilityDescription?.contains("Fable week 40 percent used") == true,
            "Fable respects its independent Used/Left preference")
        try Self.require((fableBadge.accessibilityDescription?.components(separatedBy: "resets").count) == 4,
            "Claude accessibility keeps exact resets for the 5-hour, weekly, and Fable windows")
        let claudeCountdownNow = Date()
        let fiveHourResetOnly = ClaudeUsageSnapshot(
            fiveHour: ClaudeUsageWindow(usedPercentage: 24,
                resetsAt: claudeCountdownNow.addingTimeInterval(2 * 3600 + 10 * 60)),
            sevenDay: ClaudeUsageWindow(usedPercentage: 57),
            observedAt: claudeCountdownNow, source: .nativeBridge, isStale: false, accountVerified: true)
        let fiveHourCountdownBadge = ClaudeIconRenderer.render(snapshot: fiveHourResetOnly,
            primaryShowsUsed: false, secondaryShowsUsed: false, showFable: true,
            showResetCountdown: true, now: claudeCountdownNow)
        let fiveHourCompactBadge = ClaudeIconRenderer.render(snapshot: fiveHourResetOnly,
            primaryShowsUsed: false, secondaryShowsUsed: false, showFable: true,
            showResetCountdown: false, now: claudeCountdownNow)
        try Self.require(fiveHourCountdownBadge.size.width > fiveHourCompactBadge.size.width,
            "The Claude 5-hour row carries its own visual reset countdown")
        let fiveHourSignature = AppDelegate.claudeRenderedResetCountdowns(snapshot: fiveHourResetOnly,
            showResetCountdown: true, now: claudeCountdownNow)
        try Self.require(fiveHourSignature == [
            resetCountdown(from: fiveHourResetOnly.fiveHour?.resetsAt, now: claudeCountdownNow), "",
        ], "The no-change signature includes the Claude 5-hour countdown in the top-row position")
        let weeklyResetOnly = ClaudeUsageSnapshot(
            fiveHour: ClaudeUsageWindow(usedPercentage: 24),
            sevenDay: ClaudeUsageWindow(usedPercentage: 57,
                resetsAt: claudeCountdownNow.addingTimeInterval(2 * 86400 + 3 * 3600)),
            observedAt: claudeCountdownNow, source: .nativeBridge, isStale: false, accountVerified: true)
        let weeklyCountdownBadge = ClaudeIconRenderer.render(snapshot: weeklyResetOnly,
            primaryShowsUsed: false, secondaryShowsUsed: false, showFable: true,
            showResetCountdown: true, now: claudeCountdownNow)
        let weeklyCompactClaudeBadge = ClaudeIconRenderer.render(snapshot: weeklyResetOnly,
            primaryShowsUsed: false, secondaryShowsUsed: false, showFable: true,
            showResetCountdown: false, now: claudeCountdownNow)
        try Self.require(weeklyCountdownBadge.size.width > weeklyCompactClaudeBadge.size.width,
            "The Claude weekly row keeps its visual reset countdown")
        let weeklySignature = AppDelegate.claudeRenderedResetCountdowns(snapshot: weeklyResetOnly,
            showResetCountdown: true, now: claudeCountdownNow)
        try Self.require(weeklySignature == [
            "", resetCountdown(from: weeklyResetOnly.sevenDay?.resetsAt, now: claudeCountdownNow),
        ], "The no-change signature keeps the Claude weekly countdown in the bottom-row position")
        let fableResetOnly = ClaudeUsageSnapshot(
            fiveHour: ClaudeUsageWindow(usedPercentage: 24),
            sevenDay: ClaudeUsageWindow(usedPercentage: 57),
            fable: ClaudeUsageWindow(usedPercentage: 38,
                resetsAt: claudeCountdownNow.addingTimeInterval(6 * 86400 + 23 * 3600)),
            observedAt: claudeCountdownNow, source: .nativeBridge, isStale: false, accountVerified: true)
        let fableResetBadge = ClaudeIconRenderer.render(snapshot: fableResetOnly,
            primaryShowsUsed: false, secondaryShowsUsed: false, fableShowsUsed: false,
            showFable: true, showResetCountdown: true, now: claudeCountdownNow)
        let fableResetCompactBadge = ClaudeIconRenderer.render(snapshot: fableResetOnly,
            primaryShowsUsed: false, secondaryShowsUsed: false, fableShowsUsed: false,
            showFable: true, showResetCountdown: false, now: claudeCountdownNow)
        try Self.require(fableResetBadge.size == fableResetCompactBadge.size,
            "The Fable column is percentage-only and never reserves a separate countdown")
        let fableSignature = AppDelegate.claudeRenderedResetCountdowns(snapshot: fableResetOnly,
            showResetCountdown: true, now: claudeCountdownNow)
        try Self.require(fableSignature == ["", ""],
            "The no-change signature excludes the Fable reset countdown")
        let preferenceSuite = "fixture-menu-providers-\(UUID().uuidString)"
        let providerDefaults = UserDefaults(suiteName: preferenceSuite)!
        defer { providerDefaults.removePersistentDomain(forName: preferenceSuite) }
        try Self.require(MenuBarDisplayPreferences.showsWeeklyResetCountdown(in: providerDefaults) &&
            MenuBarDisplayPreferences.showsClaudeFableInMenuBar(in: providerDefaults),
            "Menu-bar countdowns and the Fable column default on")
        providerDefaults.set(false, forKey: MenuBarDisplayPreferences.claudeFableKey)
        try Self.require(!MenuBarDisplayPreferences.showsClaudeFableInMenuBar(in: providerDefaults),
            "The Fable menu-bar preference is independently stored")
        try Self.require(MenuBarProviders.selection(in: providerDefaults) == .both,
            "Default providers preserve both indicators")
        providerDefaults.set(false, forKey: "showClaudeInMenuBar")
        try Self.require(MenuBarProviders.selection(in: providerDefaults) == .codex,
            "Legacy Claude visibility migrates without hiding Codex")
        for choice in MenuBarProviders.allCases {
            MenuBarProviders.set(choice, in: providerDefaults)
            try Self.require(MenuBarProviders.selection(in: providerDefaults) == choice &&
                providerDefaults.bool(forKey: "showClaudeInMenuBar") == choice.showsClaude,
                "Provider selection persists and mirrors legacy preference")
        }
        providerDefaults.set("invalid", forKey: MenuBarProviders.key)
        try Self.require(MenuBarProviders.selection(in: providerDefaults) == .both,
            "Invalid selection falls back to visible providers")
        let externalCountdownNow = Date()
        let glmSnapshot = ProviderUsageSnapshot(provider: .glm,
            buckets: [
                ProviderUsageBucket(id: "five-hour", title: "5 hour", remainingFraction: 0.8,
                    resetAt: externalCountdownNow.addingTimeInterval(3 * 3600)),
                ProviderUsageBucket(id: "weekly", title: "Weekly", remainingFraction: 0.6,
                    resetAt: externalCountdownNow.addingTimeInterval(2 * 86400 + 4 * 3600)),
            ], observedAt: externalCountdownNow, source: "fixture", accountVerified: true)
        let glmBadge = ExternalProviderIconRenderer.render(provider: .glm, snapshot: glmSnapshot,
            showResetCountdown: true, now: externalCountdownNow)
        try Self.require(glmBadge.size.height == 23 &&
            glmBadge.accessibilityDescription?.contains("Weekly 60 percent remaining") == true &&
            (glmBadge.accessibilityDescription?.components(separatedBy: "resets").count) == 3,
            "GLM rows keep exact reset accessibility for the 5-hour and weekly windows")
        let glmFiveHourOnly = ProviderUsageSnapshot(provider: .glm,
            buckets: [
                ProviderUsageBucket(id: "five-hour", title: "5 hour", remainingFraction: 0.8,
                    resetAt: externalCountdownNow.addingTimeInterval(3 * 3600)),
                ProviderUsageBucket(id: "weekly", title: "Weekly", remainingFraction: 0.6),
            ], observedAt: externalCountdownNow, source: "fixture", accountVerified: true)
        let glmFiveHourCountdown = ExternalProviderIconRenderer.render(provider: .glm, snapshot: glmFiveHourOnly,
            showResetCountdown: true, now: externalCountdownNow)
        let glmFiveHourCompact = ExternalProviderIconRenderer.render(provider: .glm, snapshot: glmFiveHourOnly,
            showResetCountdown: false, now: externalCountdownNow)
        try Self.require(glmFiveHourCountdown.size.width > glmFiveHourCompact.size.width,
            "The GLM 5-hour row carries its own visual reset countdown")
        let glmSignature = AppDelegate.externalRenderedResetCountdowns(snapshot: glmFiveHourOnly,
            showResetCountdown: true, now: externalCountdownNow)
        try Self.require(glmSignature == [
            resetCountdown(from: glmFiveHourOnly.buckets[0].resetAt, now: externalCountdownNow), "",
        ], "The no-change signature includes the GLM 5-hour countdown in its row position")
        let glmMonthlyTools = ProviderUsageSnapshot(provider: .glm,
            buckets: [
                ProviderUsageBucket(id: "five-hour", title: "5 hour", remainingFraction: 0.8),
                ProviderUsageBucket(id: "monthly-tools", title: "Monthly tools / MCP", remainingFraction: 0.6,
                    resetAt: externalCountdownNow.addingTimeInterval(9 * 86400 + 4 * 3600)),
            ], observedAt: externalCountdownNow, source: "fixture", accountVerified: true)
        let glmMonthlyCountdown = ExternalProviderIconRenderer.render(provider: .glm, snapshot: glmMonthlyTools,
            showResetCountdown: true, now: externalCountdownNow)
        let glmMonthlyCompact = ExternalProviderIconRenderer.render(provider: .glm, snapshot: glmMonthlyTools,
            showResetCountdown: false, now: externalCountdownNow)
        try Self.require(glmMonthlyCountdown.size.width > glmMonthlyCompact.size.width,
            "The GLM monthly-tools row keeps its existing reset countdown")
        let glmMonthlySignature = AppDelegate.externalRenderedResetCountdowns(snapshot: glmMonthlyTools,
            showResetCountdown: true, now: externalCountdownNow)
        try Self.require(glmMonthlySignature == [
            "", resetCountdown(from: glmMonthlyTools.buckets[1].resetAt, now: externalCountdownNow),
        ], "The no-change signature keeps the GLM monthly-tools countdown")
        let antigravityRows = [
            ProviderUsageBucket(id: "gemini-weekly", title: "Weekly", remainingFraction: 0.72, group: .gemini),
            ProviderUsageBucket(id: "gemini-5h", title: "5 hour", remainingFraction: 0.91, group: .gemini),
            ProviderUsageBucket(id: "other-weekly", title: "Weekly", remainingFraction: 0.43, group: .other),
            ProviderUsageBucket(id: "other-5h", title: "5 hour", remainingFraction: 0.68, group: .other),
        ]
        let antigravityColumnOrder = ExternalProviderIconRenderer.menuBarColumns(
            provider: .antigravity, buckets: antigravityRows).map { column in column.map(\.id) }
        try Self.require(antigravityColumnOrder == [
            ["gemini-5h", "gemini-weekly"],
            ["other-5h", "other-weekly"],
        ], "Antigravity columns draw each 5-hour row above its weekly row")
        let mixedTwoWindowOrder = ExternalProviderIconRenderer.menuBarColumns(
            provider: .antigravity, buckets: [antigravityRows[0], antigravityRows[3]]).map { column in column.map(\.id) }
        try Self.require(mixedTwoWindowOrder == [["other-5h", "gemini-weekly"]],
            "Two selected Antigravity windows also draw the 5-hour row above the weekly row")
        let singleWindowOrder = ExternalProviderIconRenderer.menuBarColumns(
            provider: .antigravity, buckets: [antigravityRows[0]]).map { column in column.map(\.id) }
        try Self.require(singleWindowOrder == [["gemini-weekly"]],
            "A single Antigravity window keeps its single-row behaviour")
        for resetIndex in antigravityRows.indices {
            let buckets = antigravityRows.enumerated().map { index, bucket in
                ProviderUsageBucket(id: bucket.id, title: bucket.title, detail: bucket.detail,
                    remainingFraction: bucket.remainingFraction,
                    resetAt: index == resetIndex ? externalCountdownNow.addingTimeInterval(2 * 3600 + 30 * 60) : nil,
                    group: bucket.group)
            }
            let snapshot = ProviderUsageSnapshot(provider: .antigravity, buckets: buckets,
                observedAt: externalCountdownNow, source: "fixture", accountVerified: true)
            let withCountdown = ExternalProviderIconRenderer.render(provider: .antigravity, snapshot: snapshot,
                showResetCountdown: true, now: externalCountdownNow)
            let compact = ExternalProviderIconRenderer.render(provider: .antigravity, snapshot: snapshot,
                showResetCountdown: false, now: externalCountdownNow)
            try Self.require(withCountdown.size.width > compact.size.width,
                "Every Antigravity row carries its own visual reset countdown")
            let signature = AppDelegate.externalRenderedResetCountdowns(snapshot: snapshot,
                showResetCountdown: true, now: externalCountdownNow)
            let expected = antigravityRows.indices.map { index in
                index == resetIndex
                    ? resetCountdown(from: buckets[resetIndex].resetAt, now: externalCountdownNow)
                    : ""
            }
            try Self.require(signature == expected,
                "The no-change signature includes every Antigravity countdown in its own row position")
        }
        let antigravityAllResets = ProviderUsageSnapshot(provider: .antigravity,
            buckets: antigravityRows.enumerated().map { index, bucket in
                ProviderUsageBucket(id: bucket.id, title: bucket.title, detail: bucket.detail,
                    remainingFraction: bucket.remainingFraction,
                    resetAt: externalCountdownNow.addingTimeInterval(TimeInterval(index + 2) * 3600),
                    group: bucket.group)
            }, observedAt: externalCountdownNow, source: "fixture", accountVerified: true)
        let antigravityAccessibility = ExternalProviderIconRenderer.render(provider: .antigravity,
            snapshot: antigravityAllResets, showResetCountdown: true, now: externalCountdownNow).accessibilityDescription
        try Self.require((antigravityAccessibility?.components(separatedBy: "resets").count) == 5,
            "Antigravity accessibility keeps exact resets for all four windows")
        let combined = MenuBarCompositeRenderer.render(selected: [(weeklyBadge, "Codex"), (claudeBadge, "Claude Code")])
        try Self.require(combined.size.height == 23 && !combined.isTemplate &&
            combined.size.width == ceil(weeklyBadge.size.width) + ceil(claudeBadge.size.width) + 8 &&
            combined.accessibilityDescription?.contains("Codex") == true &&
            combined.accessibilityDescription?.contains("Claude Code") == true,
            "Both providers form one adjacent menu bar image with explicit identities")
        try Self.require(MenuBarCompositeRenderer.render(selected: [(weeklyBadge, "Codex")])
            .accessibilityDescription?.contains("Claude Code") == false,
            "Codex-only selection excludes Claude")
        try Self.require(MenuBarCompositeRenderer.render(selected: [(claudeBadge, "Claude Code")])
            .accessibilityDescription?.contains("Codex") == false,
            "Claude-only selection excludes Codex")
        try Self.require(QuotaDisplayPreferences.value(usedPercent: 101, showsUsed: false) == 0, "Clamp remaining")
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Label":"fixture.login",
            "ProgramArguments":["/usr/bin/open","-a","/fixture/Test.app","--args","--launch-at-login"],
            "RunAtLoad":true], format: .xml, options: 0)
        try Self.require(LocalLaunchAtLogin.hasExpectedContents(plist, label: "fixture.login",
            bundleURL: URL(fileURLWithPath: "/fixture/Test.app")), "Validate owned login item shape")
        try Self.require(!LocalLaunchAtLogin.hasExpectedContents(plist, label: "another.login",
            bundleURL: URL(fileURLWithPath: "/fixture/Test.app")), "Reject another app's login item")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-features-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-codex")
        try Data(Self.fake.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let environment = ["CODEX_PROFILE_HOME": root.path, "CODEX_PROFILE_TEST_CLI": executable.path,
            "RESET_APP_FIXTURE_ROOT": root.path, "PATH":"/usr/bin:/bin"]
        let paths = AppPaths(environment: environment)
        let vault = FileAuthVault(root: paths.devAuthStoreURL, authLockURL: paths.authLockURL)
        let auth = Data(#"{"tokens":{"access_token":"fixture-access","refresh_token":"fixture-refresh","account_id":"fixture-account"}}"#.utf8)
        try vault.saveAuthBlob(auth, profileID: "1")
        let store = ProfileStore(authVault: vault, environment: environment)
        let scheduleURL = paths.switcherHome.appendingPathComponent("reset-schedules.json")
        let traceURL = root.appendingPathComponent("trace.jsonl")
        let modeURL = root.appendingPathComponent("mode")
        let credit = BankedResetCredit(id: "fixture-credit", status: "available", resetType: "codexRateLimits",
            expiresAt: Date().addingTimeInterval(48 * 3600))
        let scheduler = BankedResetScheduler(store: store)
        try Self.require(scheduler.schedules.isEmpty, "No automatic schedules by default")
        try Data("uncertain".utf8).write(to: modeURL)
        try await scheduler.useNow(profileID: "1", credit: credit)
        let uncertain = scheduler.schedule(for: "1", creditID: credit.id)!
        try Self.require(uncertain.enabled && uncertain.lastAttemptAt != nil && uncertain.lastError != nil,
            "Uncertain response remains journaled for retry")
        let restarted = BankedResetScheduler(store: store)
        try await restarted.useNow(profileID: "1", credit: credit)
        let completed = restarted.schedule(for: "1", creditID: credit.id)!
        try Self.require(!completed.enabled && completed.completedAt != nil && completed.lastOutcome == "alreadyRedeemed",
            "Relaunch resolves accepted request without another credit")
        try Self.require(completed.idempotencyKey == uncertain.idempotencyKey, "Retry preserves durable request")
        let trace = try String(contentsOf: traceURL, encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        let consumes = trace.filter { $0["method"] as? String == "account/rateLimitResetCredit/consume" }
        try Self.require(consumes.count == 2, "One first attempt and one exact retry")
        for request in consumes {
            let params = request["params"] as! [String: Any]
            try Self.require(params["creditId"] as? String == credit.id, "Never substitute next credit")
            try Self.require(params["idempotencyKey"] as? String == uncertain.idempotencyKey, "Same request after restart")
        }
        try FileManager.default.removeItem(at: scheduleURL)
        try FileManager.default.removeItem(at: root.appendingPathComponent("accepted"))
        try vault.saveAuthBlob(auth, profileID: "1")
        try Data("rotate-uncertain".utf8).write(to: modeURL)
        let rotating = BankedResetScheduler(store: store)
        try await rotating.useNow(profileID: "1", credit: credit)
        let rotated = try vault.loadAuthBlob(profileID: "1")!
        try Self.require(AuthBlob.identityFingerprint(from: rotated) != AuthBlob.identityFingerprint(from: auth),
            "Fixture rotation added identity claims")
        try Self.require(rotating.schedule(for: "1", creditID: credit.id)?.accountFingerprint == AuthBlob.identityFingerprint(from: rotated),
            "Journal follows validated same-account rotation")
        let afterRotation = BankedResetScheduler(store: store)
        try await afterRotation.useNow(profileID: "1", credit: credit)
        try Self.require(afterRotation.schedule(for: "1", creditID: credit.id)?.completedAt != nil,
            "Additional identity claims do not block exact retry after relaunch")
        try FileManager.default.removeItem(at: scheduleURL)
        try Data("noop".utf8).write(to: modeURL)
        let manual = BankedResetScheduler(store: store)
        try await manual.useNow(profileID: "1", credit: credit)
        try Self.require(manual.schedule(for: "1", creditID: credit.id)?.enabled == false,
            "Manual nothing-to-reset does not enable future automatic consumption")
        try FileManager.default.removeItem(at: scheduleURL)
        let scheduled = BankedResetScheduler(store: store)
        try await scheduled.saveSchedule(profileID: "1", credit: credit, mode: .beforeExpiry,
            date: Date().addingTimeInterval(3600), hours: 24)
        try Self.require(scheduled.schedule(for: "1", creditID: credit.id)?.triggerDate(expiresAt: nil) != nil,
            "Persist expiry so cache loss does not lose trigger")
        try vault.saveAuthBlob(auth, profileID: "2")
        do {
            try await scheduled.saveSchedule(profileID: "2", credit: credit, mode: .atDate,
                date: Date().addingTimeInterval(3600), hours: 24)
            throw Failure(message: "Duplicate account/credit schedule accepted")
        } catch BankedResetScheduler.ResetError.duplicate {}
        let expired = BankedResetCredit(id: "expired", status: "available", resetType: "codexRateLimits",
            expiresAt: Date().addingTimeInterval(-1))
        do {
            try await scheduled.useNow(profileID: "1", credit: expired)
            throw Failure(message: "Expired manual reset accepted")
        } catch BankedResetScheduler.ResetError.unavailable {}
        let wrong = Data(#"{"tokens":{"access_token":"other-access","refresh_token":"other-refresh","account_id":"another-account"}}"#.utf8)
        try vault.saveAuthBlob(wrong, profileID: "1")
        do {
            try await scheduled.useNow(profileID: "1", credit: credit)
            throw Failure(message: "Changed account accepted")
        } catch BankedResetScheduler.ResetError.accountChanged {}
        let corrupt = Data("broken schedule journal".utf8)
        try corrupt.write(to: scheduleURL)
        let broken = BankedResetScheduler(store: store)
        do {
            try await broken.useNow(profileID: "1", credit: credit)
            throw Failure(message: "Corrupt schedule storage overwritten")
        } catch BankedResetScheduler.ResetError.storageUnreadable {}
        try Self.require(try Data(contentsOf: scheduleURL) == corrupt, "Preserve unreadable journal")
        let removalEnvironment = ["CODEX_PROFILE_HOME": root.appendingPathComponent("profile-removal").path]
        let removalPaths = AppPaths(environment: removalEnvironment)
        let removalVault = FileAuthVault(root: removalPaths.devAuthStoreURL, authLockURL: removalPaths.authLockURL)
        let removalStore = ProfileStore(authVault: removalVault, environment: removalEnvironment)
        try removalVault.saveAuthBlob(auth, profileID: "1")
        let oldProfile = removalStore.addProfile()
        try removalVault.saveAuthBlob(auth, profileID: oldProfile.id)
        try FileManager.default.createDirectory(at: removalPaths.liveCodexHome, withIntermediateDirectories: true)
        try auth.write(to: removalPaths.liveAuthURL)
        removalStore.setLiveProfileId(oldProfile.id)
        for protectedID in ["1", oldProfile.id] {
            do {
                try removalStore.removeProfile(protectedID)
                throw Failure(message: "Configured and live profiles must remain protected")
            } catch ProfileMutationError.cannotRemoveActiveProfile {}
        }
        removalStore.setLiveProfileId("1")
        try removalStore.removeProfile(oldProfile.id)
        let reopened = ProfileStore(authVault: removalVault, environment: removalEnvironment)
        try Self.require(!reopened.config.profiles.contains(where: { $0.id == oldProfile.id })
            && !(try removalVault.loadAuthBlob(profileID: oldProfile.id) != nil),
            "Removing an inactive profile persists and removes only its saved sign-in")
        try Self.require(try removalVault.loadAuthBlob(profileID: "1") == auth
            && Data(contentsOf: removalPaths.liveAuthURL) == auth,
            "Removing an inactive profile preserves the current account and live sign-in")
        let unconfigured = reopened.addProfile()
        try reopened.removeProfile(unconfigured.id)
        try Self.require(!reopened.config.profiles.contains(where: { $0.id == unconfigured.id }),
            "An old Not set up profile can be removed without a saved credential")
        try Self.writeIconPreviews()
        print("PASS: app display modes, login-item validation, durable reset retry, manual no-op, expiry/account guards, duplicate prevention, and corrupt-storage preservation")
    }

    @MainActor
    private static func writeIconPreviews() throws {
        guard let path = ProcessInfo.processInfo.environment["ICON_PREVIEW_DIR"], !path.isEmpty else { return }
        let now = Date()
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let codex = IconRenderer.render(primaryRemainingPercent: nil, secondaryRemainingPercent: 64,
            weeklyOnly: true, weeklyResetAt: now.addingTimeInterval(2 * 86400 + 3 * 3600),
            showResetCountdown: true)
        let claudeBase = ClaudeUsageSnapshot(
            fiveHour: ClaudeUsageWindow(usedPercentage: 24, resetsAt: now.addingTimeInterval(2 * 3600 + 10 * 60)),
            sevenDay: ClaudeUsageWindow(usedPercentage: 57, resetsAt: now.addingTimeInterval(2 * 86400 + 3 * 3600)),
            observedAt: now, source: .nativeBridge, isStale: false, accountVerified: true)
        let claudeWithFableSnapshot = ClaudeUsageSnapshot(
            fiveHour: claudeBase.fiveHour, sevenDay: claudeBase.sevenDay,
            fable: ClaudeUsageWindow(usedPercentage: 38, resetsAt: claudeBase.sevenDay?.resetsAt),
            observedAt: now, source: .nativeBridge, isStale: false, accountVerified: true)
        let claudeNoFable = ClaudeIconRenderer.render(snapshot: claudeBase,
            primaryShowsUsed: false, secondaryShowsUsed: false, showFable: true,
            showResetCountdown: true, now: now)
        let claudeFable = ClaudeIconRenderer.render(snapshot: claudeWithFableSnapshot,
            primaryShowsUsed: false, secondaryShowsUsed: false, fableShowsUsed: false,
            showFable: true, showResetCountdown: true, now: now)
        let glmSnapshot = ProviderUsageSnapshot(provider: .glm,
            buckets: [
                ProviderUsageBucket(id: "five-hour", title: "5 hour", remainingFraction: 0.82,
                    resetAt: now.addingTimeInterval(3 * 3600 + 12 * 60)),
                ProviderUsageBucket(id: "weekly", title: "Weekly", remainingFraction: 0.61,
                    resetAt: now.addingTimeInterval(2 * 86400 + 3 * 3600)),
            ], observedAt: now, source: "preview", accountVerified: true)
        let glm = ExternalProviderIconRenderer.render(provider: .glm, snapshot: glmSnapshot,
            showResetCountdown: true, now: now)
        let geminiWeeklyPreview = ProviderUsageBucket(id: "gemini-weekly", title: "Weekly", remainingFraction: 0.72,
            resetAt: now.addingTimeInterval(2 * 86400 + 3 * 3600), group: .gemini)
        let geminiFiveHourPreview = ProviderUsageBucket(id: "gemini-5h", title: "5 hour", remainingFraction: 0.91,
            resetAt: now.addingTimeInterval(3 * 3600 + 12 * 60), group: .gemini)
        let otherWeeklyPreview = ProviderUsageBucket(id: "other-weekly", title: "Weekly", remainingFraction: 0.43,
            resetAt: now.addingTimeInterval(1 * 86400 + 7 * 3600), group: .other)
        let otherFiveHourPreview = ProviderUsageBucket(id: "other-5h", title: "5 hour", remainingFraction: 0.68,
            resetAt: now.addingTimeInterval(2 * 3600 + 30 * 60), group: .other)
        let antigravityTwoSnapshot = ProviderUsageSnapshot(provider: .antigravity,
            buckets: [geminiWeeklyPreview, otherFiveHourPreview],
            observedAt: now, source: "preview", accountVerified: true)
        let antigravityFourSnapshot = ProviderUsageSnapshot(provider: .antigravity,
            buckets: [geminiWeeklyPreview, geminiFiveHourPreview, otherWeeklyPreview, otherFiveHourPreview],
            observedAt: now, source: "preview", accountVerified: true)
        let antigravityTwo = ExternalProviderIconRenderer.render(provider: .antigravity,
            snapshot: antigravityTwoSnapshot, showResetCountdown: true, now: now)
        let antigravityFour = ExternalProviderIconRenderer.render(provider: .antigravity,
            snapshot: antigravityFourSnapshot, showResetCountdown: true, now: now)
        let composite = MenuBarCompositeRenderer.render(selected: [
            (codex, "Codex"),
            (claudeFable, "Claude Code"),
            (antigravityFour, "Antigravity"),
            (glm, "GLM / Z.ai"),
        ])
        let images: [(String, NSImage)] = [
            ("codex-countdown.png", codex),
            ("claude-no-fable.png", claudeNoFable),
            ("claude-fable.png", claudeFable),
            ("glm.png", glm),
            ("antigravity-2-windows.png", antigravityTwo),
            ("antigravity-4-windows.png", antigravityFour),
            ("composite-all.png", composite),
        ]
        for (name, image) in images {
            try Self.writePNG(image, to: directory.appendingPathComponent(name), scale: 2)
        }
        print("Icon previews written to \(directory.path)")
    }

    private static func writePNG(_ image: NSImage, to url: URL, scale: CGFloat) throws {
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else {
            throw Failure(message: "Cannot preview an empty image")
        }
        let pixelWidth = max(1, Int(ceil(image.size.width * scale)))
        let pixelHeight = max(1, Int(ceil(image.size.height * scale)))
        guard let representation = NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: pixelWidth, pixelsHigh: pixelHeight, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw Failure(message: "Cannot allocate an icon preview bitmap")
        }
        if let bitmap = representation.bitmapData {
            memset(bitmap, 0, representation.bytesPerRow * representation.pixelsHigh)
        }
        guard let context = NSGraphicsContext(bitmapImageRep: representation) else {
            throw Failure(message: "Cannot create an icon preview graphics context")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero,
                   operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSImageInterpolation.high])
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        guard let data = representation.representation(using: .png, properties: [:]) else {
            throw Failure(message: "Cannot encode an icon preview PNG")
        }
        try data.write(to: url, options: .atomic)
    }

    private static let fake = #"""
    #!/usr/bin/python3
    import json, os, pathlib, sys, time
    root = pathlib.Path(os.environ['RESET_APP_FIXTURE_ROOT'])
    mode = (root/'mode').read_text()
    marker = root/'accepted'
    def reply(r, result): print(json.dumps({'id':r['id'],'result':result}), flush=True)
    for line in sys.stdin:
        r=json.loads(line)
        with (root/'trace.jsonl').open('a') as f: f.write(json.dumps(r)+'\n')
        if 'id' not in r: continue
        if r['method']=='initialize': reply(r,{})
        elif r['method']=='account/rateLimits/read':
            missing = mode in ('uncertain','rotate-uncertain') and marker.exists()
            if mode=='rotate-uncertain':
                authpath=pathlib.Path(os.environ['CODEX_HOME'])/'auth.json'
                auth=json.loads(authpath.read_text())
                auth['tokens']['id_token']='e30.eyJzdWIiOiJmaXh0dXJlLXVzZXIifQ.fixture'
                authpath.write_text(json.dumps(auth))
            credit={'id':'fixture-credit','status':'available','resetType':'codexRateLimits','expiresAt':int(time.time()+172800)}
            reply(r,{'accountId':'fixture-account','rateLimits':{'primary':{'usedPercent':25,'windowDurationMins':300},'secondary':{'usedPercent':80,'windowDurationMins':10080}},'rateLimitResetCredits':{'availableCount':0 if missing else 1,'credits':[] if missing else [credit]}})
        elif r['method']=='account/rateLimitResetCredit/consume':
            journal=json.loads((root/'.codex-multi-switcher'/'reset-schedules.json').read_text())
            entry=journal['1:fixture-credit']
            assert entry['lastAttemptAt'] and entry['idempotencyKey']==r['params']['idempotencyKey']
            assert r['params']['creditId']=='fixture-credit'
            if mode in ('uncertain','rotate-uncertain') and not marker.exists():
                marker.write_text('accepted')
                sys.exit(0)
            reply(r,{'outcome':'nothingToReset' if mode=='noop' else 'alreadyRedeemed'})
        else: raise RuntimeError('Unexpected fake request')
    """#
}
