import SwiftUI

struct MainAppView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var storeService = StoreKitService.shared
    @State private var showingProUpgrade = false
    @State private var showingSettings = false
    @State private var isMLAvailable = true
    @State private var showingTextSubmission = false

    var body: some View {
        ZStack {
            (storeService.isProTier ? Color.proNavy : Color.brandNavy)
                .edgesIgnoringSafeArea(.all)

            GeometryReader { proxy in
                // One column on compact width or narrow windows; two columns on
                // wide regular-width windows (Duo inner display).
                let mode = AdaptiveLayout.mode(
                    horizontalSizeClass: horizontalSizeClass,
                    availableWidth: proxy.size.width
                )
                let columnMaxWidth = AdaptiveLayout.columnMaxWidth(for: mode)

                ScrollView {
                    VStack(spacing: 24) {
                        settingsHeader

                        // Identity-preserving: do not turn into if/else around stateful views.
                        AdaptiveStack(mode: mode, spacing: 24, alignment: .center) {
                            identityColumn
                                .readableWidth(columnMaxWidth)
                            statusColumn
                                .readableWidth(columnMaxWidth)
                        }

                        Spacer()

                        footer
                    }
                    // Fill the screen so the footer stays at the bottom when content
                    // is short; scroll when it is taller (landscape, large text).
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
            }
        }
        .fullScreenCover(isPresented: $showingProUpgrade) {
            ProUpgradeView()
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showingTextSubmission) {
            TextSubmissionView()
                .modifier(OpaqueSheetBackground(isProTier: storeService.isProTier))
        }
        .onAppear {
            refreshData()
            validateMLModel()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                // Re-verify entitlement on foreground so an expired/renewed subscription is
                // reflected without a relaunch (the extension reads the stored expiration).
                Task { await storeService.checkEntitlements() }
                refreshData()
                validateMLModel()
                ReviewRequestManager.shared.recordLaunch()
                evaluateReviewRequest()
            } else if newPhase == .inactive {
                ReviewRequestManager.shared.recordResignActive()
            }
        }
        // Pro status can change mid-session (purchase / restore) without a
        // foreground transition. Recompute ML availability so the degradation
        // banner doesn't linger right after upgrade.
        .onChange(of: storeService.isProTier) { _ in
            validateMLModel()
        }
    }


    private func refreshData() {
        SharedDataManager.shared.seedDefaultFilterDataIfNeeded()
        isMLAvailable = SharedDataManager.shared.isMLModelEnabled
        evaluateUpgradePrompt()
    }

    private func evaluateReviewRequest() {
        // Small delay to let the UI settle before showing system alert
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            guard !showingProUpgrade, !showingSettings, !showingTextSubmission else { return }
            _ = ReviewRequestManager.shared.requestReviewIfEligible()
        }
    }

    private func evaluateUpgradePrompt() {
        let manager = SharedDataManager.shared
        guard !storeService.isProTier,
              !manager.hasSeenUpgradePrompt,
              let completedDate = manager.onboardingCompletedDate else { return }
        let daysSinceOnboarding = Calendar.current.dateComponents([.day], from: completedDate, to: Date()).day ?? 0
        if daysSinceOnboarding >= SharedConstants.upgradePromptDelayDays {
            manager.hasSeenUpgradePrompt = true
            UpgradeNotificationManager.cancelPendingNotification()
            showingProUpgrade = true
        }
    }

    /// Validates ML model availability off the main thread, then updates UI state.
    /// Uses MLModelValidator.validateAndSync() which gates ML on Pro tier.
    private func validateMLModel() {
        Task {
            await Task.detached(priority: .userInitiated) {
                MLModelValidator.validateAndSync()
            }.value

            isMLAvailable = SharedDataManager.shared.isMLModelEnabled
        }
    }
}

// MARK: - Sections

private extension MainAppView {
    var settingsHeader: some View {
        // Settings gear icon
        HStack {
            Spacer()
            Button { showingSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    var identityColumn: some View {
        VStack(spacing: 24) {
            // App icon
            Image(storeService.isProTier ? "app_icon_no_background_pro" : "app_icon_no_background")
                .resizable()
                .scaledToFit()
                .frame(width: 120, height: 120)
                .accessibilityLabel("ElectionDeflection app icon")

            // Title
            Text("ElectionDeflection")
                .font(.largeTitle)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .accessibilityAddTraits(.isHeader)

            // Education card
            Text("Political texts are moved to the **Spam** folder in Messages. Open Messages and look for the Spam folder to review them.")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .padding(20)
                .background(Color.white.opacity(0.1))
                .cornerRadius(16)
                .padding(.horizontal, 20)
                .accessibilityLabel("Political texts are moved to the Spam folder in Messages.")
        }
    }

    var statusColumn: some View {
        VStack(spacing: 24) {
            // ML degradation notice (only for Pro tier users who paid for AI filtering)
            if storeService.isProTier && !isMLAvailable {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.yellow)
                    Text("ML filtering temporarily unavailable — using keyword filtering")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .background(Color.white.opacity(0.1))
                .cornerRadius(12)
                .padding(.horizontal, 20)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("ML filtering temporarily unavailable. Using keyword filtering.")
            }

            // Pro status or Upgrade card
            if storeService.isProTier {
                HStack {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(.brandGold)
                    Text(storeService.subscriptionStatus.displayLabel)
                        .font(.headline)
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(20)
                .background(Color.white.opacity(0.15))
                .cornerRadius(16)
                .padding(.horizontal, 20)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Pro tier active. \(storeService.subscriptionStatus.displayLabel)")

                SwitchToLifetimeCard(placement: .home, storeService: storeService)
            } else if storeService.isLapsedSubscriber {
                Button {
                    showingProUpgrade = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.title2)
                            .foregroundColor(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Your subscription ended")
                                .font(.headline)
                                .foregroundColor(.white)
                            Text("Renew to keep advanced filtering.")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.8))
                        }
                        Spacer()
                        Text("Renew")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                        Image(systemName: "chevron.right")
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .padding(20)
                    .background(
                        LinearGradient(
                            gradient: Gradient(colors: [Color.orange, Color.red]),
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .cornerRadius(16)
                    .shadow(color: Color.black.opacity(0.2), radius: 5, x: 0, y: 5)
                }
                .padding(.horizontal, 20)
                .accessibilityLabel("Your subscription ended. Renew to keep advanced filtering.")
                .accessibilityHint("Opens the Pro upgrade screen")
            } else {
                Button {
                    showingProUpgrade = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "brain.head.profile.fill")
                            .font(.title2)
                            .foregroundColor(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Upgrade to Pro")
                                .font(.headline)
                                .foregroundColor(.white)
                            Text("AI catches texts that keywords miss")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.8))
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .padding(20)
                    .background(
                        LinearGradient(
                            gradient: Gradient(colors: [Color.orange, Color.red]),
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .cornerRadius(16)
                    .shadow(color: Color.black.opacity(0.2), radius: 5, x: 0, y: 5)
                }
                .padding(.horizontal, 20)
                .accessibilityLabel("Upgrade to Pro. AI catches texts that keywords miss.")
            }
        }
    }

    var footer: some View {
        VStack(spacing: 24) {
            // Contribute link
            Button {
                showingTextSubmission = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "envelope.badge.person.crop")
                        .font(.footnote)
                    Text("Help Improve Filtering")
                        .font(.footnote)
                }
                .foregroundColor(.white.opacity(0.5))
            }
            .padding(.bottom, 8)
            .accessibilityLabel("Help improve filtering by contributing a text")

            // Privacy message
            Text("Zero data collection — all filtering happens on your device")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.bottom, 40)
        }
    }
}


/// Switch-to-lifetime offer for individual annual subscribers, and the follow-up warning after
/// they buy lifetime while the annual is still set to renew. Each placement renders only the
/// decisions that belong there: home gets the prominent card (auto-renew already off) and the
/// reminder; Settings gets the quieter card (auto-renew on or unknown), inside its section chrome.
struct SwitchToLifetimeCard: View {
    let placement: SwitchToLifetimeOffer.Placement
    @ObservedObject var storeService: StoreKitService
    @State private var showManageSubscription = false
    @State private var isPurchasing = false
    @State private var errorMessage: String?

    static let oneUserNote = "Lifetime is for one person. It is not part of Family Sharing or the Family plan."

    var body: some View {
        let decision = storeService.lifetimeOfferDecision
        Group {
            if decision.placement == placement {
                switch decision {
                case .hidden:
                    EmptyView()
                case .offer(let periodEnd, let renewal):
                    if let lifetime = storeService.lifetimeProduct {
                        if renewal == .autoRenewOff {
                            prominentOfferCard(periodEnd: periodEnd, price: lifetime.displayPrice)
                        } else {
                            settingsOfferContent(periodEnd: periodEnd, renewal: renewal, price: lifetime.displayPrice)
                        }
                    }
                case .cancelReminder:
                    reminderCard
                }
            }
        }
        .manageSubscriptionsSheet(isPresented: $showManageSubscription)
    }

    /// Auto-renew is already off, so there is no double-charge risk to warn about.
    private func prominentOfferCard(periodEnd: Date, price: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            titleRow("Keep Pro with Lifetime", font: .headline, periodEnd: periodEnd)
            Text("Your annual plan ends on \(periodEnd.formatted(date: .long, time: .omitted)) and will not renew. Pay \(price) once to keep Pro for good.")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            Text(Self.oneUserNote)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
            errorText
            buyButton(price: price)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.1))
        .cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.brandGold.opacity(0.6), lineWidth: 1.5))
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }

    /// Row content for `SettingsView.settingsSection`, which supplies the background and margins.
    private func settingsOfferContent(periodEnd: Date, renewal: SwitchToLifetimeOffer.Renewal,
                                      price: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            titleRow("Switch to Lifetime", font: .body, periodEnd: periodEnd)
            Text("Pay \(price) once instead of renewing your annual plan. \(Self.oneUserNote)")
                .font(.caption)
                .foregroundColor(.white.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            // Unknown renewal: the user may already have cancelled, so the warning is conditional.
            warningText(renewal == .autoRenewOn
                ? "Buying Lifetime does not cancel your annual subscription. You must cancel it yourself, or you will be charged for both."
                : "Buying Lifetime does not cancel your annual subscription. If it is still set to renew, cancel it yourself, or you will be charged for both.",
                font: .caption.weight(.semibold))
            errorText
            HStack(spacing: 12) {
                buyButton(price: price)
                Button("Manage Subscription") { showManageSubscription = true }
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.8))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var reminderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("One more step: cancel your annual plan")
                .font(.headline)
                .foregroundColor(.white)
            warningText("You now have Lifetime, but your annual subscription is still set to renew. Apple does not cancel it for you. Cancel it now, or you will be charged for both.",
                        font: .subheadline.weight(.semibold))
            Button {
                showManageSubscription = true
            } label: {
                Text("Cancel Annual Subscription")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.orange)
                    .cornerRadius(8)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.1))
        .cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange, lineWidth: 2))
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }

    private func titleRow(_ title: String, font: Font, periodEnd: Date) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "infinity")
                .foregroundColor(.brandGold)
            Text(title)
                .font(font)
                .foregroundColor(.white)
            Spacer()
            Button {
                storeService.dismissLifetimeOffer(periodEnd: periodEnd)
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.white.opacity(0.7))
                    .padding(8)
            }
            .accessibilityLabel("Dismiss")
        }
    }

    private func buyButton(price: String) -> some View {
        Button {
            Task { await buy() }
        } label: {
            Text("Get Lifetime for \(price)")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.brandGold.opacity(0.35))
                .cornerRadius(8)
        }
        .disabled(isPurchasing)
    }

    @ViewBuilder
    private var errorText: some View {
        if let errorMessage {
            Text(errorMessage)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.8))
        }
    }

    private func warningText(_ text: String, font: Font) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(text)
                .font(font)
                .foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func buy() async {
        isPurchasing = true
        errorMessage = nil
        let outcome = await storeService.purchase(productID: SharedConstants.proLifetimeProductID)
        isPurchasing = false
        switch outcome {
        case .success, .cancelled: break // success: the reminder shows only if the annual still renews
        case .pending: errorMessage = StoreKitService.pendingMessage
        case .networkError: errorMessage = StoreKitService.networkErrorMessage
        case .unverified: errorMessage = StoreKitService.unverifiedMessage
        case .alreadyOwned: errorMessage = StoreKitService.alreadyOwnedMessage
        case .failed: errorMessage = StoreKitService.purchaseFailedMessage
        }
    }
}
