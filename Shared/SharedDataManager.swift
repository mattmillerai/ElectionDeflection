import Foundation
import os.log

/// Centralized read/write access to the App Group shared storage.
/// Used by both the main app and the MessageFilter extension.
/// All storage is local — no networking is performed.
///
/// NOTE: ILMessageFilterExtension has an extremely restrictive sandbox that blocks
/// ALL write operations (UserDefaults, file I/O, Keychain, Darwin notifications).
/// Properties written by the extension (e.g. textsBlockedCount) will only persist
/// in-memory for the extension's process lifetime. Only the main app can persist data.
final class SharedDataManager {

    static let shared = SharedDataManager()

    private let defaults: UserDefaults?
    private let fileManager: FileManager
    private let queue = DispatchQueue(label: "com.millermedia.electiondeflection.sharedDataManager", qos: .utility)
    private let logger = Logger(subsystem: "com.millermedia.ElectionDeflection", category: "SharedDataManager")

    init(defaults: UserDefaults? = UserDefaults(suiteName: SharedConstants.appGroupIdentifier),
         fileManager: FileManager = .default) {
        self.defaults = defaults
        self.fileManager = fileManager
        applyFileProtection()
    }

    // MARK: - File Protection

    /// Ensures the shared container directory uses CompleteUntilFirstUserAuthentication protection.
    /// This encrypts data at rest while remaining accessible after first unlock (required for
    /// the extension to read filter settings when messages arrive on a locked device).
    private func applyFileProtection() {
        guard let containerURL = sharedContainerURL else { return }
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: containerURL.path
            )
        } catch {
            logger.error("Failed to apply file protection to shared container: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Container URL

    var sharedContainerURL: URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: SharedConstants.appGroupIdentifier)
    }

    // MARK: - Onboarding State
    // NOTE: Setter writes are blocked by the ILMessageFilterExtension sandbox.
    // This property can only be written from the main app.

    var hasCompletedOnboarding: Bool {
        get { defaults?.bool(forKey: SharedConstants.hasCompletedOnboardingKey) ?? SharedConstants.defaultHasCompletedOnboarding }
        set { defaults?.set(newValue, forKey: SharedConstants.hasCompletedOnboardingKey) }
    }

    // MARK: - Filter Enabled

    var isFilterEnabled: Bool {
        get { defaults?.object(forKey: SharedConstants.filterEnabledKey) as? Bool ?? SharedConstants.defaultFilterEnabled }
        set { defaults?.set(newValue, forKey: SharedConstants.filterEnabledKey) }
    }

    // MARK: - Pro Tier Status

    /// Whether Pro is active right now. Reads evaluate the stored entitlement snapshot against the
    /// current date, so a lapsed subscription turns off paid filters in the extension even if the
    /// main app has not run since it expired. Evaluation is read-only (the extension cannot write).
    /// The setter only writes the cached boolean; the app records the full snapshot with
    /// `recordProEntitlement(_:)`.
    var isProTier: Bool {
        get {
            guard defaults != nil else { return SharedConstants.defaultProTierStatus }
            return ProEntitlementPolicy.isEntitled(proEntitlementSnapshot)
        }
        set { defaults?.set(newValue, forKey: SharedConstants.proTierStatusKey) }
    }

    /// The persisted entitlement snapshot (product ID, expiration, cached boolean).
    var proEntitlementSnapshot: ProEntitlementSnapshot {
        ProEntitlementSnapshot(
            productID: defaults?.string(forKey: SharedConstants.proProductIDKey),
            expirationDate: defaults?.object(forKey: SharedConstants.proExpirationDateKey) as? Date,
            cachedFlag: defaults?.bool(forKey: SharedConstants.proTierStatusKey) ?? SharedConstants.defaultProTierStatus
        )
    }

    /// True when the user held an annual subscription that has ended.
    var isLapsedSubscriber: Bool {
        ProEntitlementPolicy.isLapsedSubscription(proEntitlementSnapshot)
    }

    /// Main app only. Persists the full snapshot (nil values remove the key).
    func recordProEntitlement(_ snapshot: ProEntitlementSnapshot) {
        defaults?.set(snapshot.cachedFlag, forKey: SharedConstants.proTierStatusKey)
        if let productID = snapshot.productID {
            defaults?.set(productID, forKey: SharedConstants.proProductIDKey)
        } else {
            defaults?.removeObject(forKey: SharedConstants.proProductIDKey)
        }
        if let expiration = snapshot.expirationDate {
            defaults?.set(expiration, forKey: SharedConstants.proExpirationDateKey)
        } else {
            defaults?.removeObject(forKey: SharedConstants.proExpirationDateKey)
        }
    }

    /// Removes the snapshot keys (leaves the legacy boolean alone). Mainly for tests.
    func clearProEntitlementSnapshot() {
        defaults?.removeObject(forKey: SharedConstants.proProductIDKey)
        defaults?.removeObject(forKey: SharedConstants.proExpirationDateKey)
    }

    // MARK: - ML Model Enabled

    var isMLModelEnabled: Bool {
        get { defaults?.object(forKey: SharedConstants.mlModelEnabledKey) as? Bool ?? SharedConstants.defaultMLModelEnabled }
        set { defaults?.set(newValue, forKey: SharedConstants.mlModelEnabledKey) }
    }

    // MARK: - Texts Blocked Count
    // NOTE: The extension calls incrementTextsBlockedCount() but the write is blocked
    // by the ILMessageFilterExtension sandbox. This counter can only be updated from
    // the main app. See extension-sandbox.md in project memory for details.

    var textsBlockedCount: Int {
        get { defaults?.integer(forKey: SharedConstants.textsBlockedCountKey) ?? SharedConstants.defaultTextsBlockedCount }
        set { defaults?.set(newValue, forKey: SharedConstants.textsBlockedCountKey) }
    }

    // NOTE: Uses queue.sync intentionally to ensure the count is updated atomically
    // before returning. In the extension, the write is silently blocked by the sandbox
    // anyway, so the sync overhead is negligible.
    func incrementTextsBlockedCount() {
        queue.sync {
            let current = defaults?.integer(forKey: SharedConstants.textsBlockedCountKey) ?? 0
            defaults?.set(current + 1, forKey: SharedConstants.textsBlockedCountKey)
        }
    }

    // MARK: - Filter Method

    var filterMethod: String {
        get { defaults?.string(forKey: SharedConstants.filterMethodKey) ?? SharedConstants.defaultFilterMethod }
        set { defaults?.set(newValue, forKey: SharedConstants.filterMethodKey) }
    }

    // MARK: - V1 Purchaser

    var isV1Purchaser: Bool {
        get { defaults?.bool(forKey: SharedConstants.v1PurchaserKey) ?? SharedConstants.defaultIsV1Purchaser }
        set { defaults?.set(newValue, forKey: SharedConstants.v1PurchaserKey) }
    }

    // MARK: - Onboarding Completed Date (main app only)

    var onboardingCompletedDate: Date? {
        get { defaults?.object(forKey: SharedConstants.onboardingCompletedDateKey) as? Date }
        set { defaults?.set(newValue, forKey: SharedConstants.onboardingCompletedDateKey) }
    }

    // MARK: - Upgrade Prompt Seen (main app only)

    var hasSeenUpgradePrompt: Bool {
        get { defaults?.bool(forKey: SharedConstants.hasSeenUpgradePromptKey) ?? false }
        set { defaults?.set(newValue, forKey: SharedConstants.hasSeenUpgradePromptKey) }
    }

    // MARK: - Switch-to-lifetime card dismissal (main app only)

    /// Expiration of the subscription period for which the card was dismissed.
    var lifetimeOfferDismissedPeriodEnd: Date? {
        get { defaults?.object(forKey: SharedConstants.lifetimeOfferDismissedPeriodKey) as? Date }
        set {
            if let newValue { defaults?.set(newValue, forKey: SharedConstants.lifetimeOfferDismissedPeriodKey) }
            else { defaults?.removeObject(forKey: SharedConstants.lifetimeOfferDismissedPeriodKey) }
        }
    }

    // MARK: - V2 Welcome Seen (main app only)

    var hasSeenV2Welcome: Bool {
        get { defaults?.bool(forKey: SharedConstants.hasSeenV2WelcomeKey) ?? false }
        set { defaults?.set(newValue, forKey: SharedConstants.hasSeenV2WelcomeKey) }
    }

    // MARK: - Keyword List

    var keywordList: [String] {
        get { defaults?.stringArray(forKey: SharedConstants.keywordListKey) ?? [] }
        set { defaults?.set(newValue, forKey: SharedConstants.keywordListKey) }
    }

    // MARK: - Whitelist Contexts

    var whitelistContexts: [String: [String]] {
        get { defaults?.dictionary(forKey: SharedConstants.whitelistContextsKey) as? [String: [String]] ?? [:] }
        set { defaults?.set(newValue, forKey: SharedConstants.whitelistContextsKey) }
    }

    // MARK: - Combined Terms

    var combinedTerms: [[String]] {
        get { (defaults?.array(forKey: SharedConstants.combinedTermsKey) as? [[String]]) ?? [] }
        set { defaults?.set(newValue, forKey: SharedConstants.combinedTermsKey) }
    }

    // MARK: - User Filter Rules (Pro custom filters, issue #5)
    // Written only from the main app; the extension and FilterAuditClassifier only read.
    // Missing or undecodable data reads as [] rather than throwing.

    var userFilterRules: [UserFilterRule] {
        get { UserFilterRuleCodec.decode(defaults?.data(forKey: SharedConstants.userFilterRulesKey)) }
        set { defaults?.set(UserFilterRuleCodec.encode(newValue), forKey: SharedConstants.userFilterRulesKey) }
    }

    // MARK: - Prefer Keyword Filtering (Pro users may opt out of AI)

    var preferKeywordFiltering: Bool {
        get { defaults?.object(forKey: SharedConstants.preferKeywordFilteringKey) as? Bool ?? SharedConstants.defaultPreferKeywordFiltering }
        set { defaults?.set(newValue, forKey: SharedConstants.preferKeywordFilteringKey) }
    }

    // MARK: - Filter Data Fingerprint

    /// DefaultFilterData.fingerprint as of the last successful seed. Compared against
    /// the current DefaultFilterData.fingerprint to detect when the bundled defaults
    /// (e.g. a new keyword) have changed since and the stored copy is stale.
    var filterDataFingerprint: String? {
        get { defaults?.string(forKey: SharedConstants.filterDataFingerprintKey) }
        set { defaults?.set(newValue, forKey: SharedConstants.filterDataFingerprintKey) }
    }

    // MARK: - Seed / Refresh Default Filter Data

    /// Seeds shared filter data from DefaultFilterData on first access, and reseeds it
    /// whenever the bundled defaults have changed since the last seed (fingerprint
    /// mismatch) — e.g. when a filter-data update ships a new keyword like "stop=end"
    /// (issue #3). Without this, a user who first ran the app before such an update
    /// would keep their original seeded copy forever.
    func seedDefaultFilterDataIfNeeded() {
        guard keywordList.isEmpty || filterDataFingerprint != DefaultFilterData.fingerprint else { return }
        keywordList = DefaultFilterData.keywords
        whitelistContexts = DefaultFilterData.whitelistContexts
        combinedTerms = DefaultFilterData.combinedTerms
        filterDataFingerprint = DefaultFilterData.fingerprint
    }

    /// The filter data callers should actually use: the stored copy when it's present
    /// and current (fingerprint matches), otherwise the bundled DefaultFilterData.
    ///
    /// This exists because seedDefaultFilterDataIfNeeded()'s writes are silently blocked
    /// by the ILMessageFilterExtension sandbox (see the NOTE at the top of this file) — the
    /// extension and FilterAuditClassifier can call seed, but if it can't actually write
    /// (extension) or hasn't run yet (app not opened since a data update), the stored
    /// copy may be empty or stale. Falling back here, not just when a list is empty,
    /// is what fixes issue #3.
    func effectiveFilterData() -> (keywords: [String], whitelistContexts: [String: [String]], combinedTerms: [[String]]) {
        guard !keywordList.isEmpty, filterDataFingerprint == DefaultFilterData.fingerprint else {
            return (DefaultFilterData.keywords, DefaultFilterData.whitelistContexts, DefaultFilterData.combinedTerms)
        }
        return (keywordList, whitelistContexts, combinedTerms)
    }
}
