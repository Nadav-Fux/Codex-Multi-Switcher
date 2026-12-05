import CodexProfileCore
import CryptoKit
import Foundation

enum ClaudeCurrentUsageChecks {
    struct Failure: Error { let message: String }
    actor PollCalls {
        var count = 0
        func record() { self.count += 1 }
    }
    static func check(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(message: message) }
    }
    final class FakeLoader: ClaudeUsageCredentialLoading, @unchecked Sendable {
        let lock = NSLock()
        var calls = 0
        var replacement: String?
        let rotate: Bool
        init(rotate: Bool = false) { self.rotate = rotate }
        func accessToken() throws -> String {
            self.lock.lock(); defer { self.lock.unlock() }
            self.calls += 1
            return self.replacement ?? (self.rotate && self.calls > 1 ? "fake-rotated-token" : "fake-access-secret-never-cache")
        }
        func replaceToken() { self.lock.lock(); defer { self.lock.unlock() }; self.replacement = "fake-new-account-token" }
    }
    final class FakeTransport: ClaudeUsageTransport, @unchecked Sendable {
        let lock = NSLock()
        var calls = 0
        let mismatch: Bool
        let fail: Bool
        let invalid: Bool
        let rejected: Bool
        let rateLimited: Bool
        let usageOverride: [String: Any]?
        init(mismatch: Bool = false, fail: Bool = false, invalid: Bool = false, rejected: Bool = false,
             rateLimited: Bool = false, usageOverride: [String: Any]? = nil) {
            self.mismatch = mismatch; self.fail = fail; self.invalid = invalid
            self.rejected = rejected; self.rateLimited = rateLimited
            self.usageOverride = usageOverride
        }
        func get(path: String, accessToken: String) async throws -> Data {
            self.record()
            try check(accessToken.hasPrefix("fake-"), "Only fake credentials reach fake transport")
            if self.fail { throw ClaudeCurrentUsageError.requestFailed }
            if self.rejected { throw ClaudeCurrentUsageError.credentialRejected }
            if self.rateLimited { throw ClaudeCurrentUsageError.rateLimited }
            if path == "profile" {
                return try JSONSerialization.data(withJSONObject: [
                    "account": ["uuid": "acct-fixture", "email": self.mismatch ? "other@example.test" : "fixture@example.test"],
                    "organization": ["uuid": "org-fixture"]])
            }
            let invalidUsage: [String: Any] = ["five_hour": ["utilization": true], "seven_day": ["utilization": 101]]
            let validUsage: [String: Any] = [
                "five_hour": ["utilization": 21.5, "resets_at": "2027-01-01T12:00:00.000Z"],
                "seven_day": ["utilization": 43, "resets_at": "2027-01-03T12:00:00Z"],
                "seven_day_overage_included": ["utilization": 57, "resets_at": "2027-01-04T12:00:00Z"],
                "seven_day_sonnet": NSNull(), "unknown_secret": "fake-access-secret-never-cache"]
            if self.invalid { return try JSONSerialization.data(withJSONObject: invalidUsage) }
            if let usageOverride = self.usageOverride { return try JSONSerialization.data(withJSONObject: usageOverride) }
            return try JSONSerialization.data(withJSONObject: validUsage)
        }
        private func record() { self.lock.lock(); defer { self.lock.unlock() }; self.calls += 1 }
    }

    @MainActor
    static func run(root: URL, home: URL, environment: [String: String], bridge: URL) async throws {
        let profile = ClaudeProfile(id: ClaudeProfileRegistry.defaultID, label: "Fixture",
                                    configDirectory: home.appendingPathComponent(".claude").path, isDefault: true)
        let auth = ClaudeAuthInfo(loggedIn: true, email: "fixture@example.test", organizationID: "org-fixture")
        // A rejected token must never send the native loader down an OAuth,
        // Keychain, or CLI lock path. Only the official Claude client renews it.
        // This entry point rejects before touching any real credential store.
        do {
            _ = try await ClaudeNativeCredentialLoader().renewAccessToken(
                rejectedToken: "fake-rejected-token", auth: auth, authAfter: {
                    throw Failure(message: "Native renewal must not inspect or mutate sign-in")
                })
            throw Failure(message: "Native Claude credential must remain read-only")
        } catch ClaudeCurrentUsageError.credentialRenewalUnavailable {}
        let fixed = Date()
        let policyRoot = root.appendingPathComponent("persistent-polling")
        let rateCalls = PollCalls()
        let lastKnown = ClaudeUsageSnapshot(fiveHour: ClaudeUsageWindow(usedPercentage: 22),
            sevenDay: ClaudeUsageWindow(usedPercentage: 32), observedAt: fixed,
            source: .oauthUsage, isStale: false, accountVerified: true)
        let ratePolicy = ClaudeQuotaRefreshPolicy(root: policyRoot)
        let first429 = await ratePolicy.read(identity: "account-a", seed: lastKnown, now: fixed) {
            await rateCalls.record(); throw ClaudeCurrentUsageError.rateLimited
        }
        try check(first429.failure == .rateLimited && first429.snapshot?.isStale == true
            && first429.nextRefreshAt.timeIntervalSince(fixed) == 600,
            "429 keeps historical quota and starts a ten-minute wait")
        let restartedPolicy = ClaudeQuotaRefreshPolicy(root: policyRoot)
        let beforeRetry = await restartedPolicy.read(identity: "account-a", now: fixed.addingTimeInterval(60)) {
            await rateCalls.record(); return lastKnown
        }
        try check(await rateCalls.count == 1 && beforeRetry.failure == .rateLimited,
            "Restarting or clicking Refresh cannot bypass a persisted rate-limit wait")
        let second429 = await restartedPolicy.read(identity: "account-a", now: fixed.addingTimeInterval(601)) {
            await rateCalls.record(); throw ClaudeCurrentUsageError.rateLimited
        }
        try check(await rateCalls.count == 2 && second429.nextRefreshAt.timeIntervalSince(fixed) == 1801,
            "A repeated 429 doubles the next wait")
        let forcedRateLimit = await restartedPolicy.read(identity: "account-a", now: fixed.addingTimeInterval(700), force: true) {
            await rateCalls.record(); return lastKnown
        }
        try check(await rateCalls.count == 2 && forcedRateLimit.failure == .rateLimited, "A forced refresh still honours a rate-limit wait")
        let anotherAccount = await restartedPolicy.read(identity: "account-b", now: fixed.addingTimeInterval(602)) {
            throw ClaudeCurrentUsageError.credentialRejected
        }
        try check(anotherAccount.snapshot == nil, "Historical quota cannot leak to another account")
        let connectRoot = root.appendingPathComponent("connect-polling")
        let connectCalls = PollCalls()
        let connectPolicy = ClaudeQuotaRefreshPolicy(root: connectRoot)
        _ = await connectPolicy.read(identity: "account-a", now: fixed) {
            await connectCalls.record(); throw ClaudeCurrentUsageError.credentialInteractionRequired
        }
        let unforced = await connectPolicy.read(identity: "account-a", now: fixed.addingTimeInterval(30)) {
            await connectCalls.record(); return lastKnown
        }
        try check(await connectCalls.count == 1 && unforced.failure == .credentialInteractionRequired,
            "A background refresh reuses the recent blocked result")
        let forced = await connectPolicy.read(identity: "account-a", now: fixed.addingTimeInterval(31), force: true) {
            await connectCalls.record(); return lastKnown
        }
        try check(await connectCalls.count == 2 && forced.failure == nil && forced.snapshot != nil,
            "After Connect a forced refresh asks again instead of showing the old block")
        let normalRoot = root.appendingPathComponent("normal-polling")
        let normalCalls = PollCalls()
        let normalPolicy = ClaudeQuotaRefreshPolicy(root: normalRoot)
        _ = await normalPolicy.read(identity: "account-a", now: fixed) {
            await normalCalls.record(); return lastKnown
        }
        let normalRestarted = ClaudeQuotaRefreshPolicy(root: normalRoot)
        _ = await normalRestarted.read(identity: "account-a", now: fixed.addingTimeInterval(240)) {
            await normalCalls.record(); return lastKnown
        }
        try check(await normalCalls.count == 1, "Normal API polling is at most once in five minutes across relaunches")
        let sharedRoot = root.appendingPathComponent("shared-polling")
        let sharedA = ClaudeQuotaRefreshPolicy(root: sharedRoot), sharedB = ClaudeQuotaRefreshPolicy(root: sharedRoot)
        let sharedCalls = PollCalls()
        async let firstShared = sharedA.read(identity: "account-a", now: fixed) {
            await sharedCalls.record(); try await Task.sleep(nanoseconds: 50_000_000); return lastKnown
        }
        async let secondShared = sharedB.read(identity: "account-a", now: fixed) {
            await sharedCalls.record(); try await Task.sleep(nanoseconds: 50_000_000); return lastKnown
        }
        _ = await (firstShared, secondShared)
        try check(await sharedCalls.count == 1, "Two app instances share one persisted request reservation")
        let historicalURL = root.appendingPathComponent("historical-helper-observation.json")
        let historical: [String: Any] = ["schemaVersion": 1, "profileID": profile.id,
            "configDirectory": profile.configDirectory, "authIdentityDigest": "account-a",
            "fetchedAt": fixed.timeIntervalSince1970, "usage": [
                "seven_day": ["utilization": 32],
                "seven_day_opus": ["utilization": 48],
                "seven_day_overage_included": ["utilization": 66]]]
        try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: historical), to: historicalURL)
        let imported = ClaudeQuotaRefreshPolicy.priorObservation(at: historicalURL, profile: profile, identity: "account-a", now: fixed)
        try check(imported?.isStale == true && imported?.sevenDay?.usedPercentage == 32,
            "Private prior observations survive app restarts only as explicitly historical quota")
        try check(imported?.fable?.usedPercentage == 66,
            "Prior observations import the Fable window")
        try check(imported?.modelWeekly?.usedPercentage == 48,
            "The model-weekly window falls back to seven_day_opus consistently")
        let scopedHistoricalURL = root.appendingPathComponent("scoped-historical-helper-observation.json")
        let scopedReset = Int(fixed.addingTimeInterval(86400).timeIntervalSince1970)
        let scopedHistorical: [String: Any] = ["schemaVersion": 1, "profileID": profile.id,
            "configDirectory": profile.configDirectory, "authIdentityDigest": "account-a",
            "fetchedAt": fixed.timeIntervalSince1970, "usage": [
                "seven_day": ["utilization": 32],
                "seven_day_overage_included": ["utilization": 66],
                "limits": [["kind": "weekly_scoped", "percent": 71, "resets_at": scopedReset]]]]
        try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: scopedHistorical), to: scopedHistoricalURL)
        let scopedImported = ClaudeQuotaRefreshPolicy.priorObservation(at: scopedHistoricalURL, profile: profile, identity: "account-a", now: fixed)
        try check(scopedImported?.fable?.usedPercentage == 71
            && scopedImported?.fable?.resetsAt == Date(timeIntervalSince1970: TimeInterval(scopedReset)),
            "The prior-observation cache reader prefers a lone scoped weekly limits entry")
        try check(ClaudeQuotaRefreshPolicy.priorObservation(at: historicalURL, profile: profile, identity: "account-b", now: fixed) == nil,
            "A prior observation cannot be imported for another account")
        let corruptRoot = root.appendingPathComponent("corrupt-polling")
        let corruptURL = corruptRoot.appendingPathComponent("quota-refresh-state.json")
        let corruptBytes = Data("not-json".utf8)
        try AtomicFileWriter.write(corruptBytes, to: corruptURL)
        let corruptPolicy = ClaudeQuotaRefreshPolicy(root: corruptRoot)
        let corruptCalls = PollCalls()
        _ = await corruptPolicy.read(identity: "account-a", now: fixed) {
            await corruptCalls.record(); return lastKnown
        }
        try check(await corruptCalls.count == 0 && Data(contentsOf: corruptURL) == corruptBytes,
            "Unreadable cooldown state must not trigger a blind network request or overwrite the file")
        func service(_ suffix: String, _ loader: FakeLoader = FakeLoader(), _ transport: FakeTransport = FakeTransport()) -> ClaudeCurrentUsageService {
            ClaudeCurrentUsageService(root: root.appendingPathComponent(suffix), nativeHome: home,
                                      credentialLoader: loader, transport: transport)
        }
        let loader = FakeLoader(), transport = FakeTransport()
        let current = service("oauth-success", loader, transport)
        let observation = try await current.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed)
        try check(observation.source == .oauthUsage && observation.accountMatched && !observation.isStale,
                  "Fresh response binds API account to CLI")
        try check(observation.fiveHour?.usedPercentage == 21.5 && observation.sevenDay?.resetsAt != nil
                  && observation.modelWeekly == nil, "Fractional/ordinary dates and null optional window")
        try check(observation.fable?.usedPercentage == 57 && observation.fable?.resetsAt != nil,
                  "The Fable weekly window parses from seven_day_overage_included")
        let cache = root.appendingPathComponent("oauth-success/usage-observations/claude-default.json")
        let bytes = try Data(contentsOf: cache)
        try check(!String(decoding: bytes, as: UTF8.self).contains("fake-access-secret"), "Cache contains no credentials or extra server fields")
        try check(String(decoding: bytes, as: UTF8.self).contains("seven_day_overage_included"),
                  "The serialized cache preserves the Fable window")
        let permissions = try FileManager.default.attributesOfItem(atPath: cache.path)[.posixPermissions] as! NSNumber
        try check(permissions.intValue & 0o777 == 0o600, "Observation cache created privately")
        _ = try await current.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed.addingTimeInterval(20))
        try check(transport.calls == 2 && loader.calls == 4, "Fresh cache verifies credential before/after CLI without repeated network reads")
        let cachedFable = current.cached(profile: profile, auth: auth, now: fixed)?.fable
        try check(cachedFable?.usedPercentage == 57 && cachedFable?.resetsAt == observation.fable?.resetsAt,
                  "The cached observation round-trips the Fable window")
        try check(current.cached(profile: profile, auth: auth, now: fixed.addingTimeInterval(ClaudeCurrentUsageService.cacheFreshness + 1))?.isStale == true,
                  "Cache becomes historical after the configured freshness window")
        let other = ClaudeAuthInfo(loggedIn: true, email: "other@example.test", organizationID: "org-fixture")
        try check(current.cached(profile: profile, auth: other) == nil, "No cache reuse for another account")
        do {
            _ = try await current.fetch(profile: profile, authBefore: auth, authAfter: { other }, now: fixed.addingTimeInterval(30))
            throw Failure(message: "Fresh cache must reject a changed CLI account")
        } catch is ClaudeCurrentUsageError {}
        do {
            _ = try await current.fetch(profile: profile, authBefore: auth, authAfter: {
                loader.replaceToken()
                return auth
            }, now: fixed.addingTimeInterval(30))
            throw Failure(message: "Fresh cache must reject token rotation during the final CLI check")
        } catch is ClaudeCurrentUsageError {}
        try check(current.cached(profile: profile, auth: auth, now: fixed.addingTimeInterval(30)) == nil,
                  "A rotated native token invalidates fresh cache despite unchanged CLI metadata")

        let unixFableReset = Int(fixed.addingTimeInterval(86400).timeIntervalSince1970)
        let primaryFableEntry: [String: Any] = [
            "kind": "weekly_scoped", "group": "weekly", "percent": 64.5,
            "resets_at": "2027-01-04T12:00:00.123456Z",
            "scope": ["model": ["display_name": "Fable"]],
        ]
        let fableLimitsUsage: [String: Any] = [
            "five_hour": ["utilization": 10],
            "seven_day": ["utilization": 20],
            "seven_day_overage_included": ["utilization": 57],
            "limits": [primaryFableEntry],
        ]
        let fableLimitsService = service("oauth-fable-limits", FakeLoader(), FakeTransport(usageOverride: fableLimitsUsage))
        let fableLimits = try await fableLimitsService.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed)
        try check(fableLimits.fable?.usedPercentage == 64.5,
                  "A Fable weekly_scoped limits entry wins over the legacy fallback key")
        try check(abs((fableLimits.fable?.resetsAt?.timeIntervalSince1970 ?? 0) - 1_799_064_000.123) < 0.001,
                  "Fractional ISO limits reset times parse to the reported instant")
        let scopedCacheText = String(decoding: try Data(contentsOf: root.appendingPathComponent("oauth-fable-limits/usage-observations/claude-default.json")), as: UTF8.self)
        try check(scopedCacheText.contains("seven_day_overage_included") && !scopedCacheText.contains("display_name")
            && !scopedCacheText.contains("weekly_scoped") && !scopedCacheText.contains("Fable"),
                  "The private cache normalizes a limits Fable window without model names or scope data")
        let cachedScopedFable = fableLimitsService.cached(profile: profile, auth: auth, now: fixed)?.fable
        try check(cachedScopedFable?.usedPercentage == 64.5
            && abs((cachedScopedFable?.resetsAt?.timeIntervalSince1970 ?? 0) - 1_799_064_000.123456) < 0.000001,
                  "A limits-derived Fable observation round-trips through the private cache")

        let otherScopedEntry: [String: Any] = [
            "kind": "weekly_scoped", "group": "weekly", "percent": 11,
            "scope": ["model": ["display_name": "Opus"]],
        ]
        let selectedFableEntry: [String: Any] = [
            "kind": "weekly_scoped", "group": "weekly", "percent": 72,
            "scope": ["model": ["display_name": "Claude Fable"]],
        ]
        let multipleUsage: [String: Any] = [
            "five_hour": ["utilization": 10], "seven_day": ["utilization": 20],
            "limits": [otherScopedEntry, selectedFableEntry],
        ]
        let multipleService = service("oauth-fable-among-scoped", FakeLoader(), FakeTransport(usageOverride: multipleUsage))
        let multiple = try await multipleService.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed)
        try check(multiple.fable?.usedPercentage == 72,
                  "A non-Fable scoped weekly entry never hides the Fable entry")

        let singleScopedEntry: [String: Any] = [
            "kind": "weekly_scoped", "group": "weekly", "percent": 33.25,
            "resets_at": unixFableReset,
            "scope": ["model": ["display_name": "Other"]],
        ]
        let singleUsage: [String: Any] = [
            "five_hour": ["utilization": 10], "seven_day": ["utilization": 20],
            "limits": [singleScopedEntry],
        ]
        let singleService = service("oauth-single-scoped", FakeLoader(), FakeTransport(usageOverride: singleUsage))
        let single = try await singleService.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed)
        try check(single.fable?.usedPercentage == 33.25
            && single.fable?.resetsAt == Date(timeIntervalSince1970: TimeInterval(unixFableReset)),
                  "Exactly one scoped weekly entry is the Fable fallback and accepts unix-second resets")

        let malformedPercentEntry: [String: Any] = ["kind": "weekly_scoped", "percent": "broken"]
        let outOfRangeFableEntry: [String: Any] = [
            "kind": "weekly_scoped", "percent": 101,
            "scope": ["model": ["display_name": "Fable"]],
        ]
        let unrelatedKindEntry: [String: Any] = [
            "kind": "other", "percent": 88,
            "scope": ["model": ["display_name": "Fable"]],
        ]
        let laterValidFableEntry: [String: Any] = [
            "kind": "weekly_scoped", "percent": 39,
            "scope": ["model": ["display_name": "Fable"]],
        ]
        let malformedUsage: [String: Any] = [
            "five_hour": ["utilization": 11], "seven_day": ["utilization": 21],
            "limits": ["not-a-limit", malformedPercentEntry, outOfRangeFableEntry, unrelatedKindEntry,
                       laterValidFableEntry] as [Any],
        ]
        let malformedService = service("oauth-malformed-limits", FakeLoader(), FakeTransport(usageOverride: malformedUsage))
        let malformed = try await malformedService.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed)
        try check(malformed.fiveHour?.usedPercentage == 11 && malformed.sevenDay?.usedPercentage == 21
            && malformed.fable?.usedPercentage == 39,
                  "Malformed limits entries are ignored without invalidating the rest of the usage snapshot")

        for (name, attempted, after) in [
            ("server-account", service("server-account", FakeLoader(), FakeTransport(mismatch: true)), auth),
            ("token-rotation", service("token-rotation", FakeLoader(rotate: true)), auth),
            ("cli-account", service("cli-account"), other),
            ("invalid-windows", service("invalid-windows", FakeLoader(), FakeTransport(invalid: true)), auth)] {
            do { _ = try await attempted.fetch(profile: profile, authBefore: auth, authAfter: { after }, now: fixed)
                throw Failure(message: name + " must fail")
            } catch is ClaudeCurrentUsageError {}
            try check(attempted.cached(profile: profile, auth: auth) == nil, name + " never publishes/caches mismatched data")
        }
        let blockedLoader = FakeLoader(), blockedTransport = FakeTransport()
        let blocked = service("isolated-block", blockedLoader, blockedTransport)
        let managed = ClaudeProfile(id: UUID().uuidString, label: "Managed", configDirectory: profile.configDirectory)
        let preview = ClaudeProfile(id: profile.id, label: "Preview", configDirectory: root.appendingPathComponent("preview/.claude").path, isDefault: true)
        for isolated in [managed, preview] {
            do { _ = try await blocked.fetch(profile: isolated, authBefore: auth, authAfter: { auth })
                throw Failure(message: "Isolated profile must fail before credential read")
            } catch is ClaudeCurrentUsageError {}
        }
        try check(blockedLoader.calls == 0 && blockedTransport.calls == 0, "Managed and preview do not borrow native credentials")
        let productionEligibility = ClaudeCurrentUsageService(root: root.appendingPathComponent("real-loader-never-called"))
        try check(!productionEligibility.supports(profile), "Production loader excludes fake homes before any Keychain access")
        let failureTransport = FakeTransport(fail: true)
        let backedOff = service("backoff", FakeLoader(), failureTransport)
        for delta in [0.0, 1.0, 299.0, 301.0] {
            do { _ = try await backedOff.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed.addingTimeInterval(delta))
                throw Failure(message: "Fake failure must fail")
            } catch is ClaudeCurrentUsageError {}
        }
        try check(failureTransport.calls == 2, "Failure backoff avoids minute polling for300seconds")
        let rejectedTransport = FakeTransport(rejected: true)
        let rejected = service("rejected-backoff", FakeLoader(), rejectedTransport)
        for delta in [0.0, 60.0] {
            do { _ = try await rejected.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed.addingTimeInterval(delta))
                throw Failure(message: "Rejected token must fail")
            } catch ClaudeCurrentUsageError.credentialRejected {}
        }
        try check(rejectedTransport.calls == 1, "Backoff preserves actionable rejected-token error without another request")
        let forcedFailTransport = FakeTransport(fail: true)
        let forcedFail = service("forced-retry", FakeLoader(), forcedFailTransport)
        for delta in [0.0, 30.0] {
            do { _ = try await forcedFail.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed.addingTimeInterval(delta))
                throw Failure(message: "Fake failure must fail")
            } catch is ClaudeCurrentUsageError {}
        }
        try check(forcedFailTransport.calls == 1, "An unforced retry inside backoff rethrows the cached failure")
        do { _ = try await forcedFail.fetch(profile: profile, authBefore: auth, authAfter: { auth },
                                            now: fixed.addingTimeInterval(31), force: true)
            throw Failure(message: "Fake failure must fail")
        } catch is ClaudeCurrentUsageError {}
        try check(forcedFailTransport.calls == 2, "A forced refresh retries instead of rethrowing the cached failure")
        let limitedTransport = FakeTransport(rateLimited: true)
        let limited = service("forced-rate-limit", FakeLoader(), limitedTransport)
        do { _ = try await limited.fetch(profile: profile, authBefore: auth, authAfter: { auth }, now: fixed)
            throw Failure(message: "Fake rate limit must fail")
        } catch ClaudeCurrentUsageError.rateLimited {}
        do { _ = try await limited.fetch(profile: profile, authBefore: auth, authAfter: { auth },
                                         now: fixed.addingTimeInterval(30), force: true)
            throw Failure(message: "Fake rate limit must fail")
        } catch ClaudeCurrentUsageError.rateLimited {}
        try check(limitedTransport.calls == 1, "A forced refresh still honours a rate-limit wait")

        // Store integration uses fake CLI+Keychain+HTTPS dependencies only.
        let integrated = service("store-api")
        let nativeURL = URL(fileURLWithPath: profile.configDirectory).appendingPathComponent(ClaudeUsageReader.nativeSnapshotName)
        let originalNative = try? Data(contentsOf: nativeURL)
        defer {
            if let originalNative { try? AtomicFileWriter.write(originalNative, to: nativeURL) }
            else { try? FileManager.default.removeItem(at: nativeURL) }
        }
        try? FileManager.default.removeItem(at: nativeURL)
        let store = ClaudeProfileStore(environment: environment, bridgeURL: bridge, currentUsageService: integrated,
            quotaRefreshPolicy: ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("policy-store-api")))
        store.refresh()
        let deadline = Date().addingTimeInterval(10)
        while store.isRefreshing && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(store.statuses[profile.id]?.usage?.source == .oauthUsage, "Store publishes current account usage automatically")
        let mismatchedStore = ClaudeProfileStore(environment: environment, bridgeURL: bridge,
            currentUsageService: service("store-mismatch", FakeLoader(), FakeTransport(mismatch: true)),
            quotaRefreshPolicy: ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("policy-store-mismatch")))
        mismatchedStore.refresh()
        let mismatchDeadline = Date().addingTimeInterval(10)
        while mismatchedStore.isRefreshing && Date() < mismatchDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(mismatchedStore.statuses[profile.id]?.usage == nil && mismatchedStore.statuses[profile.id]?.error != nil,
                  "Identity failure clears usage instead of republishing the pre-request observation")
        let native: [String: Any] = ["schemaVersion": 1, "profileID": profile.id, "configDirectory": profile.configDirectory,
                                   "authIdentityDigest": ClaudeUsageReader.accountFingerprint(auth)!,
                                   "fetchedAt": ISO8601DateFormatter().string(from: Date()),
                                   "fiveHour": ["usedPercent": 7], "sevenDay": NSNull()]
        try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: native), to: nativeURL)
        let untouchedLoader = FakeLoader(), untouchedTransport = FakeTransport()
        let nativeFirst = ClaudeProfileStore(environment: environment, bridgeURL: bridge,
            currentUsageService: service("store-native-priority", untouchedLoader, untouchedTransport),
            quotaRefreshPolicy: ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("policy-store-native")))
        nativeFirst.refresh()
        let nativeDeadline = Date().addingTimeInterval(10)
        while nativeFirst.isRefreshing && Date() < nativeDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(nativeFirst.statuses[profile.id]?.usage?.source == .nativeBridge && untouchedTransport.calls == 0,
                  "A fresh account-matched native bridge avoids quota API calls")
        var oldNative = native
        oldNative["fetchedAt"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-600))
        try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: oldNative), to: nativeURL)
        let fallback = ClaudeProfileStore(environment: environment, bridgeURL: bridge,
            currentUsageService: service("store-bridge-fallback", FakeLoader(), FakeTransport(fail: true)),
            quotaRefreshPolicy: ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("policy-store-fallback")))
        fallback.refresh()
        let fallbackDeadline = Date().addingTimeInterval(10)
        while fallback.isRefreshing && Date() < fallbackDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(fallback.statuses[profile.id]?.usage?.source == .nativeBridge && fallback.statuses[profile.id]?.error != nil,
                  "A failed live read preserves a matching bridge observation as fallback")
        let olderAPI = ClaudeUsageSnapshot(fiveHour: ClaudeUsageWindow(usedPercentage: 50), sevenDay: nil,
            observedAt: Date().addingTimeInterval(-1200), source: .oauthUsage, isStale: true, accountVerified: true)
        let oldPolicy = ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("policy-old-api"))
        _ = await oldPolicy.read(identity: ClaudeUsageReader.accountFingerprint(auth)!, seed: olderAPI) {
            throw ClaudeCurrentUsageError.rateLimited
        }
        let cooledTransport = FakeTransport()
        let cooledStore = ClaudeProfileStore(environment: environment, bridgeURL: bridge,
            currentUsageService: service("cooled-store", FakeLoader(), cooledTransport), quotaRefreshPolicy: oldPolicy)
        cooledStore.refresh()
        let cooledDeadline = Date().addingTimeInterval(10)
        while cooledStore.isRefreshing && Date() < cooledDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(cooledStore.statuses[profile.id]?.usage?.source == .nativeBridge && cooledTransport.calls == 0,
            "A more recent bridge observation wins over older API history during a persisted cooldown")

        // A default profile with no account metadata and no usage is a sign-in
        // candidate, not Connected: `loggedIn` nil is unknown, not logged in.
        // It needs its own switcher home too: the shared registry's default
        // profile points at another Claude home and would fail validation
        // before refresh ever publishes a status.
        let unsignedHome = root.appendingPathComponent("unsigned-claude-home")
        try FileManager.default.createDirectory(at: unsignedHome, withIntermediateDirectories: true)
        let unsignedSwitcherHome = root.appendingPathComponent("unsigned-switcher-home")
        var unsignedEnv = environment
        unsignedEnv["CLAUDE_PROFILE_USER_HOME"] = unsignedHome.path
        unsignedEnv["HOME"] = unsignedHome.path
        unsignedEnv["CODEX_PROFILE_HOME"] = unsignedSwitcherHome.path
        unsignedEnv["CODEX_PROFILE_TEST_HOME"] = unsignedSwitcherHome.path
        let unsignedStore = ClaudeProfileStore(environment: unsignedEnv, bridgeURL: bridge,
            currentUsageService: ClaudeCurrentUsageService(root: root.appendingPathComponent("unsigned-store"),
                nativeHome: unsignedHome, credentialLoader: FakeLoader(), transport: FakeTransport()),
            quotaRefreshPolicy: ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("policy-unsigned")))
        guard let unsignedProfile = unsignedStore.profiles.first(where: { $0.isDefault }) else {
            throw Failure(message: "Default profile missing")
        }
        unsignedStore.refresh()
        // Wait for the refresh to publish a completed status: `isRefreshing`
        // can still be false right after refresh() is called, and the eager
        // busy placeholder alone would still report `.checking`.
        let unsignedDeadline = Date().addingTimeInterval(10)
        while unsignedStore.statuses[unsignedProfile.id]?.busy != false, Date() < unsignedDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try check(unsignedStore.connectionState(unsignedProfile) == .needsSignIn,
            "A default profile without account metadata offers Sign In, not Connected")
        print("Claude current usage checks passed (fake credentials/HTTPS, identity races, private cache, backoff, isolation, store priority).")
    }

    /// Exercises the live `claude auth status` recovery with fake executables only:
    /// a signed-out answer, the post-sign-in Connect poll, and unknown answers.
    @MainActor
    static func runSignInRecovery(root: URL, bridge: URL) async throws {
        let fm = FileManager.default
        let home = root.appendingPathComponent("signin-home")
        let switcher = root.appendingPathComponent("signin-switcher")
        let bin = root.appendingPathComponent("signin-bin")
        for directory in [home, switcher, bin] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: ["oauthAccount": [
            "emailAddress": "signin@example.test", "accountUuid": "acct-signin",
        ]]), to: home.appendingPathComponent(".claude.json"))
        let claude = bin.appendingPathComponent("claude")
        func writeClaude(_ script: String) throws {
            try AtomicFileWriter.write(Data(script.utf8), to: claude)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        }
        func authStatusScript(_ status: String) -> String {
            """
            #!/bin/sh
            if [ "$1" = "-p" ]; then
              printf '%s' '{"usage":{},"is_error":false,"num_turns":0}'; exit 0
            fi
            printf '%s' \(ClaudeCLIService.shellQuote(status)); exit 0
            """
        }
        var preferenceSuites: [String] = []
        defer { preferenceSuites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) } }
        func makeHelper(_ name: String) throws -> (ClaudeUsageHelperClient, URL) {
            let directory = root.appendingPathComponent("signin-helper-\(name)")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let executable = directory.appendingPathComponent("fixture-helper")
            let manifest = directory.appendingPathComponent("manifest.json")
            let calls = directory.appendingPathComponent("calls")
            let read = directory.appendingPathComponent("read.json")
            let ok = directory.appendingPathComponent("ok.json")
            let script = """
            #!/bin/sh
            echo "$1" >> \(ClaudeCLIService.shellQuote(calls.path))
            case "$1" in
              read) cat \(ClaudeCLIService.shellQuote(read.path));;
              authorize|verify) cat \(ClaudeCLIService.shellQuote(ok.path));;
              *) exit 1;;
            esac
            """
            try AtomicFileWriter.write(Data(script.utf8), to: executable)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let hash = SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
            try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "sha256": hash]),
                                       to: manifest)
            try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                "error": ClaudeCurrentUsageError.credentialUnavailable.rawValue]), to: read)
            try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: ["schemaVersion": 1]), to: ok)
            let suite = "claude-signin-helper-" + UUID().uuidString
            preferenceSuites.append(suite)
            let preferences = UserDefaults(suiteName: suite)!
            return (ClaudeUsageHelperClient(executable: executable, manifest: manifest, preferences: preferences), calls)
        }
        func makeStore(_ name: String, helper: ClaudeUsageHelperClient) -> ClaudeProfileStore {
            let environment = ["HOME": home.path, "CLAUDE_PROFILE_USER_HOME": home.path,
                               "CODEX_PROFILE_HOME": switcher.path, "CODEX_PROFILE_TEST_HOME": switcher.path,
                               "PATH": bin.path + ":/usr/bin:/bin"]
            let service = ClaudeCurrentUsageService(root: root.appendingPathComponent("signin-service-\(name)"),
                nativeHome: home, credentialLoader: FakeLoader(), transport: FakeTransport(), helper: helper)
            let store = ClaudeProfileStore(environment: environment, bridgeURL: bridge, currentUsageService: service,
                quotaRefreshPolicy: ClaudeQuotaRefreshPolicy(root: root.appendingPathComponent("signin-policy-\(name)")))
            store.signInCheckInterval = 0.1
            store.signInCheckTimeout = 2
            store.signInPollInterval = 0.1
            store.signInPollTimeout = 3
            return store
        }
        func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return condition()
        }

        try writeClaude(authStatusScript(#"{"loggedIn":false}"#))
        let (signedOutHelper, signedOutCalls) = try makeHelper("signed-out")
        let signedOutStore = makeStore("signed-out", helper: signedOutHelper)
        guard let signedOutProfile = signedOutStore.profiles.first(where: { $0.isDefault }) else {
            throw Failure(message: "Default sign-in profile missing")
        }
        signedOutStore.refresh(force: true)
        let finished = await waitUntil(10) { !signedOutStore.isRefreshing && signedOutStore.statuses[signedOutProfile.id]?.busy == false }
        try check(finished, "The signed-out refresh completes")
        try check(signedOutStore.connectionState(signedOutProfile) == .needsSignIn,
                  "A live {\"loggedIn\":false} answer puts the profile in needsSignIn")

        // The same store now sees a completed sign-in. The poll must run Connect.
        try writeClaude(authStatusScript(#"{"loggedIn":true}"#))
        signedOutStore.beginSignInPoll(id: signedOutProfile.id)
        let connected = await waitUntil(5) {
            (try? String(contentsOf: signedOutCalls, encoding: .utf8))?.contains("authorize") == true
        }
        try check(connected, "The sign-in poll runs the Connect authorization")
        let settled = await waitUntil(5) { !signedOutStore.isRefreshing && !signedOutStore.isAuthorizingCredential }
        try check(settled && signedOutStore.connectionState(signedOutProfile) == .needsApproval,
                  "A signed-in account whose read still fails keeps the Connect path")

        // Garbage output is unknown, not a sign-out.
        try writeClaude(authStatusScript("not-json"))
        let (garbageHelper, _) = try makeHelper("garbage")
        let garbageStore = makeStore("garbage", helper: garbageHelper)
        guard let garbageProfile = garbageStore.profiles.first(where: { $0.isDefault }) else {
            throw Failure(message: "Default garbage profile missing")
        }
        garbageStore.refresh(force: true)
        let garbageFinished = await waitUntil(10) { !garbageStore.isRefreshing && garbageStore.statuses[garbageProfile.id]?.busy == false }
        try check(garbageFinished && garbageStore.connectionState(garbageProfile) == .needsApproval,
                  "Garbage auth output is unknown and keeps needsApproval")

        // A hung CLI is bounded by the 6-second check timeout.
        try writeClaude("""
        #!/bin/sh
        if [ "$1" = "-p" ]; then
          printf '%s' '{"usage":{},"is_error":false,"num_turns":0}'; exit 0
        fi
        /bin/sleep 5
        """)
        let (timeoutHelper, _) = try makeHelper("timeout")
        let timeoutStore = makeStore("timeout", helper: timeoutHelper)
        timeoutStore.signInCheckTimeout = 0.2
        guard let timeoutProfile = timeoutStore.profiles.first(where: { $0.isDefault }) else {
            throw Failure(message: "Default timeout profile missing")
        }
        let started = Date()
        timeoutStore.refresh(force: true)
        let timeoutFinished = await waitUntil(10) { !timeoutStore.isRefreshing && timeoutStore.statuses[timeoutProfile.id]?.busy == false }
        try check(timeoutFinished && Date().timeIntervalSince(started) < 3
            && timeoutStore.connectionState(timeoutProfile) == .needsApproval,
                  "A hung auth status check times out as unknown and keeps needsApproval")
        print("PASS: Claude sign-in recovery (live auth status, sign-in poll, Connect, unknown answers)")
    }
}
