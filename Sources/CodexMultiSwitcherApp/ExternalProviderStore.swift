import CodexProfileCore
import Combine
import Foundation

/// Usage observers are independent of the account-switching registries.
@MainActor
final class ExternalProviderStore: ObservableObject {
    @Published private(set) var snapshots: [ProviderID: ProviderUsageSnapshot] = [:]
    @Published private(set) var refreshing: Set<ProviderID> = []
    var onChange: (() -> Void)?
    /// Injected by the app so automatic refreshes honor provider visibility.
    /// Defaults to true so direct uses (tests, explicit settings actions) keep their behavior.
    var isVisible: (ProviderID) -> Bool = { _ in true }

    private let adapters: [ProviderID: any UsageProviderAdapter]
    private let now: () -> Date
    private var tasks: [ProviderID: Task<Void, Never>] = [:]
    private var taskGenerations: [ProviderID: UInt64] = [:]
    private var credentialGeneration: [ProviderID: UInt64] = [:]
    private var pendingForced: Set<ProviderID> = []
    private var lastAttempt: [ProviderID: Date] = [:]

    init(adapters: [any UsageProviderAdapter], now: @escaping () -> Date = Date.init) {
        self.adapters = Dictionary(adapters.map { ($0.providerID, $0) }, uniquingKeysWith: { first, _ in first })
        self.now = now
    }

    @discardableResult
    private func advanceTaskGeneration(_ provider: ProviderID) -> UInt64 {
        let next = self.taskGenerations[provider, default: 0] &+ 1
        self.taskGenerations[provider] = next
        return next
    }

    /// Automatic/background callers pass `respectingVisibility` so a hidden provider is
    /// never polled. Explicit per-provider settings actions leave it false.
    func refresh(_ provider: ProviderID? = nil, force: Bool = false, respectingVisibility: Bool = false) {
        for id in provider.map({ [$0] }) ?? [.antigravity, .glm] {
            if respectingVisibility && !self.isVisible(id) { continue }
            guard let adapter = adapters[id] else { continue }
            if refreshing.contains(id) {
                if force { pendingForced.insert(id) }
                continue
            }
            let state = snapshots[id]?.state
            let rateLimited = state == .error(.rateLimited)
            let cooldown: TimeInterval = rateLimited ? 300 : state == .error(.authenticationRequired) ? 120 : 29
            let now = self.now()
            let elapsed = now.timeIntervalSince(lastAttempt[id] ?? .distantPast)
            // A server request to wait is honoured even by a forced refresh.
            guard elapsed >= cooldown || (force && !rateLimited) else { continue }
            let generation = credentialGeneration[id, default: 0]
            let taskGeneration = self.advanceTaskGeneration(id)
            lastAttempt[id] = now
            refreshing.insert(id)
            tasks[id] = Task { [weak self] in
                let snapshot = await adapter.readUsageSnapshot()
                guard let self else { return }
                defer {
                    // A task that finishes after cancellation may share the provider
                    // with a newer task. Only the task that still owns this generation
                    // may clear the current bookkeeping or consume a queued force.
                    if self.taskGenerations[id] == taskGeneration {
                        self.refreshing.remove(id)
                        self.tasks[id] = nil
                        self.onChange?()
                        if self.pendingForced.remove(id) != nil { self.refresh(id, force: true) }
                    }
                }
                guard !Task.isCancelled else { return }
                guard snapshot.provider == id, self.credentialGeneration[id, default: 0] == generation else { return }
                if snapshot.state == .error(.rateLimited) { self.lastAttempt[id] = self.now() }
                // Failed reads replace the observation. Old-account numbers never
                // survive a sign-out or a failed account verification as current quota.
                self.snapshots[id] = snapshot
            }
        }
        onChange?()
    }

    func credentialsDidChange(_ provider: ProviderID) {
        credentialGeneration[provider, default: 0] &+= 1
        snapshots.removeValue(forKey: provider)
        onChange?()
        refresh(provider, force: true)
    }

    /// Cancels in-flight work so a hidden provider stops publishing; the task's
    /// cancellation and generation guards discard any late adapter result.
    func cancel(_ provider: ProviderID? = nil) {
        if let provider {
            self.advanceTaskGeneration(provider)
            tasks[provider]?.cancel()
            tasks[provider] = nil
            pendingForced.remove(provider)
            refreshing.remove(provider)
        } else {
            for provider in Array(tasks.keys) { self.advanceTaskGeneration(provider) }
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
            pendingForced.removeAll()
            refreshing.removeAll()
        }
        onChange?()
    }
}

enum ProviderQuotaPresentation {
    static func modeKey(_ provider: ProviderID, _ bucket: ProviderUsageBucket) -> String {
        let id = Data(bucket.id.utf8).base64EncodedString()
        return "usageMode.\(provider.rawValue).\(id)"
    }

    static func remaining(_ bucket: ProviderUsageBucket, snapshot: ProviderUsageSnapshot?, at date: Date = Date()) -> Double? {
        guard let snapshot, snapshot.isCurrent(at: date),
              bucket.resetAt.map({ $0 > date }) ?? true,
              let fraction = bucket.remainingFraction, fraction.isFinite else { return nil }
        return fraction * 100
    }

    static func selectedBuckets(_ snapshot: ProviderUsageSnapshot?) -> [ProviderUsageBucket] {
        guard let snapshot else { return [] }
        if snapshot.provider == .antigravity {
            // Default: every window, ordered Gemini weekly/5h then other weekly/5h, drawn as
            // two columns. Turning it off keeps the older one-window-per-group display.
            if UserDefaults.standard.object(forKey: "antigravityMenuShowsAll") as? Bool ?? true {
                func order(_ bucket: ProviderUsageBucket) -> Int {
                    (bucket.group == .gemini ? 0 : 2) + (bucket.title.lowercased().contains("week") ? 0 : 1)
                }
                return snapshot.buckets.sorted { order($0) < order($1) }
            }
            return [ProviderUsageBucketGroup.gemini, .other].compactMap { group in
                let candidates = snapshot.buckets.filter { $0.group == group }
                let selectedID = UserDefaults.standard.string(forKey: "antigravityMenuBucket.\(group.rawValue)")
                return candidates.first(where: { $0.id == selectedID }) ?? candidates.first
            }
        }
        return Array(snapshot.buckets.prefix(2))
    }

    static func message(_ snapshot: ProviderUsageSnapshot?, provider: ProviderID) -> String {
        guard let snapshot else { return "Checking existing \(provider.displayName) sign-in…" }
        switch snapshot.state {
        case .available:
            if !snapshot.accountVerified { return "Account could not be verified; quota is unavailable." }
            if !snapshot.isCurrent() { return "Observation is out of date. Refresh to read current quota." }
            if provider == .antigravity && !snapshot.buckets.contains(where: { $0.group == .gemini }) {
                if snapshot.ideServerAuthUnsupported == true {
                    return "Antigravity's latest version no longer exposes Gemini quota to other apps. Showing Claude + GPT quota only."
                }
                return "Gemini quota is not reported by this source. Open Antigravity IDE to read both model groups. Other-model quota does not measure Gemini usage."
            }
            return snapshot.buckets.isEmpty ? "The service did not report quota windows." : ""
        case .signedOut: return "Sign in to \(provider == .glm ? "ZCode / Z.ai" : "Antigravity") to read your subscription quota."
        case .unavailable: return provider == .glm
            ? "Z.ai returned no Coding Plan quota windows for this key. Check the plan and key, or try refreshing later."
            : "No supported quota source was found. See settings for connection details."
        case .error(let error):
            switch error {
            case .credentialAccessUnsupported: return "Connect a Z.ai Coding Plan API key in settings. ZCode keeps its sign-in encrypted."
            case .authenticationRequired: return provider == .glm ? "Z.ai rejected the supplied Coding Plan API key. Check it in settings, then refresh." : "Check your Antigravity CLI sign-in, then refresh."
            case .rateLimited: return "The service asked us to wait before refreshing."
            case .networkUnavailable: return "Could not reach the quota service."
            case .malformedResponse: return "The service returned an unsupported quota response."
            case .unsupported: return "This installed version does not expose supported quota data."
            case .unknown: return "Could not read the current quota."
            }
        }
    }
}
