import Foundation

/// A purchase transaction reduced to the fields entitlement logic needs, so the policy
/// stays Foundation-only (no StoreKit) and unit-testable on Linux.
struct EntitlementCandidate: Equatable {
    let productID: String
    /// nil for non-consumables (lifetime).
    let expirationDate: Date?
    let isRevoked: Bool
    /// True when the transaction reached this user through Family Sharing
    /// (StoreKit `Transaction.ownershipType == .familyShared`), false when they purchased it.
    let isFamilyShared: Bool

    init(productID: String, expirationDate: Date?, isRevoked: Bool = false, isFamilyShared: Bool = false) {
        self.productID = productID
        self.expirationDate = expirationDate
        self.isRevoked = isRevoked
        self.isFamilyShared = isFamilyShared
    }
}

/// Which product IDs grant Pro, and which transaction wins when several are present.
enum ProEntitlementPolicy {
    /// Every product that unlocks Pro (and therefore Custom Filters). A Family annual
    /// purchase received through Family Sharing arrives as a transaction for the same
    /// product ID, so it is covered here too.
    static let proProductIDs: Set<String> = [
        SharedConstants.proAnnualProductID,
        SharedConstants.proFamilyAnnualProductID,
        SharedConstants.proLifetimeProductID,
        SharedConstants.proFamilyLifetimeProductID,
        SharedConstants.proFamilyUpgradeProductID
    ]

    /// Products that put the user on a family plan (Family annual, Family Lifetime, and the
    /// Family Upgrade for Lifetime owners).
    static func isFamilyProduct(_ productID: String) -> Bool {
        productID == SharedConstants.proFamilyAnnualProductID
            || productID == SharedConstants.proFamilyLifetimeProductID
            || productID == SharedConstants.proFamilyUpgradeProductID
    }

    /// Non-consumable products that never expire (Lifetime, Family Lifetime, Family Upgrade).
    static func isLifetimeProduct(_ productID: String?) -> Bool {
        productID == SharedConstants.proLifetimeProductID
            || productID == SharedConstants.proFamilyLifetimeProductID
            || productID == SharedConstants.proFamilyUpgradeProductID
    }

    /// Lifetime-type products that grant the family plan ("Pro — Family Lifetime").
    static func isFamilyLifetimeProduct(_ productID: String?) -> Bool {
        productID == SharedConstants.proFamilyLifetimeProductID
            || productID == SharedConstants.proFamilyUpgradeProductID
    }

    /// Relative strength of a product: Family Lifetime > Family Upgrade (Lifetime + sharing) >
    /// Lifetime > Family annual > individual annual. Family and individual annual share a
    /// subscription group where Family is the higher service level, so Family outranks
    /// individual regardless of expiration date.
    static func level(of productID: String) -> Int {
        switch productID {
        case SharedConstants.proFamilyLifetimeProductID: return 5
        case SharedConstants.proFamilyUpgradeProductID: return 4
        case SharedConstants.proLifetimeProductID: return 3
        case SharedConstants.proFamilyAnnualProductID: return 2
        case SharedConstants.proAnnualProductID: return 1
        default: return 0
        }
    }

    /// Whether a Family Upgrade transaction unlocks Pro on its own merits. Received through
    /// Family Sharing it always does; bought by this user it only does alongside a non-revoked
    /// Lifetime transaction (it is an add-on that shares the Lifetime, not a standalone plan).
    static func isFamilyUpgradeEffective(_ upgrade: EntitlementCandidate,
                                         among candidates: [EntitlementCandidate]) -> Bool {
        guard upgrade.productID == SharedConstants.proFamilyUpgradeProductID, !upgrade.isRevoked else { return false }
        if upgrade.isFamilyShared { return true }
        return candidates.contains { $0.productID == SharedConstants.proLifetimeProductID && !$0.isRevoked }
    }

    /// Picks the best active entitlement: a non-revoked, non-expiring (lifetime-type) purchase
    /// always beats subscriptions, with the family lifetime products beating plain Lifetime so
    /// the family status is shown; otherwise the non-revoked, unexpired subscription with the
    /// highest level (Family over individual, as can briefly be reported both after an in-group
    /// upgrade), with the latest expiration breaking ties. A purchased Family Upgrade without a
    /// non-revoked Lifetime is ignored. Returns nil when nothing unlocks Pro (expired, revoked,
    /// or unrelated products).
    static func bestEntitlement(from candidates: [EntitlementCandidate],
                                productIDs: Set<String> = proProductIDs,
                                now: Date = Date()) -> EntitlementCandidate? {
        var best: EntitlementCandidate?
        for candidate in candidates where productIDs.contains(candidate.productID) && !candidate.isRevoked {
            if candidate.productID == SharedConstants.proFamilyUpgradeProductID,
               !isFamilyUpgradeEffective(candidate, among: candidates) {
                continue
            }
            if let expiration = candidate.expirationDate, expiration <= now { continue }
            guard let current = best else {
                best = candidate
                continue
            }
            let (newLevel, curLevel) = (level(of: candidate.productID), level(of: current.productID))
            switch (current.expirationDate, candidate.expirationDate) {
            case (nil, nil):
                // Both never expire: the higher level wins, the first seen keeps a tie.
                if newLevel > curLevel { best = candidate }
            case (nil, _?):
                continue
            case (_?, nil):
                best = candidate
            case let (currentExpiration?, expiration?):
                if curLevel > newLevel { continue }
                if curLevel == newLevel && currentExpiration >= expiration { continue }
                best = candidate
            }
        }
        return best
    }
}

/// Whether a given product may be purchased right now, given what the user already holds.
enum PurchaseEligibility: Equatable {
    /// Nothing blocks the purchase (free user, or a different non-subscription product).
    case allowed
    /// An in-group move to a higher service level (individual annual -> Family annual).
    /// StoreKit applies it immediately and Apple prorates the remaining time.
    case upgrade
    /// The user already holds exactly this product.
    case currentPlan
    case blocked(Reason)

    enum Reason: Equatable {
        /// Lifetime already unlocks everything; nothing else is worth buying (except the
        /// Family Upgrade, for the Lifetime purchaser).
        case lifetimeOwned
        /// The Family Upgrade is only sold to users who purchased Lifetime.
        case requiresLifetime
        /// Family -> individual would be a downgrade; the user must let Family lapse first.
        case downgrade
        case unknownProduct
    }

    /// True when the purchase should go through `product.purchase()`.
    var canPurchase: Bool {
        switch self {
        case .allowed, .upgrade: return true
        case .currentPlan, .blocked: return false
        }
    }
}

extension ProEntitlementPolicy {
    /// Decides whether `targetProductID` can be bought given the user's current best entitlement
    /// (nil = free). An expired or revoked entitlement counts as free.
    ///
    /// Lifetime (and Family Lifetime) from a subscription is ALLOWED: the Pro screen has always
    /// shown the Lifetime card to subscribers, and it is a separate non-subscription product (the
    /// user may then cancel the subscription). The reverse is not offered: a lifetime owner is
    /// blocked from everything except the Family Upgrade, which only a purchased (not shared)
    /// Lifetime may buy. Family Lifetime / Family Upgrade holders are blocked from everything.
    ///
    /// This is about ownership only; whether an offer is shown at all (including the launch flag)
    /// is decided by `shouldOfferFamilyLifetime` / `shouldOfferFamilyUpgrade`.
    static func purchaseEligibility(current: EntitlementCandidate?,
                                    target targetProductID: String,
                                    now: Date = Date()) -> PurchaseEligibility {
        guard proProductIDs.contains(targetProductID) else { return .blocked(.unknownProduct) }
        let isUpgradeTarget = targetProductID == SharedConstants.proFamilyUpgradeProductID
        guard let current, !current.isRevoked, proProductIDs.contains(current.productID) else {
            return isUpgradeTarget ? .blocked(.requiresLifetime) : .allowed
        }
        if let expiration = current.expirationDate, expiration <= now {
            return isUpgradeTarget ? .blocked(.requiresLifetime) : .allowed
        }

        if current.productID == targetProductID { return .currentPlan }
        switch current.productID {
        case SharedConstants.proLifetimeProductID:
            if isUpgradeTarget {
                return current.isFamilyShared ? .blocked(.requiresLifetime) : .allowed
            }
            return .blocked(.lifetimeOwned)
        case SharedConstants.proFamilyLifetimeProductID, SharedConstants.proFamilyUpgradeProductID:
            return .blocked(.lifetimeOwned)
        case SharedConstants.proFamilyAnnualProductID:
            if isUpgradeTarget { return .blocked(.requiresLifetime) }
            return targetProductID == SharedConstants.proAnnualProductID ? .blocked(.downgrade) : .allowed
        default: // individual annual
            if isUpgradeTarget { return .blocked(.requiresLifetime) }
            return targetProductID == SharedConstants.proFamilyAnnualProductID ? .upgrade : .allowed
        }
    }

    /// Whether to show the Family Lifetime purchase option (Settings only, never the home screen
    /// or the Pro upgrade screen). Shown to free users and individual Annual subscribers; to
    /// Family annual subscribers only once auto-renew is known to be off (`familyAnnualWillAutoRenew == false`),
    /// so an active family plan is not offered a second family purchase. Never shown to Lifetime
    /// owners or anyone who already has Family Lifetime / Family Upgrade. `offersEnabled` is the
    /// launch flag; false hides it for everyone.
    static func shouldOfferFamilyLifetime(current: EntitlementCandidate?,
                                          familyAnnualWillAutoRenew: Bool?,
                                          offersEnabled: Bool = SharedConstants.familyLifetimeOffersEnabled,
                                          now: Date = Date()) -> Bool {
        guard offersEnabled else { return false }
        guard purchaseEligibility(current: current, target: SharedConstants.proFamilyLifetimeProductID,
                                  now: now).canPurchase else { return false }
        guard let current, !current.isRevoked else { return true }
        if current.productID == SharedConstants.proFamilyAnnualProductID,
           let expiration = current.expirationDate, expiration > now {
            return familyAnnualWillAutoRenew == false
        }
        return true
    }

    /// Whether to show the "Share Pro with your family" (Family Upgrade) option: only to a user
    /// whose entitlement is a purchased (not family-shared), non-revoked Lifetime and who has no
    /// family entitlement yet. `offersEnabled` is the launch flag; false hides it for everyone.
    static func shouldOfferFamilyUpgrade(current: EntitlementCandidate?,
                                         offersEnabled: Bool = SharedConstants.familyLifetimeOffersEnabled,
                                         now: Date = Date()) -> Bool {
        guard offersEnabled else { return false }
        return purchaseEligibility(current: current, target: SharedConstants.proFamilyUpgradeProductID,
                                   now: now) == .allowed
    }
}

/// What the main app last verified about the user's entitlement, persisted in the App Group so
/// the message filter extension (no StoreKit / Keychain / network) can decide on its own whether
/// a subscription has run out since the app last ran.
struct ProEntitlementSnapshot: Equatable {
    /// Last verified entitled product ID, kept after a lapse so the UI can tell a lapsed
    /// subscriber from a never-subscribed user. nil = never written (legacy or free).
    var productID: String?
    /// nil for lifetime (non-consumable).
    var expirationDate: Date?
    /// The legacy boolean cache (`proTierStatus`).
    ///
    /// The product ID is always the *effective* winner from `bestEntitlement`, so a Family Upgrade
    /// is only ever stored after it was verified to unlock Pro (shared to this user, or purchased
    /// alongside a non-revoked Lifetime). If that Lifetime is later revoked, the next check finds
    /// no entitlement and clears the snapshot (and the Keychain) like any revoked lifetime.
    var cachedFlag: Bool
}

extension ProEntitlementPolicy {
    /// Annual subscriptions (individual and Family): they expire and can lapse.
    static func isSubscriptionProduct(_ productID: String?) -> Bool {
        productID == SharedConstants.proAnnualProductID || productID == SharedConstants.proFamilyAnnualProductID
    }

    /// Read-only evaluation of a persisted snapshot. Foundation-only so the extension can call it.
    /// - Lifetime, Family Lifetime and Family Upgrade are always entitled, even if an expiration
    ///   date is somehow present (an upgrade is only stored when it was effective; see the type).
    /// - Annual (individual or Family): entitled iff `expirationDate > now`; a missing expiration is NOT entitled
    ///   (never invent lifetime).
    /// - No product ID (legacy boolean-only user who has not opened the app since the update):
    ///   fall back to the cached boolean. This is a one-shot migration: the next entitlement check
    ///   in the app writes a full snapshot, after which the boolean is no longer consulted.
    /// - Unknown product ID: not entitled.
    static func isEntitled(_ snapshot: ProEntitlementSnapshot, now: Date = Date()) -> Bool {
        guard let productID = snapshot.productID else { return snapshot.cachedFlag }
        if isLifetimeProduct(productID) { return true }
        guard isSubscriptionProduct(productID), let expiration = snapshot.expirationDate else {
            return false
        }
        return expiration > now
    }

    /// True when the snapshot is an annual subscription that is no longer entitled. Lifetime,
    /// legacy and never-subscribed snapshots are never "lapsed".
    static func isLapsedSubscription(_ snapshot: ProEntitlementSnapshot, now: Date = Date()) -> Bool {
        guard isSubscriptionProduct(snapshot.productID) else { return false }
        return !isEntitled(snapshot, now: now)
    }

    /// Snapshot to persist after a verified entitlement check.
    /// - entitled: the winning product and expiration.
    /// - not entitled, previously a subscriber: keep the product ID with an expiration no later
    ///   than `now` (a refund/revocation can leave the old date in the future), marking the lapse.
    /// - not entitled otherwise (never subscribed, or lifetime / Family Lifetime / Family Upgrade
    ///   revoked or no longer effective): empty snapshot.
    /// `entitlement` must be the winner from `bestEntitlement` (never a raw transaction): a
    /// purchased Family Upgrade without its Lifetime is not an entitlement and is not stored.
    static func snapshotAfterCheck(entitlement: EntitlementCandidate?,
                                   previous: ProEntitlementSnapshot,
                                   now: Date = Date()) -> ProEntitlementSnapshot {
        if let entitlement {
            return ProEntitlementSnapshot(productID: entitlement.productID,
                                          expirationDate: entitlement.expirationDate,
                                          cachedFlag: true)
        }
        if isSubscriptionProduct(previous.productID) {
            let expiration = min(previous.expirationDate ?? now, now)
            return ProEntitlementSnapshot(productID: previous.productID, expirationDate: expiration, cachedFlag: false)
        }
        return ProEntitlementSnapshot(productID: nil, expirationDate: nil, cachedFlag: false)
    }

    /// Pro state to adopt at launch before StoreKit has answered. A stored snapshot wins over the
    /// Keychain so a stale Keychain `true` cannot resurrect an expired entitlement (or one whose
    /// lifetime was revoked). Without a snapshot (legacy), the Keychain value is used if present,
    /// otherwise the cached boolean.
    static func launchEntitlement(keychainValue: Bool?, snapshot: ProEntitlementSnapshot,
                                  now: Date = Date()) -> Bool {
        if snapshot.productID != nil { return isEntitled(snapshot, now: now) }
        return keychainValue ?? snapshot.cachedFlag
    }
}

// MARK: - Switch-to-lifetime offer

/// Decides whether an individual annual subscriber sees the "switch to lifetime" card (and how
/// prominently), and whether an owner of a lifetime-type product (Lifetime, Family Lifetime, or
/// the Family Upgrade) still needs the "cancel your annual" reminder. Foundation-only.
///
/// Scope of the pre-purchase card: every active individual annual subscriber. Family Annual is
/// excluded on purpose: lifetime is a single-user purchase and is not itself shared through
/// Family Sharing. Family offers live in Settings only.
enum SwitchToLifetimeOffer {
    /// Note shown on the switch-to-lifetime card. Points to Settings for the family option; the
    /// card itself never offers a family purchase.
    static let lifetimeOneUserNote = "Lifetime is for one person and is not shared through Family Sharing. To cover your family, add Share Pro with your family in Settings."

    /// The lifetime-type product that won the entitlement, used to word the cancel reminder.
    enum LifetimePlan: Equatable {
        case lifetime, familyLifetime, familyUpgrade

        init?(productID: String?) {
            switch productID {
            case SharedConstants.proLifetimeProductID?: self = .lifetime
            case SharedConstants.proFamilyLifetimeProductID?: self = .familyLifetime
            case SharedConstants.proFamilyUpgradeProductID?: self = .familyUpgrade
            default: return nil
            }
        }

        /// User-facing plan name as used in the reminder.
        var displayName: String {
            switch self {
            case .lifetime: return "Lifetime"
            case .familyLifetime: return "Family Lifetime"
            case .familyUpgrade: return "Share Pro with your family"
            }
        }
    }

    static let cancelReminderTitle = "One more step: cancel your annual plan"
    static let cancelReminderButtonTitle = "Cancel Annual Subscription"

    static func cancelReminderBody(for plan: LifetimePlan) -> String {
        "You now have \(plan.displayName), but your annual subscription is still set to renew. Apple does not cancel it for you. Cancel it now, or you will be charged for both."
    }

    /// Expirations this close to the dismissed one count as the same renewal period (StoreKit /
    /// snapshot date jitter). A renewal moves the expiration about a year, far beyond this.
    static let samePeriodTolerance: TimeInterval = 86_400

    /// `renewalInfo.willAutoRenew` of the individual annual.
    enum Renewal: Equatable {
        case autoRenewOn, autoRenewOff, unknown

        init(willAutoRenew: Bool?) {
            switch willAutoRenew {
            case true?: self = .autoRenewOn
            case false?: self = .autoRenewOff
            case nil: self = .unknown
            }
        }
    }

    enum Placement: Equatable {
        /// Home screen, under the Pro status card.
        case home
        /// Quieter card in Settings.
        case settings
    }

    enum Decision: Equatable {
        case hidden
        /// Pre-purchase card. `periodEnd` identifies the renewal period for dismissal.
        case offer(periodEnd: Date, renewal: Renewal)
        /// A lifetime-type product (`plan`) is owned but the individual annual is still set to
        /// auto-renew.
        case cancelReminder(plan: LifetimePlan)

        /// Already-cancelled subscribers get the prominent home card; auto-renew on or unknown
        /// get the quieter Settings card. Unknown is never treated as cancelled.
        var placement: Placement? {
            switch self {
            case .hidden: return nil
            case .cancelReminder: return .home
            case .offer(_, let renewal): return renewal == .autoRenewOff ? .home : .settings
            }
        }
    }

    /// - Parameters:
    ///   - productID / expirationDate: StoreKit's verified entitlement, or the App Group snapshot
    ///     when StoreKit is not ready (e.g. launch, extension).
    ///   - annualWillAutoRenew: `renewalInfo.willAutoRenew` of the individual annual; nil = unknown.
    ///     The post-purchase reminder needs a known `true`.
    ///   - dismissedPeriodEnd: expiration stored when the user dismissed the card.
    static func decision(productID: String?,
                         expirationDate: Date?,
                         annualWillAutoRenew: Bool?,
                         dismissedPeriodEnd: Date?,
                         now: Date = Date()) -> Decision {
        let renewal = Renewal(willAutoRenew: annualWillAutoRenew)
        if ProEntitlementPolicy.isLifetimeProduct(productID), let plan = LifetimePlan(productID: productID) {
            return renewal == .autoRenewOn ? .cancelReminder(plan: plan) : .hidden
        }
        guard productID == SharedConstants.proAnnualProductID,
              let end = expirationDate, end > now else { return .hidden }
        if isDismissed(periodEnd: end, dismissedPeriodEnd: dismissedPeriodEnd) { return .hidden }
        return .offer(periodEnd: end, renewal: renewal)
    }

    /// A dismissal covers one renewal period: the stored expiration matches the current one
    /// within `samePeriodTolerance`. After a renewal the expiration moves on and the card can return.
    static func isDismissed(periodEnd: Date, dismissedPeriodEnd: Date?) -> Bool {
        guard let dismissed = dismissedPeriodEnd else { return false }
        return abs(periodEnd.timeIntervalSince(dismissed)) <= samePeriodTolerance
    }
}
