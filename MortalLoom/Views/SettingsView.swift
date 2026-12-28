import SwiftUI
import UserNotifications
import Combine
import StoreKit
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
#if canImport(MessageUI)
import MessageUI
#endif

struct SettingsView: View {
    @Environment(StoreManager.self) private var store
    @State private var appearance = AppearanceManager.shared
    @State private var healthKit = HealthKitService.shared

    @State private var showExporter = false
    @State private var showImporter = false
    @State private var exportDocument: MortalLoomExportDocument? = nil
    @State private var accountGeneration = 0
    @State private var showSyncRecoveryCopies = false
    @State private var syncStatus: DataStore.DocumentSyncStatus?
    @State private var syncStatusRequest = 0
    @State private var exportFilename: String = "MortalLoom.json"
    @State private var isPreparingExport = false
    @State private var exportMessage: String? = nil
    /// UNIX epoch (seconds) of the last successful export. 0 means never.
    /// Surfaces a nag banner when stale.
    @AppStorage("lastExportEpoch") private var lastExportEpoch: Double = 0
    /// Days after which we consider the last export stale and nag the user.
    private let exportStaleAfterDays: Double = 14
    @State private var showResetConfirmation = false
    @State private var showLocalResetNotice = false
    @State private var isResetting = false
    @State private var showPurgeBackupsConfirmation = false
    @State private var importMessage: String? = nil
    @State private var backups: [URL] = []
    @State private var selectedBackup: URL? = nil
    @State private var showRestoreConfirmation = false
    @State private var restoreMessage: String? = nil
    @State private var restoreSuccess = false
    @State private var importSuccess = false

    @State private var countdownSaveFailed = false
    @State private var countdownMode: CountdownMode = .standard
    @State private var levTargetAge: Double = 120
    @State private var levTargetAgeText: String = "120"
    @FocusState private var levAgeFieldFocused: Bool

    @State private var showPaywall = false
    @State private var showCitations = false
    @State private var showingMailComposer = false
    @State private var showRedeemSheet = false

    private static let feedbackEmail = "mortalloom@shadowpuppet.net"

    // Default on — the entire goal-alignment loop depends on a weekly
    // review. Users who want silence can still turn it off here, but we
    // don't start them out silent.
    // Daily nudge is opt-in (off by default) — a daily ping is more intrusive
    // than the weekly review, so we let users reach for it rather than starting
    // them out with one.
    @AppStorage(NotificationService.dailyNudgeEnabledKey)
    private var dailyNudgeEnabled: Bool = false
    @AppStorage(NotificationService.dailyNudgeHourKey)
    private var dailyNudgeHour: Int = 9
    @AppStorage(NotificationService.weeklyReviewEnabledKey)
    private var weeklyReviewEnabled: Bool = true
    @AppStorage(NotificationService.weeklyReviewWeekdayKey)
    private var weeklyReviewWeekday: Int = 1  // Sunday
    @AppStorage(NotificationService.weeklyReviewHourKey)
    private var weeklyReviewHour: Int = 18
    @AppStorage(NotificationService.monthlyRethinkEnabledKey)
    private var monthlyRethinkEnabled: Bool = false
    @AppStorage(NotificationService.monthlyRethinkDayKey)
    private var monthlyRethinkDay: Int = 1
    @AppStorage(NotificationService.monthlyRethinkHourKey)
    private var monthlyRethinkHour: Int = 18
    @AppStorage(NotificationService.defaultCheckInIntervalKey)
    private var defaultCheckInInterval: Int = 7
    @AppStorage(NotificationService.stagnationAlertsEnabledKey)
    private var stagnationAlertsEnabled: Bool = false
    /// nil until first read, which keeps the permission notice hidden.
    @State private var notificationStatus: UNAuthorizationStatus?
    @Environment(\.openURL) private var openURL

    @AppStorage(HabitTab.showAlcoholKey) private var habitsShowAlcohol: Bool = true
    @AppStorage(HabitTab.showNicotineKey) private var habitsShowNicotine: Bool = true
    @AppStorage(HabitTab.showSaunaKey) private var habitsShowSauna: Bool = true

    var body: some View {
        settingsContent
            .background(Color.bg)
            .task { await loadCountdownMode() }
            .task { await refreshNotificationStatus() }
            // Permission can be changed in system settings while we're away.
            .onReceive(NotificationCenter.default.publisher(for: Self.didBecomeActive)) { _ in
                Task { await refreshNotificationStatus() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .notificationAuthorizationDidChange)) { _ in
                Task { await refreshNotificationStatus() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .profileDidChange)) { _ in
                Task { await loadCountdownMode() }
            }
            // An iCloud sync now posts only `.dataDidSync` (#31); observe it too
            // so a countdown-mode change synced from another device still
            // refreshes this screen.
            .onReceive(NotificationCenter.default.publisher(for: .dataDidSync)) { _ in
                Task { await loadCountdownMode() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .cloudIdentityDidReset)) { _ in
                // The Mac Settings window can outlive the main scene and
                // its recovery screen. Drop documents prepared before the switch.
                accountGeneration += 1
                showExporter = false
                exportDocument = nil
                showImporter = false
                showSyncRecoveryCopies = false
                showRestoreConfirmation = false
                showPurgeBackupsConfirmation = false
                showResetConfirmation = false
                selectedBackup = nil
                backups = []
                Task { await refreshBackups() }
            }
            .sheet(isPresented: $showPaywall) { PaywallView() }
            .sheet(isPresented: $showCitations) { CitationsView() }
            #if os(iOS)
            .sheet(isPresented: $showingMailComposer) {
                MailComposer(
                    recipient: Self.feedbackEmail,
                    subject: "MortalLoom Feedback",
                    body: feedbackBody,
                    onDismiss: { showingMailComposer = false }
                )
                .ignoresSafeArea()
            }
            #endif
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
    }

    // MARK: - Layout

    @ViewBuilder
    private var settingsContent: some View {
        #if os(iOS)
        iOSTabbedSettings
        #else
        macOSColumnsSettings
        #endif
    }

    // iOS: tabbed so each group fits one screen without scrolling
    #if os(iOS)
    private var iOSTabbedSettings: some View {
        TabView {
            ScrollView {
                VStack(spacing: 16) {
                    // Setup Guide lives at the top of General so users who
                    // bailed partway through onboarding can finish setup in
                    // one tap rather than hunting through a sub-tab.
                    setupGuideSection
                    proSection
                    appearanceSection
                    countdownSection
                    habitsTrackersSection
                    reflectionCadenceSection
                    notificationsSection
                }
                .padding()
            }
            .tabItem { Label("General", systemImage: "gearshape") }

            ScrollView {
                VStack(spacing: 16) {
                    iCloudSyncSection
                    healthKitSection
                    dataExportSection
                    dataImportSection
                    dataRestoreSection
                    dangerZoneSection
                }
                .padding()
            }
            .tabItem { Label("Data", systemImage: "externaldrive") }

            ScrollView {
                VStack(spacing: 16) {
                    aboutSection
                    supportSection
                }
                .padding()
            }
            // Sub-tab is labelled "About" — the bottom nav already has a
            // "More" tab, and the duplicate label was confusing.
            .tabItem { Label("About", systemImage: "info.circle") }
        }
    }
    #endif

    // macOS: responsive columns via GeometryReader (like CSS media queries)
    // ≥ 860pt → 3 columns  |  ≥ 540pt → 2 columns  |  < 540pt → 1 column
    #if os(macOS)
    private var macOSColumnsSettings: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ScrollView {
                Group {
                    if w >= 860 {
                        HStack(alignment: .top, spacing: 16) {
                            col1.frame(maxWidth: .infinity)
                            col2.frame(maxWidth: .infinity)
                            col3.frame(maxWidth: .infinity)
                        }
                    } else if w >= 540 {
                        HStack(alignment: .top, spacing: 16) {
                            VStack(spacing: 16) { col1; col3 }.frame(maxWidth: .infinity)
                            col2.frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(spacing: 16) { col1; col2; col3 }
                    }
                }
                .padding()
            }
        }
    }

    private var col1: some View {
        VStack(spacing: 16) {
            setupGuideSection
            countdownSection
            habitsTrackersSection
            reflectionCadenceSection
            notificationsSection
        }
    }

    private var col2: some View {
        VStack(spacing: 16) {
            iCloudSyncSection
            dataExportSection
            dataImportSection
            dataRestoreSection
            dangerZoneSection
        }
    }

    private var col3: some View {
        VStack(spacing: 16) {
            appearanceSection
            aboutSection
            supportSection
            proSection
        }
    }
    #endif

    // MARK: - Pro

    @ViewBuilder
    private var proSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "MORTALLOOM PRO")

            if store.isPro {
                HStack(spacing: 12) {
                    Image(systemName: "star.circle.fill")
                        .font(.title2)
                        .foregroundStyle(LinearGradient.proBrand)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pro Unlocked")
                            .font(.subheadline).fontWeight(.semibold)
                            .foregroundColor(.textPrimary)
                        Text("All features are available")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    }
                    Spacer()
                }
            } else {
                Text("Unlock genome analysis, blood marker trend insights, epigenetic age tracking, and eye prescription history.")
                    .font(.caption)
                    .foregroundColor(.textSecondary)

                Button {
                    showPaywall = true
                } label: {
                    HStack {
                        Image(systemName: "star.circle.fill")
                        Text("Unlock Pro")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(10)
                }

                redeemCodeButton
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // Offer code redemption. On iOS/iPadOS/visionOS we present the built-in
    // sheet via the SwiftUI modifier. macOS has no in-app sheet API for this
    // — Apple routes users through the App Store app, so we open that
    // directly via the macappstore:// redeem URL.
    @ViewBuilder
    private var redeemCodeButton: some View {
        #if os(macOS)
        Button {
            if let url = URL(string: "macappstore://apps.apple.com/redeem") {
                NSWorkspace.shared.open(url)
            }
        } label: {
            redeemLabel
        }
        .buttonStyle(.plain)
        #else
        Button {
            showRedeemSheet = true
        } label: {
            redeemLabel
        }
        .buttonStyle(.plain)
        .offerCodeRedemption(isPresented: $showRedeemSheet) { result in
            if case .success = result {
                Task { _ = await store.restorePurchases() }
            }
        }
        #endif
    }

    private var redeemLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: "gift")
            Text("Redeem Code")
                .fontWeight(.medium)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption2)
        }
        .font(.subheadline)
        .foregroundColor(.accentColor)
        .padding(.vertical, 8)
    }

    // MARK: - Appearance

    @ViewBuilder
    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "APPEARANCE")

            Text("Theme")
                .font(.subheadline).fontWeight(.medium)
                .foregroundColor(.textSecondary)

            Picker("Appearance", selection: $appearance.mode) {
                ForEach(AppearanceMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Reflection Cadence

    @ViewBuilder
    private var reflectionCadenceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "REFLECTION CADENCE")

            Text("Local reminders for your daily, weekly, and monthly reflection rituals — nothing leaves your device.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            notificationPermissionNotice

            // Daily nudge
            Toggle("Daily nudge", isOn: $dailyNudgeEnabled)
                .onChange(of: dailyNudgeEnabled) { _, enabled in
                    Task { await NotificationService.shared.setDailyNudgeEnabled(enabled) }
                }
            if dailyNudgeEnabled {
                HStack {
                    Text("Hour")
                        .font(.subheadline)
                    Spacer()
                    Stepper(value: $dailyNudgeHour, in: 0...23) {
                        Text("\(formatHour(dailyNudgeHour))")
                            .monospacedDigit()
                    }
                }
                .onChange(of: dailyNudgeHour) { _, _ in
                    Task { await NotificationService.shared.scheduleDailyNudge() }
                }
            }

            Divider()

            // Weekly review
            Toggle("Weekly review", isOn: $weeklyReviewEnabled)
                .onChange(of: weeklyReviewEnabled) { _, enabled in
                    Task { await NotificationService.shared.setWeeklyReviewEnabled(enabled) }
                }
            if weeklyReviewEnabled {
                HStack {
                    Text("Day")
                        .font(.subheadline)
                    Spacer()
                    Picker("Day", selection: $weeklyReviewWeekday) {
                        Text("Sunday").tag(1)
                        Text("Monday").tag(2)
                        Text("Tuesday").tag(3)
                        Text("Wednesday").tag(4)
                        Text("Thursday").tag(5)
                        Text("Friday").tag(6)
                        Text("Saturday").tag(7)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                HStack {
                    Text("Hour")
                        .font(.subheadline)
                    Spacer()
                    Stepper(value: $weeklyReviewHour, in: 0...23) {
                        Text("\(formatHour(weeklyReviewHour))")
                            .monospacedDigit()
                    }
                }
                .onChange(of: weeklyReviewWeekday) { _, _ in
                    Task { await NotificationService.shared.scheduleWeeklyReviewReminder() }
                }
                .onChange(of: weeklyReviewHour) { _, _ in
                    Task { await NotificationService.shared.scheduleWeeklyReviewReminder() }
                }
            }

            Divider()

            // Monthly rethink
            Toggle("Monthly rethink", isOn: $monthlyRethinkEnabled)
                .onChange(of: monthlyRethinkEnabled) { _, enabled in
                    Task { await NotificationService.shared.setMonthlyRethinkEnabled(enabled) }
                }
            if monthlyRethinkEnabled {
                HStack {
                    Text("Day")
                        .font(.subheadline)
                    Spacer()
                    // Day-of-month capped at 28 so the reminder fires every
                    // month (a 29–31 would skip short months).
                    Stepper(value: $monthlyRethinkDay, in: 1...28) {
                        Text("Day \(monthlyRethinkDay)")
                            .monospacedDigit()
                    }
                }
                HStack {
                    Text("Hour")
                        .font(.subheadline)
                    Spacer()
                    Stepper(value: $monthlyRethinkHour, in: 0...23) {
                        Text("\(formatHour(monthlyRethinkHour))")
                            .monospacedDigit()
                    }
                }
                .onChange(of: monthlyRethinkDay) { _, _ in
                    Task { await NotificationService.shared.scheduleMonthlyRethinkReminder() }
                }
                .onChange(of: monthlyRethinkHour) { _, _ in
                    Task { await NotificationService.shared.scheduleMonthlyRethinkReminder() }
                }
            }

            Divider()

            // Global goal check-in default — copied into new goals, and into a
            // goal when you tap "Use my default interval" in the goal editor.
            HStack {
                Text("Goal check-in default")
                    .font(.subheadline)
                Spacer()
                Picker("Goal check-in default", selection: $defaultCheckInInterval) {
                    Text("2 days").tag(2)
                    Text("3 days").tag(3)
                    Text("5 days").tag(5)
                    Text("1 week").tag(7)
                    Text("2 weeks").tag(14)
                    Text("1 month").tag(30)
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
            Text("The check-in interval for new goals. Tap \u{201C}Use my default interval\u{201D} on an existing goal to apply it there.")
                .font(.caption2)
                .foregroundColor(.textMuted)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Notification permission

    #if os(iOS)
    private static let didBecomeActive = UIApplication.didBecomeActiveNotification
    #else
    private static let didBecomeActive = NSApplication.didBecomeActiveNotification
    #endif

    @ViewBuilder
    private var notificationPermissionNotice: some View {
        if let notificationStatus,
           let notice = NotificationPermissionNotice.resolve(
               anyReminderOn: dailyNudgeEnabled || weeklyReviewEnabled
                   || monthlyRethinkEnabled || stagnationAlertsEnabled,
               status: notificationStatus
           ) {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    notice == .request
                        ? "Reminders are on, but MortalLoom doesn’t have permission to send notifications yet."
                        : "Reminders are on, but notifications are turned off for MortalLoom.",
                    systemImage: "bell.slash"
                )
                .font(.caption)
                .foregroundColor(.warning)
                .fixedSize(horizontal: false, vertical: true)

                Button(notice == .request ? "Allow Notifications" : "Open System Settings") {
                    switch notice {
                    case .request:
                        // Posts .notificationAuthorizationDidChange, which refreshes.
                        Task { _ = await NotificationService.shared.requestAuthorization() }
                    case .openSettings:
                        openSystemNotificationSettings()
                    }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    /// Also (re)registers the reminders, so permission granted by any route takes
    /// effect without a relaunch. `scheduleReflectionPlan` never prompts.
    private func refreshNotificationStatus() async {
        await NotificationService.shared.scheduleReflectionPlan()
        notificationStatus = await NotificationService.shared.authorizationStatus()
    }

    private func openSystemNotificationSettings() {
        #if os(iOS)
        let link = UIApplication.openNotificationSettingsURLString
        #else
        let link = "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")"
        #endif
        if let url = URL(string: link) { openURL(url) }
    }

    // MARK: - Notifications

    @ViewBuilder
    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "NOTIFICATIONS")

            Text("Local reminders only — nothing leaves your device.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            Toggle("Stagnation alerts", isOn: $stagnationAlertsEnabled)
                .onChange(of: stagnationAlertsEnabled) { _, enabled in
                    Task { await NotificationService.shared.setStagnationAlertsEnabled(enabled) }
                }

            Text("Fires ~15 minutes after the app detects a stalling goal or habit. Mute specific alerts per goal in the Goal editor.")
                .font(.caption2)
                .foregroundColor(.textMuted)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func formatHour(_ hour: Int) -> String {
        let h = hour % 24
        let period = h < 12 ? "AM" : "PM"
        let display = h == 0 ? 12 : (h > 12 ? h - 12 : h)
        return "\(display):00 \(period)"
    }

    // MARK: - Countdown Mode

    @ViewBuilder
    private var habitsTrackersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "HABITS TRACKERS")

            Text("Choose which built-in trackers appear as tabs on the Habits page. Hiding a tracker keeps your logged data — it just stops showing up in the picker.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            Toggle("Show Alcohol", isOn: $habitsShowAlcohol)
            Toggle("Show Nicotine", isOn: $habitsShowNicotine)
            Toggle("Show Sauna", isOn: $habitsShowSauna)
        }
        .padding()
        .cardStyle()
    }

    @ViewBuilder
    private var countdownSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "DEFAULT COUNTDOWN")

            Text("Choose which countdown to display by default on the Overview and Calendar.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            Picker("Countdown Mode", selection: Binding(get: { countdownMode }, set: { setCountdownMode($0) })) {
                ForEach(CountdownMode.allCases, id: \.self) { mode in
                    Text(mode.pickerLabel).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if countdownMode == .lev {
                HStack {
                    Text("LEV target lifespan")
                        .font(.subheadline)
                    Spacer()
                    Stepper {
                        HStack(spacing: 4) {
                            TextField("", text: $levTargetAgeText)
                                .textFieldStyle(.plain)
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.textPrimary)
                                .frame(width: 48)
                                .multilineTextAlignment(.trailing)
                                .focused($levAgeFieldFocused)
                                .onSubmit { commitLEVAge() }
                                .onChange(of: levAgeFieldFocused) { _, focused in
                                    if !focused { commitLEVAge() }
                                }
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                                .accessibilityLabel("LEV target lifespan in years")
                            Text("yr")
                                .font(.subheadline)
                                .foregroundColor(.textPrimary)
                        }
                    } onIncrement: {
                        setLEVAge(min(500, levTargetAge + 5))
                    } onDecrement: {
                        setLEVAge(max(100, levTargetAge - 5))
                    }
                }
            }

            if countdownSaveFailed {
                Label("Couldn’t save the countdown setting. Please try again.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundColor(.warning)
            }

            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundColor(.textMuted)
                    .font(.caption)
                VStack(alignment: .leading, spacing: 2) {
                    Text(CountdownMode.standardBlurb)
                        .font(.system(size: 10))
                        .foregroundColor(.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(CountdownMode.levBlurb)
                        .font(.system(size: 10))
                        .foregroundColor(.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func loadCountdownMode() async {
        let data = await DataStore.shared.getData()
        countdownMode = data.profile.countdownMode
        levTargetAge = data.profile.levTargetAge
        if !levAgeFieldFocused { levTargetAgeText = "\(Int(levTargetAge))" }
    }

    // Only user-initiated changes write to the store. Loading a profile
    // after a sync must never echo the received values back to iCloud.
    private func setCountdownMode(_ mode: CountdownMode) {
        guard mode != countdownMode else { return }
        countdownMode = mode
        Task {
            await finishCountdownSave(DataStore.shared.updateCountdownMode(mode))
        }
    }

    private func setLEVAge(_ age: Double) {
        levTargetAgeText = "\(Int(age))"
        guard age != levTargetAge else { return }
        levTargetAge = age
        Task {
            let saved = await DataStore.shared.mutate { data in
                data.profile.levTargetAge = age
                return (true, true)
            }
            await finishCountdownSave(saved == true)
        }
    }

    private func finishCountdownSave(_ saved: Bool) async {
        countdownSaveFailed = !saved
        if saved {
            NotificationCenter.default.post(name: .profileDidChange, object: nil)
        } else {
            await loadCountdownMode()
        }
    }

    private func commitLEVAge() {
        let parsed = DecimalInput.parse(levTargetAgeText) ?? levTargetAge
        setLEVAge(min(max(parsed.rounded(), 100), 500))
    }

    // MARK: - Apple Health

    @ViewBuilder
    private var healthKitSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "APPLE HEALTH")

            HStack(spacing: 12) {
                Image(systemName: "heart.fill")
                    .font(.title2)
                    .foregroundColor(healthKit.authorizationRequestCompleted ? .success : .textMuted)

                VStack(alignment: .leading, spacing: 2) {
                    Text("HealthKit")
                        .font(.subheadline).fontWeight(.medium)
                        .foregroundColor(.textPrimary)
                    Text(healthKit.authorizationRequestCompleted ? "Access requested" : "Not requested")
                        .font(.caption)
                        .foregroundColor(healthKit.authorizationRequestCompleted ? .success : .textMuted)
                }

                Spacer()

                if !healthKit.authorizationRequestCompleted {
                    Button {
                        Task { await healthKit.requestAuthorization() }
                    } label: {
                        Text("Connect")
                            .font(.subheadline).fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentColor)
                    .accessibilityLabel("Connect Apple Health")
                    .accessibilityHint("Request permission to read health data")
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.success)
                        .font(.title3)
                        .accessibilityLabel("Apple Health access requested")
                }
            }

            if !healthKit.isAvailable {
                Text("HealthKit is not available on this device.")
                    .font(.caption)
                    .foregroundColor(.warning)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - iCloud Sync

    private var syncDescription: String {
        switch syncStatus {
        case nil: "Checking iCloud…"
        case .localOnly: "Local storage only"
        case .noCloudCopy: "No iCloud document verified yet"
        case .missingCloudFile: "The iCloud file is missing. Changes are saved on this device."
        case .waitingForDownload: "Waiting for the iCloud document to download"
        case .pendingUpload: "Local changes waiting for iCloud upload"
        case .recoveryRequired: "Recovery required before syncing"
        case .verified(let revision): "Revision \(revision) was last verified on this device."
        }
    }

    private var syncEvents: Publishers.MergeMany<NotificationCenter.Publisher> {
        let names: [Notification.Name] = [
            .dataDidSync, .profileDidChange, .cloudIdentityDidReset,
            .iCloudWriteDeferred, .iCloudWriteUnavailable, .dataStoreNeedsRecovery
        ]
        return Publishers.MergeMany(names.map { NotificationCenter.default.publisher(for: $0) })
    }

    @ViewBuilder
    private var iCloudSyncSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "ICLOUD SYNC")

            HStack(spacing: 12) {
                Image(systemName: ICloudMonitor.shared.isICloud ? "icloud.fill" : "icloud.slash")
                    .font(.title2)
                    .foregroundColor(ICloudMonitor.shared.isICloud ? .accentColor : .textMuted)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("iCloud")
                        .font(.subheadline).fontWeight(.medium)
                        .foregroundColor(.textPrimary)
                    Text(syncDescription)
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)

                Spacer()

                if ICloudMonitor.shared.isICloud {
                    Button {
                        Task {
                            await ICloudMonitor.shared.syncNow()
                            syncStatusRequest += 1
                        }
                    } label: {
                        if ICloudMonitor.shared.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath.icloud")
                                .foregroundColor(.accentColor)
                        }
                    }
                    .disabled(ICloudMonitor.shared.isSyncing)
                    .accessibilityLabel("Sync with iCloud")
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .task(id: syncStatusRequest) {
            let status = await DataStore.shared.documentSyncStatus()
            if !Task.isCancelled { syncStatus = status }
        }
        .onReceive(syncEvents) { _ in syncStatusRequest += 1 }
        .onChange(of: ICloudMonitor.shared.isSyncing) { _, syncing in
            if !syncing { syncStatusRequest += 1 }
        }
    }

    // MARK: - Data Export

    @ViewBuilder
    private var dataExportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "DATA EXPORT")

            Text("Export your MortalLoom data as a JSON file. This includes your profile, lifestyle, blood tests, substance logs, and more. Your imported genome file is not included, so keep the original from 23andMe or AncestryDNA.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            if isExportStale {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.warning)
                    Text(exportStaleMessage)
                        .font(.caption)
                        .foregroundColor(.textPrimary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.warning.opacity(0.15))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.warning.opacity(0.4), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            Button {
                Task { await prepareExport() }
            } label: {
                HStack {
                    if isPreparingExport {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "square.and.arrow.down")
                    }
                    Text(isPreparingExport ? "Preparing…" : "Save Export…")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)
            .disabled(isPreparingExport)

            if let msg = exportMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.textSecondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: exportFilename
        ) { result in
            switch result {
            case .success(let url):
                exportMessage = "Saved to \(url.lastPathComponent)"
                lastExportEpoch = Date().timeIntervalSince1970
            case .failure(let error):
                exportMessage = "Export failed: \(error.localizedDescription)"
            }
            exportDocument = nil
        }
    }

    /// True when the user either has never exported, or the last export is
    /// older than `exportStaleAfterDays`.
    private var isExportStale: Bool {
        guard lastExportEpoch > 0 else { return true }
        let last = Date(timeIntervalSince1970: lastExportEpoch)
        let staleInterval = exportStaleAfterDays * 24 * 60 * 60
        return Date().timeIntervalSince(last) > staleInterval
    }

    /// Human-readable message for the staleness banner.
    private var exportStaleMessage: String {
        guard lastExportEpoch > 0 else {
            return "No export on file yet — save one now as a backup."
        }
        let last = Date(timeIntervalSince1970: lastExportEpoch)
        let days = Int(Date().timeIntervalSince(last) / (24 * 60 * 60))
        return "Last export was \(days) days ago — consider saving a fresh backup."
    }

    private func prepareExport() async {
        let generation = accountGeneration
        isPreparingExport = true
        defer { isPreparingExport = false }
        guard let data = await DataStore.shared.exportData() else {
            exportMessage = "No data to export."
            return
        }
        guard generation == accountGeneration else { return }
        let stamp = Self.exportTimestamp()
        exportFilename = "MortalLoom-\(stamp).json"
        exportDocument = MortalLoomExportDocument(data: data)
        exportMessage = nil
        showExporter = true
    }

    private static func exportTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    // MARK: - Data Import

    @ViewBuilder
    private var dataImportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "DATA IMPORT")

            Text("Import a previously exported MortalLoom JSON file. This will replace all current data.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            Button {
                showImporter = true
            } label: {
                HStack {
                    Image(systemName: "arrow.up.doc")
                    Text("Import JSON")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)

            if let message = importMessage {
                HStack(spacing: 6) {
                    Image(systemName: importSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(importSuccess ? .success : .danger)
                    Text(message)
                        .font(.caption)
                        .foregroundColor(importSuccess ? .success : .danger)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(importSuccess ? "Import succeeded: \(message)" : "Import failed: \(message)")
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Restore from Backup

    @ViewBuilder
    private var dataRestoreSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "RESTORE FROM BACKUP")

            Text("MortalLoom keeps the last 10 automatic backups — one before every reset or import. Restoring will replace your current data with the chosen backup; the current data is first snapshotted as \"pre-restore\" so you can undo if you pick the wrong one. Backups do not include your imported genome file.")
                .font(.caption)
                .foregroundColor(.textSecondary)

            if backups.isEmpty {
                Text("No backups yet. Backups are created automatically before resets and imports.")
                    .font(.caption)
                    .foregroundColor(.textMuted)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 4) {
                    ForEach(backups, id: \.self) { url in
                        backupRow(url)
                    }
                }
            }

            Button("Browse iCloud Recovery Copies…") { showSyncRecoveryCopies = true }

            Button(role: .destructive) {
                showPurgeBackupsConfirmation = true
            } label: {
                Label("Delete All Local Backups & Recovery Copies", systemImage: "trash")
            }

            if let msg = restoreMessage {
                HStack(spacing: 6) {
                    Image(systemName: restoreSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(restoreSuccess ? .success : .danger)
                    Text(msg)
                        .font(.caption)
                        .foregroundColor(restoreSuccess ? .success : .danger)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .sheet(isPresented: $showSyncRecoveryCopies) { SyncRecoveryCopiesView() }
        .task { await refreshBackups() }
        .onReceive(NotificationCenter.default.publisher(for: .dataDidSync)) { _ in
            Task { await refreshBackups() }
        }
        .alert("Restore from backup?", isPresented: $showRestoreConfirmation, presenting: selectedBackup) { url in
            Button("Restore", role: .destructive) {
                Task { await performRestore(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("This will replace your current data with the contents of \(url.lastPathComponent). Your current state will be snapshotted as a pre-restore backup first.")
        }
        .confirmationDialog(
            "Delete all local backups and recovery copies?",
            isPresented: $showPurgeBackupsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All Local Copies", role: .destructive) {
                Task { await performPurgeLocalBackups() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes automatic backups, recovery backups, and archived sync snapshots from this device. Your current data and active iCloud sync baseline are retained.")
        }
    }

    private func backupRow(_ url: URL) -> some View {
        let meta = backupMetadata(url)
        return Button {
            selectedBackup = url
            showRestoreConfirmation = true
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(meta.displayDate)
                        .font(.subheadline).fontWeight(.medium)
                        .foregroundColor(.textPrimary)
                    HStack(spacing: 6) {
                        Text(meta.reasonLabel)
                            .font(.caption2).fontWeight(.semibold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(meta.reasonColor.opacity(0.2))
                            .foregroundColor(meta.reasonColor)
                            .clipShape(Capsule())
                        Text(meta.sizeString)
                            .font(.caption)
                            .foregroundColor(.textMuted)
                    }
                }
                Spacer()
                Image(systemName: "arrow.counterclockwise")
                    .foregroundColor(.accentColor)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(Color.bgCard.opacity(0.5))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.cardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    /// Metadata parsed from a backup filename + filesystem.
    /// Filenames are "MortalLoom-YYYYMMDD-HHMMSS-<reason>.json".
    private struct BackupMetadata {
        let displayDate: String
        let reasonLabel: String
        let reasonColor: Color
        let sizeString: String
    }

    private func backupMetadata(_ url: URL) -> BackupMetadata {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let mtime = fm.modificationDate(at: url) ?? .distantPast
        let size = (attrs?[.size] as? Int) ?? 0

        let name = url.deletingPathExtension().lastPathComponent
        let parts = name.split(separator: "-")
        // Expected: ["MortalLoom", "YYYYMMDD", "HHMMSS", "<reason>"]
        let reason: String = parts.count >= 4 ? String(parts[3...].joined(separator: "-")) : "backup"

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let displayDate = formatter.string(from: mtime)

        let formatter2 = ByteCountFormatter()
        formatter2.countStyle = .file
        let sizeString = formatter2.string(fromByteCount: Int64(size))

        let (label, color) = backupReasonStyle(reason)
        return BackupMetadata(
            displayDate: displayDate,
            reasonLabel: label,
            reasonColor: color,
            sizeString: sizeString
        )
    }

    private func backupReasonStyle(_ reason: String) -> (label: String, color: Color) {
        switch reason {
        case "reset":       return ("before reset", .danger)
        case "import":      return ("before import", .warning)
        case "pre-restore": return ("before restore", .accentColor)
        case "cloud-reset": return ("iCloud before reset", .danger)
        case "cloud-import": return ("iCloud before import", .warning)
        case "cloud-pre-restore": return ("iCloud before restore", .accentColor)
        default:            return (reason, .textMuted)
        }
    }

    private func refreshBackups() async {
        let generation = accountGeneration
        let current = await DataStore.shared.listBackups()
        if generation == accountGeneration { backups = current }
    }

    private func performRestore(_ url: URL) async {
        let success = await DataStore.shared.restoreFromBackup(url)
        restoreSuccess = success
        restoreMessage = success
            ? "Restored from \(url.lastPathComponent)"
            : "Restore failed. The backup could not be read or saved. If the file is intact, check iCloud status and try again."
        await refreshBackups()
        if success {
            NotificationCenter.default.post(name: .dataDidSync, object: nil)
        }
    }

    private func performPurgeLocalBackups() async {
        let success = await DataStore.shared.purgeLocalBackupsAndRecoveryHistory()
        restoreSuccess = success
        restoreMessage = success
            ? "Deleted automatic backups, recovery backups, and archived sync snapshots. Active sync baseline retained."
            : "Couldn’t delete all automatic backups, recovery backups, and archived sync snapshots."
        await refreshBackups()
    }

    // MARK: - About

    @ViewBuilder
    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "ABOUT")

            HStack {
                Text("Version")
                    .font(.subheadline)
                    .foregroundColor(.textSecondary)
                Spacer()
                Text(appVersion)
                    .font(.subheadline).fontWeight(.medium)
                    .foregroundColor(.textMuted)
            }

            Divider()
                .background(Color.cardBorder)

            VStack(alignment: .leading, spacing: 6) {
                Text("Privacy")
                    .font(.subheadline).fontWeight(.medium)
                    .foregroundColor(.textPrimary)
                Text("Your data stays on your device and in your iCloud — never on our servers.")
                    .font(.caption)
                    .foregroundColor(.textSecondary)
                HStack(spacing: 16) {
                    Link("Privacy Policy", destination: URL(string: "https://mortalloom.shadowpuppet.net/privacy.html")!)
                    Link("Terms of Use", destination: URL(string: "https://mortalloom.shadowpuppet.net/terms.html")!)
                }
                .font(.caption)
            }

            Divider()
                .background(Color.cardBorder)

            VStack(alignment: .leading, spacing: 6) {
                Text("MortalLoom")
                    .font(.subheadline).fontWeight(.medium)
                    .foregroundColor(.textPrimary)
                Text("Privacy-first longevity tracking. No accounts, no logins, no data collection, no telemetry, no third-party tracking.")
                    .font(.caption)
                    .foregroundColor(.textSecondary)
            }

            Divider()
                .background(Color.cardBorder)

            Button {
                showCitations = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "book.closed.fill")
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sources & Citations")
                            .font(.subheadline).fontWeight(.medium)
                            .foregroundColor(.textPrimary)
                        Text("View research and data sources used in health calculations")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.textMuted)
                }
            }
            .buttonStyle(.plain)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Setup Guide

    @ViewBuilder
    private var setupGuideSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "SETUP")

            Text("Finish or re-run the onboarding wizard to update your North Star, lifestyle profile, or life expectancy baseline.")
                .font(.caption)
                .foregroundColor(.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                NotificationCenter.default.post(name: .showOnboarding, object: nil)
            } label: {
                HStack {
                    Image(systemName: "arrow.counterclockwise")
                    Text("Run Setup Wizard")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)

            // Fast path for users who only want to tweak their lifestyle
            // answers (birth date, smoking, exercise, sleep, diet, stress)
            // without re-running the full 13-step onboarding flow.
            Button {
                NotificationCenter.default.post(name: .navigateToPage, object: AppPage.lifestyle)
            } label: {
                HStack {
                    Image(systemName: "list.bullet.clipboard")
                    Text("Edit Health Profile")
                        .fontWeight(.semibold)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .background(Color.accentColor.opacity(0.12))
                .foregroundColor(.accentColor)
                .cornerRadius(8)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Danger Zone

    @ViewBuilder
    private var dangerZoneSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "DANGER ZONE")

            Button {
                showResetConfirmation = true
            } label: {
                HStack {
                    Image(systemName: "trash")
                    Text("Reset All Data")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.danger)
            .disabled(isResetting)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        // Use the standard destructive-confirmation pattern (a
        // confirmationDialog with a role: .destructive button), matching
        // every other delete in the app, instead of a bespoke inline
        // expand-in-place.
        .confirmationDialog(
            "Reset all data?",
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            // The destructive role plus the dialog message already convey the
            // consequence to VoiceOver; custom accessibility modifiers on a
            // confirmationDialog button aren't reliably surfaced by the system
            // presentation, so the title carries the meaning instead.
            Button("Reset All Data", role: .destructive) {
                isResetting = true
                Task { await resetAllData() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears MortalLoom data, including your imported genome file, on this device and in the connected iCloud account. If you’re signed out, only this device is reset. Data in iCloud may return when you sign in again. Restore from Backup keeps a local snapshot without the genome file. You can delete backups and recovery copies there.")
        }
        .alert("Only this device was reset", isPresented: $showLocalResetNotice) {
            Button("Continue to Setup") {
                NotificationCenter.default.post(name: .showOnboarding, object: nil)
            }
        } message: {
            Text("Your iCloud data was left untouched. Records and any genome file stored there may return when you sign in again.")
        }
    }

    // MARK: - Support

    private var feedbackBody: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        #if os(iOS)
        let device = UIDevice.current
        let deviceInfo = "\(device.model), iOS \(device.systemVersion)"
        #else
        let deviceInfo = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
        return """

        ---
        App: MortalLoom v\(version) (\(build))
        Device: \(deviceInfo)
        """
    }

    private var supportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "SUPPORT")

            #if os(iOS)
            if MFMailComposeViewController.canSendMail() {
                Button {
                    showingMailComposer = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "envelope.fill")
                            .foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Send Feedback")
                                .font(.subheadline).fontWeight(.medium)
                                .foregroundColor(.textPrimary)
                            Text("Email mortalloom@shadowpuppet.net")
                                .font(.caption)
                                .foregroundColor(.textSecondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.textMuted)
                    }
                }
                .buttonStyle(.plain)
            } else if let url = URL(string: "mailto:\(Self.feedbackEmail)?subject=MortalLoom%20Feedback") {
                Link(destination: url) {
                    HStack(spacing: 8) {
                        Image(systemName: "envelope.fill")
                            .foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Send Feedback")
                                .font(.subheadline).fontWeight(.medium)
                                .foregroundColor(.textPrimary)
                            Text("Email mortalloom@shadowpuppet.net")
                                .font(.caption)
                                .foregroundColor(.textSecondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.textMuted)
                    }
                }
            }
            #else
            if let url = URL(string: "mailto:\(Self.feedbackEmail)?subject=MortalLoom%20Feedback") {
                Link(destination: url) {
                    HStack(spacing: 8) {
                        Image(systemName: "envelope.fill")
                            .foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Send Feedback")
                                .font(.subheadline).fontWeight(.medium)
                                .foregroundColor(.textPrimary)
                            Text("Email mortalloom@shadowpuppet.net")
                                .font(.caption)
                                .foregroundColor(.textSecondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.textMuted)
                    }
                }
            }
            #endif
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - Helpers

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else {
                importMessage = "No file selected."
                importSuccess = false
                return
            }
            guard url.startAccessingSecurityScopedResource() else {
                importMessage = "Unable to access the file."
                importSuccess = false
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            guard let data = try? Data(contentsOf: url) else {
                importMessage = "Failed to read file."
                importSuccess = false
                return
            }

            Task {
                let success = await DataStore.shared.importData(from: data)
                if success { NotificationCenter.default.post(name: .dataDidSync, object: nil) }
                importSuccess = success
                importMessage = success
                    ? "Data imported successfully."
                    : "MortalLoom couldn’t import this file. Check the file and your storage or iCloud status."
                exportDocument = nil
            }

        case .failure:
            importMessage = "Import cancelled."
            importSuccess = false
        }
    }

    private func resetAllData() async {
        defer { isResetting = false }
        let result = await DataStore.shared.resetAllDataDetailed()
        let defaults = UserDefaults.standard
        if result.storeCleared {
            defaults.set(false, forKey: AppConstants.hasCompletedOnboardingKey)
            #if os(iOS)
            HealthKitSync.shared.clearAfterReset()
            #endif
            await NotificationService.shared.clearGoalAndDeliveredNotifications()
            defaults.removeObject(forKey: WeeklyReview.lastDateKey)
            defaults.removeObject(forKey: MonthlyRethink.lastDateKey)
            defaults.removeObject(forKey: "lastExportEpoch")
            defaults.removeObject(forKey: HabitsSection.dailyNudgeDismissedOnKey)
            exportDocument = nil
        }
        guard result.succeeded else {
            importSuccess = false
            importMessage = "Reset didn’t finish. MortalLoom couldn’t safely save or delete all of its data, so some may already be erased. Try again."
                + (result.cloudDataMayReturn ? " Data in iCloud may return when you sign in again." : "")
            NotificationCenter.default.post(name: .dataDidSync, object: nil)
            return
        }
        importMessage = nil
        NotificationCenter.default.post(name: .dataDidSync, object: nil)
        if result.cloudDataMayReturn {
            showLocalResetNotice = true
        } else {
            NotificationCenter.default.post(name: .showOnboarding, object: nil)
        }
    }
}

// MARK: - Export Helper

struct MortalLoomExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }

    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}


/// Only the selected local snapshot or numbered iCloud copy is exported.
struct SyncRecoveryCopiesView: View {
    let archiveCloudConflicts: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var copies: [DataStore.SyncRecoveryCopy] = []
    @State private var review: DataStore.CloudCopyReview?
    @State private var showCopyConfirmation = false
    @State private var isLoading = true
    @State private var document: MortalLoomExportDocument?
    @State private var showExport = false
    @State private var exportError: String?

    init(archiveCloudConflicts: Bool = false) {
        self.archiveCloudConflicts = archiveCloudConflicts
    }

    var body: some View {
        NavigationStack {
            List {
                Text("These copies can contain private health data. Export only to a location you trust.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if isLoading {
                    ProgressView("Checking for recovery copies…")
                } else if copies.isEmpty {
                    Text("No recovery copies are available.")
                } else if copies.contains(where: \.isNumberedCloudCopy) {
                    Text("Select an iCloud copy to review it. Other copies are available for export.")
                        .font(.footnote)
                }
                ForEach(copies) { copy in
                    Button {
                        exportError = nil
                        if copy.isNumberedCloudCopy {
                            Task {
                                review = await DataStore.shared.reviewNumberedCopy(copy.id)
                                if review != nil {
                                    showCopyConfirmation = true
                                } else {
                                    exportError = "This copy isn’t ready or couldn’t be verified. Check again after iCloud syncs."
                                }
                            }
                        } else {
                            export(copy.id)
                        }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(copy.label)
                            if let date = copy.date {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let exportError { Text(exportError).foregroundStyle(.red) }
            }
            .navigationTitle("Recovery Copies")
            .toolbar { Button("Done") { dismiss() } }
        }
        .task {
            copies = await DataStore.shared.listSyncRecoveryCopies(archiveCloudConflicts: archiveCloudConflicts)
            isLoading = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudIdentityDidReset)) { _ in
            showExport = false
            document = nil
            review = nil
            copies = []
            dismiss()
        }
        .confirmationDialog("Use this iCloud copy?", isPresented: $showCopyConfirmation,
                            titleVisibility: .visible, presenting: review) { copy in
            Button("Use This Copy") {
                Task {
                    let created = await DataStore.shared.useNumberedCopy(copy)
                    await ICloudMonitor.shared.syncNow()
                    if created { dismiss() }
                    else { exportError = "The files changed or couldn’t be verified. Review the copies again." }
                }
            }
            Button("Export Copy…") { export(copy.id) }
        } message: { copy in
            Text("\(copy.id.lastPathComponent) contains \(copy.goals) goals, \(copy.habits) habits and \(copy.days) days of health data. Other devices will sync with this copy. Existing files will be kept.")
        }
        .fileExporter(isPresented: $showExport, document: document, contentType: .json,
                      defaultFilename: "MortalLoom-recovery") { result in
            if case .failure = result { exportError = "Couldn’t export the selected copy." }
        }
    }

    private func export(_ id: URL) {
        Task {
            guard let bytes = await DataStore.shared.exportSyncRecoveryCopy(id) else {
                exportError = "Couldn’t read the selected copy."
                return
            }
            document = MortalLoomExportDocument(data: bytes)
            showExport = true
        }
    }
}
