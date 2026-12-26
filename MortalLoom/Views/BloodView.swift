import SwiftUI
import Charts

// MARK: - BloodTab

/// Tabs on the Blood page: lab results and donation history. Both are "blood"
/// to the user, but they answer different questions, so they get their own
/// tabs rather than one merged feed.
enum BloodTab: String, CaseIterable, Hashable {
    case tests = "Tests"
    case donations = "Donations"

    static let selectedKey = "blood.selectedTab"
}

// MARK: - BloodPage

/// Top-level Blood page. Tabbed so the user lands back on whichever view they
/// used last, mirroring `HabitsPage`. Each tab owns its own scrolling.
struct BloodPage: View {
    @AppStorage(BloodTab.selectedKey) private var selectedTab: BloodTab = .tests

    var body: some View {
        VStack(spacing: 0) {
            Picker("Blood Tab", selection: $selectedTab) {
                ForEach(BloodTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.top, 12)
            .padding(.bottom, 4)

            switch selectedTab {
            case .tests:
                BloodView()
            case .donations:
                BloodDonationsView()
            }
        }
        .background(Color.bg)
        .onReceive(NotificationCenter.default.publisher(for: .focusBloodMarker)) { _ in
            selectedTab = .tests
        }
    }
}

// MARK: - BloodView

struct BloodView: View {
    @Environment(StoreManager.self) private var store
    @State private var sortedTests: [BloodTest] = []
    @State private var correlationData: [CorrelationDataPoint] = []
    @State private var trendAlerts: [BloodTrendEngine.MarkerTrend] = []
    private struct AddBloodTestRequest: Identifiable {
        let id = UUID()
        let focusedMarkerKey: String?
    }

    @State private var addFormRequest: AddBloodTestRequest?
    @State private var highlightedMarkerKey: String?
    @State private var queuedMarkerFocusKey: String?
    @State private var editingTest: BloodTest?
    @State private var pdfExport: PDFExport?
    @State private var isLoading = true
    @State private var containerWidth: CGFloat = Layout.defaultContainerWidth
    private var isWide: Bool { containerWidth >= Layout.wideThreshold }

    // Eligibility for each gated insight — mirrors the actual render
    // conditions so the teaser never promises something a Pro upgrade wouldn't
    // surface (and is never suppressed when an upgrade would).
    private var hasTrendAlertInsight: Bool {
        !trendAlerts.isEmpty
    }

    private var hasActivityCorrelationInsight: Bool {
        // Matches `activityCorrelationChart`'s render condition exactly:
        // correlationData.count >= 2 AND at least one tracked marker appears
        // at least once in correlationData.
        guard correlationData.count >= 2 else { return false }
        return Self.trackedMarkers.contains { marker in
            correlationData.contains { $0.markers[marker.key] != nil }
        }
    }

    private var hasInsightsEligible: Bool {
        hasTrendAlertInsight || hasActivityCorrelationInsight
    }

    private var insightsTeaserMessage: String {
        switch (hasTrendAlertInsight, hasActivityCorrelationInsight) {
        case (true, true):
            return "With \(sortedTests.count) tests recorded, MortalLoom Pro reveals trend alerts for markers heading the wrong direction and correlates your lab results against daily activity."
        case (true, false):
            return "With \(sortedTests.count) tests recorded, MortalLoom Pro reveals trend alerts for markers heading the wrong direction."
        case (false, true):
            return "With \(sortedTests.count) tests recorded, MortalLoom Pro correlates your lab results against daily activity so you can see how lifestyle changes move your markers."
        case (false, false):
            return ""
        }
    }

    private var insightsTeaserBullets: [(icon: String, text: String)] {
        var bullets: [(icon: String, text: String)] = []
        if hasTrendAlertInsight {
            bullets.append(("chart.line.uptrend.xyaxis", "Trend alerts"))
        }
        if hasActivityCorrelationInsight {
            bullets.append(("figure.walk.motion", "Activity correlation"))
        }
        return bullets
    }

    private static let trackedMarkers: [(key: String, label: String, color: Color)] = [
        ("ldl", "LDL", .orange),
        ("glucose", "Glucose", .purple),
        ("triglycerides", "Triglycerides", .pink),
        ("hba1c", "HbA1c", .red),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerSection
                if isLoading {
                    ProgressView()
                        .padding(.top, 40)
                } else if sortedTests.isEmpty {
                    emptyState
                } else {
                    if store.isPro {
                        if !trendAlerts.isEmpty { trendAlertsCard }
                        activityCorrelationChart
                    } else if hasInsightsEligible {
                        ProTeaserCard(
                            title: "Unlock Insights",
                            message: insightsTeaserMessage,
                            bullets: insightsTeaserBullets
                        )
                    }
                    testList
                }
            }
            .padding()
            .readContainerWidth { containerWidth = $0 }
        }
        .background(Color.bg)
        .sheet(item: $addFormRequest, onDismiss: flushQueuedMarkerFocusIfIdle) { request in
            BloodTestFormView(focusedMarkerKey: request.focusedMarkerKey, onSave: { test in
                let saved = await DataStore.shared.addBloodTest(test)
                await loadData()
                return saved
            })
        }
        .sheet(item: $editingTest, onDismiss: flushQueuedMarkerFocusIfIdle) { test in
            BloodTestFormView(existingTest: test, onSave: { updated in
                let saved = await DataStore.shared.updateBloodTest(updated, replacing: test)
                await loadData()
                return saved
            })
        }
        .task {
            if let key = NavigationFocus.consumeBloodMarkerKey() {
                focusMarker(key)
            }
            await loadData()
        }
        .onDisappear {
            queuedMarkerFocusKey = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .dataDidSync)) { _ in
            Task { await loadData() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusBloodMarker)) { notif in
            guard let rawKey = notif.object as? String,
                  let key = NavigationFocus.consumeBloodMarkerKey(matching: rawKey) else { return }
            focusMarker(key)
        }
        .pdfExport($pdfExport)
    }

    private func focusMarker(_ key: String) {
        guard BloodMarkers.byKey[key] != nil else { return }
        highlightedMarkerKey = key
        if editingTest != nil || addFormRequest != nil {
            queuedMarkerFocusKey = key
            return
        }
        addFormRequest = AddBloodTestRequest(focusedMarkerKey: key)
    }

    private func flushQueuedMarkerFocusIfIdle() {
        guard editingTest == nil, addFormRequest == nil,
              let queued = queuedMarkerFocusKey else { return }
        queuedMarkerFocusKey = nil
        addFormRequest = AddBloodTestRequest(focusedMarkerKey: queued)
    }

    private var headerSection: some View {
        HStack {
            Text("Blood Tests (\(sortedTests.count))")
                .font(.headline)
                .foregroundColor(.textPrimary)
            Spacer()
            Button(action: exportPDF) {
                Label("Export PDF", systemImage: "square.and.arrow.up")
            }
            .disabled(isLoading)
            .accessibilityLabel("Export blood panel PDF")
            Button(action: { addFormRequest = AddBloodTestRequest(focusedMarkerKey: nil) }) {
                Image(systemName: "plus.circle.fill")
                    .font(.title2)
                    .foregroundColor(.accentColor)
            }
            .accessibilityLabel("Add blood test")
        }
        .padding()
        .cardStyle()
    }

    private var emptyState: some View {
        EmptyStateView(
            icon: "drop.fill",
            title: "No blood tests recorded.",
            subtitle: "Tap + to add your first test."
        )
        .cardStyle()
    }

    // MARK: - Activity + Blood Marker Correlation

    @ViewBuilder
    private var activityCorrelationChart: some View {
        let availableMarkers = Self.trackedMarkers.filter { marker in
            correlationData.contains { $0.markers[marker.key] != nil }
        }

        if correlationData.count >= 2 && !availableMarkers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Activity + Blood Markers")
                    .font(.headline)
                    .foregroundColor(.textPrimary)

                Text("30-day avg steps vs. key markers across tests")
                    .font(.caption)
                    .foregroundColor(.textSecondary)

                combinedActivityMarkerChart(correlationData, markers: availableMarkers)

                markerLegend(availableMarkers)

                activitySummary(correlationData, markers: availableMarkers)
            }
            .padding()
            .cardStyle()
        }
    }

    private func combinedActivityMarkerChart(
        _ data: [CorrelationDataPoint],
        markers: [(key: String, label: String, color: Color)]
    ) -> some View {
        let markerValues = data.flatMap { item in markers.compactMap { item.markers[$0.key] } }
        let rawMarkerMax = markerValues.max() ?? 100
        let markerMax = max(rawMarkerMax * 1.15, 1)
        let rawStepsMax = data.map(\.avgDailySteps).max() ?? 0
        let stepsMax = max(rawStepsMax * 1.15, 1000)
        let scale: (Double) -> Double = { ($0 / stepsMax) * markerMax }

        return Chart {
            ForEach(data, id: \.testDate) { item in
                BarMark(
                    x: .value("Date", item.testDate),
                    y: .value("Steps (scaled)", scale(item.avgDailySteps)),
                    width: .fixed(20)
                )
                .foregroundStyle(Color.accentColor.opacity(0.22))
                .cornerRadius(3)
            }

            ForEach(markers, id: \.key) { marker in
                ForEach(data, id: \.testDate) { item in
                    if let value = item.markers[marker.key] {
                        LineMark(
                            x: .value("Date", item.testDate),
                            y: .value(marker.label, value),
                            series: .value("Marker", marker.label)
                        )
                        .foregroundStyle(marker.color)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.catmullRom)

                        PointMark(
                            x: .value("Date", item.testDate),
                            y: .value(marker.label, value)
                        )
                        .foregroundStyle(marker.color)
                        .symbolSize(45)
                    }
                }
            }
        }
        .chartYScale(domain: 0...markerMax)
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel()
            }
            AxisMarks(
                position: .trailing,
                values: Array(stride(from: 0.0, through: markerMax, by: markerMax / 4))
            ) { value in
                AxisTick()
                if let v = value.as(Double.self) {
                    let steps = (v / markerMax) * stepsMax
                    AxisValueLabel {
                        Text(formatStepAxisValue(steps))
                            .foregroundStyle(Color.accentColor.opacity(0.85))
                    }
                }
            }
        }
        .chartYAxisLabel("Marker Value", position: .leading)
        .chartYAxisLabel("Avg Daily Steps", position: .trailing)
        .chartXAxis {
            AxisMarks { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
            }
        }
        .frame(height: Layout.chartFrameHeight + 30)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Combined chart: translucent bars show average daily steps, colored lines show \(markers.map(\.label).joined(separator: ", ")) across each test date"
        )
    }

    private func markerLegend(_ markers: [(key: String, label: String, color: Color)]) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.35))
                    .frame(width: 10, height: 10)
                Text("Steps")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            ForEach(markers, id: \.key) { marker in
                HStack(spacing: 4) {
                    Circle()
                        .fill(marker.color)
                        .frame(width: 8, height: 8)
                    Text(marker.label)
                        .font(.caption2)
                        .foregroundColor(.textMuted)
                }
            }
        }
    }

    private func formatDistance(_ km: Double) -> String {
        String(format: "%.1f", km)
    }

    private func formatStepAxisValue(_ value: Double) -> String {
        if value >= 1000 {
            let thousands = value / 1000
            return thousands == thousands.rounded()
                ? "\(Int(thousands))k"
                : String(format: "%.1fk", thousands)
        }
        return "\(Int(value))"
    }

    @ViewBuilder
    private func activitySummary(_ data: [CorrelationDataPoint], markers: [(key: String, label: String, color: Color)]) -> some View {
        if let first = data.first, let last = data.last {
            let stepsDelta = last.avgDailySteps - first.avgDailySteps
            let stepsDir = stepsDelta > 0 ? "higher" : "lower"
            // Total active distance (walking + cycling) change across the test span,
            // shown only when both endpoints carry distance data.
            let distanceDelta: Double? = {
                guard let f = first.avgDailyActiveDistance, let l = last.avgDailyActiveDistance else { return nil }
                return l - f
            }()
            // Cap the marker stats so the row stays readable once a distance stat
            // is added — keep the total at four side-by-side stats.
            let markerLimit = distanceDelta == nil ? 3 : 2

            HStack(spacing: 16) {
                VStack(spacing: 2) {
                    Text("Activity Trend")
                        .font(.caption2)
                        .foregroundColor(.textMuted)
                    Text("\(abs(Int(stepsDelta))) steps \(stepsDir)")
                        .font(.caption).fontWeight(.medium)
                        .foregroundColor(stepsDelta > 0 ? .success : .warning)
                }

                if let distanceDelta {
                    VStack(spacing: 2) {
                        Text("Distance")
                            .font(.caption2)
                            .foregroundColor(.textMuted)
                        Text("\(distanceDelta > 0 ? "+" : "")\(formatDistance(distanceDelta)) km")
                            .font(.caption).fontWeight(.medium)
                            .foregroundColor(distanceDelta >= 0 ? .success : .warning)
                    }
                }

                ForEach(markers.prefix(markerLimit), id: \.key) { marker in
                    if let firstVal = first.markers[marker.key], let lastVal = last.markers[marker.key] {
                        let delta = lastVal - firstVal
                        let ref = BloodMarkers.byKey[marker.key]
                        let improved = ref.map { delta < 0 && lastVal <= $0.max } ?? (delta < 0)
                        VStack(spacing: 2) {
                            Text(marker.label)
                                .font(.caption2)
                                .foregroundColor(.textMuted)
                            Text("\(delta > 0 ? "+" : "")\(DateFormatting.formatMarkerValue(delta))")
                                .font(.caption).fontWeight(.medium)
                                .foregroundColor(improved ? .success : .warning)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Trend Alerts

    private var trendAlertsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .foregroundColor(.warning)
                Text("Trend Alerts")
                    .font(.headline)
                    .foregroundColor(.textPrimary)
            }

            Text("Markers trending in a concerning direction")
                .font(.caption)
                .foregroundColor(.textSecondary)

            ForEach(trendAlerts) { trend in
                trendAlertRow(trend)
            }
        }
        .padding()
        .cardStyle()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Trend alerts: \(trendAlerts.count) markers need attention")
    }

    private func trendAlertRow(_ trend: BloodTrendEngine.MarkerTrend) -> some View {
        let (icon, color) = trendVisuals(trend)
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.body)
                .foregroundColor(color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(trend.label)
                        .font(.subheadline).fontWeight(.semibold)
                        .foregroundColor(.textPrimary)
                    Text(trendBadge(trend.severity))
                        .font(.caption2).fontWeight(.medium)
                        .foregroundColor(color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(color.opacity(0.15))
                        .cornerRadius(4)
                }
                Text(trend.detail)
                    .font(.caption)
                    .foregroundColor(.textSecondary)
                    .lineLimit(2)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(DateFormatting.formatMarkerValue(trend.latestValue))
                    .font(.subheadline).fontWeight(.semibold)
                    .foregroundColor(color)
                Text("\(trend.changePercent > 0 ? "+" : "")\(String(format: "%.1f", trend.changePercent))%")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
        }
        .padding(8)
        .background(color.opacity(0.05))
        .cornerRadius(8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(trend.detail)
    }

    private func trendVisuals(_ trend: BloodTrendEngine.MarkerTrend) -> (String, Color) {
        switch trend.severity {
        case .worsening:
            return (trend.direction == .rising ? "arrow.up.circle.fill" : "arrow.down.circle.fill", .danger)
        case .approaching:
            return ("exclamationmark.triangle.fill", .warning)
        case .improving:
            return ("arrow.uturn.up.circle.fill", .success)
        case .stable:
            return ("equal.circle.fill", .textMuted)
        }
    }

    private func trendBadge(_ severity: BloodTrendEngine.TrendSeverity) -> String {
        switch severity {
        case .worsening: "Worsening"
        case .approaching: "Watch"
        case .improving: "Improving"
        case .stable: "Stable"
        }
    }

    private var testList: some View {
        ForEach(sortedTests.reversed()) { test in
            BloodTestCardView(
                test: test,
                containerWidth: containerWidth,
                highlightedMarkerKey: highlightedMarkerKey,
                onEdit: { editingTest = test },
                onDelete: {
                    Task {
                        await DataStore.shared.removeBloodTest(id: test.id)
                        await loadData()
                    }
                }
            )
        }
    }

    private func loadData() async {
        let data = await DataStore.shared.getData()
        let sorted = data.bloodTests.sorted { $0.date < $1.date }
        sortedTests = sorted
        // Pre-compute correlation/trend regardless of pro status — the teaser eligibility
        // check (hasInsightsEligible) needs correlationData to know if a Pro upgrade
        // would actually surface anything for this user, so the work isn't wasted.
        correlationData = CorrelationEngine.buildCorrelationData(tests: sorted, healthMetrics: data.healthMetrics)
        trendAlerts = BloodTrendEngine.alerts(tests: sorted)
        isLoading = false
    }

    private func exportPDF() {
        let now = Date()
        let data = BloodReportPDF.pdfData(for: BloodReport(generatedAt: now, tests: sortedTests))
        guard !data.isEmpty else {
            print("⚠️ Blood PDF export failed: renderer returned no data")
            return
        }
        pdfExport = PDFExport(data: data, filename: BloodReportPDF.filename(date: now))
    }
}

// MARK: - Blood Test Card

private struct BloodTestCardView: View {
    let test: BloodTest
    let containerWidth: CGFloat
    let highlightedMarkerKey: String?
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var showDeleteConfirm = false

    private var columnCount: Int {
        if containerWidth >= 1000 { return 4 }
        if containerWidth >= Layout.wideThreshold { return 3 }
        return 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(DateFormatting.displayDate(test.date))
                    .font(.headline)
                    .foregroundColor(.textPrimary)
                Spacer()
                Text("\(test.markers.count) markers")
                    .font(.caption)
                    .foregroundColor(.textMuted)
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
                .accessibilityLabel("Edit blood test from \(DateFormatting.displayDate(test.date))")
                Button(action: { showDeleteConfirm = true }) {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundColor(.danger)
                }
                .accessibilityLabel("Delete blood test from \(DateFormatting.displayDate(test.date))")
            }

            let filledCategories = BloodMarkers.categories.filter { category in
                category.keys.contains(where: { test.markers[$0] != nil })
            }

            ForEach(filledCategories, id: \.name) { category in
                let filledKeys = category.keys.filter { test.markers[$0] != nil }
                if !filledKeys.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(category.name)
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(.textMuted)
                            .textCase(.uppercase)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columnCount), spacing: 4) {
                            ForEach(filledKeys, id: \.self) { key in
                                if let value = test.markers[key],
                                   let ref = BloodMarkers.byKey[key] {
                                    markerCell(ref: ref, value: value)
                                }
                            }
                        }
                    }
                }
            }

            CitationSourceRow(
                label: "Reference ranges: Mayo Clinic / Quest Diagnostics clinical standards",
                ids: [
                    CitationLibrary.clinicalLabRanges.id,
                    CitationLibrary.adaHbA1c.id,
                    CitationLibrary.aclAtpIii.id,
                ],
                claim: "Blood marker reference bands are derived from clinical laboratory standards and published guidelines (ADA for glycemic markers, NCEP ATP III for lipids)."
            )
        }
        .padding()
        .cardStyle()
        .alert("Delete Test", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) { onDelete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete this blood test from \(DateFormatting.displayDate(test.date))?")
        }
    }

    private func markerCell(ref: BloodMarkerRef, value: Double) -> some View {
        let status = ref.status(for: value)
        let statusColor: Color = switch status {
        case .normal: .success
        case .low: .warning
        case .high: .danger
        case .unknown: .textMuted
        }

        let isHighlighted = highlightedMarkerKey == ref.key
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(ref.label)
                .font(.caption)
                .foregroundColor(.textMuted)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(formatMarkerValue(value))
                .font(.subheadline)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundColor(statusColor)
            if !ref.unit.isEmpty {
                Text(ref.unit)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(statusColor)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(statusColor.opacity(0.15))
                    .cornerRadius(3)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(isHighlighted ? Color.accentColor.opacity(0.18) : Color.bgInput.opacity(0.5))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isHighlighted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .cornerRadius(6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(ref.label): \(formatMarkerValue(value)) \(ref.unit), \(status == .normal ? "normal" : status == .low ? "low" : status == .high ? "high" : "unknown")")
    }

    private func formatMarkerValue(_ value: Double) -> String {
        DateFormatting.formatMarkerValue(value)
    }
}

// MARK: - Blood Test Form

private struct BloodTestFormView: View {
    let existingTest: BloodTest?
    let focusedMarkerKey: String?
    let onSave: (BloodTest) async -> Bool
    @Environment(\.dismiss) private var dismiss

    @State private var testDate: Date
    @State private var hasUnparsedOriginalDate: Bool
    @State private var showReplacementDatePicker = false
    @State private var markerValues: [String: String]
    @State private var selectedCategory: Int
    @State private var isSaving = false
    @State private var saveRefused = false
    @FocusState private var focusedField: String?

    private static let tabLabels = ["Metabolic", "Lipids", "CBC", "Thyroid", "Other"]

    init(
        existingTest: BloodTest? = nil,
        focusedMarkerKey: String? = nil,
        onSave: @escaping (BloodTest) async -> Bool
    ) {
        self.existingTest = existingTest
        self.focusedMarkerKey = focusedMarkerKey
        self.onSave = onSave

        let parsedDate = existingTest.flatMap { DateFormatting.dateFromString($0.date) }
        _testDate = State(initialValue: parsedDate ?? Date())
        _hasUnparsedOriginalDate = State(initialValue: existingTest != nil && parsedDate == nil)

        let initialMarkers = existingTest?.markers.mapValues(Self.formatInputValue) ?? [:]
        _markerValues = State(initialValue: initialMarkers)

        let initialCategory = focusedMarkerKey.flatMap { BloodMarkers.categoryIndex(forKey: $0) } ?? 0
        _selectedCategory = State(initialValue: initialCategory)
    }

    private static func formatInputValue(_ value: Double) -> String {
        let raw = value.isFinite && value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(value)
        let sep = Locale.current.decimalSeparator ?? "."
        return sep == "." ? raw : raw.replacingOccurrences(of: ".", with: sep)
    }

    private static func parseInputValue(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let sep = Locale.current.decimalSeparator ?? "."
        let normalized: String
        if sep != "." && trimmed.contains(sep) {
            guard !trimmed.contains(".") else { return nil }
            normalized = trimmed.replacingOccurrences(of: sep, with: ".")
        } else {
            normalized = trimmed
        }
        guard let val = Double(normalized), val.isFinite else { return nil }
        return val
    }

    private static func isInvalidInput(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return parseInputValue(trimmed) == nil
    }

    private var invalidMarkerKeys: Set<String> {
        Set(markerValues.compactMap { key, str in
            Self.isInvalidInput(str) ? key : nil
        })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Date + tab picker — always visible above the scroll area
                VStack(spacing: 10) {
                    HStack {
                        Text("Test Date")
                            .font(.subheadline)
                            .foregroundColor(.textPrimary)
                        Spacer()
                        if hasUnparsedOriginalDate, let originalDate = existingTest?.date {
                            if showReplacementDatePicker {
                                HStack(spacing: 8) {
                                    DatePicker("", selection: $testDate, displayedComponents: .date)
                                        .datePickerStyle(.compact)
                                        .labelsHidden()
                                        .onChange(of: testDate) { _, _ in
                                            hasUnparsedOriginalDate = false
                                            showReplacementDatePicker = false
                                        }
                                    Button("Use Date") {
                                        hasUnparsedOriginalDate = false
                                        showReplacementDatePicker = false
                                    }
                                    .font(.caption.weight(.medium))
                                    .buttonStyle(.borderedProminent)
                                    Button("Keep Original") {
                                        showReplacementDatePicker = false
                                    }
                                    .font(.caption)
                                    .buttonStyle(.bordered)
                                }
                            } else {
                                HStack(spacing: 8) {
                                    Text(originalDate.isEmpty ? "Unrecognized date" : originalDate)
                                        .font(.subheadline)
                                        .foregroundColor(.textSecondary)
                                    Button("Change Date") {
                                        showReplacementDatePicker = true
                                    }
                                    .font(.caption.weight(.medium))
                                    .buttonStyle(.bordered)
                                }
                            }
                        } else {
                            DatePicker("", selection: $testDate, displayedComponents: .date)
                                .datePickerStyle(.compact)
                                .labelsHidden()
                        }
                    }
                    .padding(.horizontal)

                    Picker("Category", selection: $selectedCategory) {
                        ForEach(Array(Self.tabLabels.enumerated()), id: \.offset) { idx, label in
                            Text(label).tag(idx)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    if !invalidMarkerKeys.isEmpty {
                        Text("Fix invalid marker values before saving.")
                            .font(.caption)
                            .foregroundColor(.danger)
                            .padding(.horizontal)
                    }
                }
                .padding(.vertical, 10)
                .background(Color.bg)

                Divider()

                // Marker list for selected category
                ScrollViewReader { proxy in
                    ScrollView {
                        if selectedCategory < BloodMarkers.categories.count {
                            let category = BloodMarkers.categories[selectedCategory]
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(category.keys.enumerated()), id: \.offset) { idx, key in
                                    if let ref = BloodMarkers.byKey[key] {
                                        if idx > 0 { Divider().padding(.leading, 16) }
                                        markerRow(ref: ref)
                                            .id(ref.key)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                            .cardStyle()
                            .padding()
                        }
                    }
                    .background(Color.bg)
                    .onAppear {
                        guard let key = focusedMarkerKey,
                              BloodMarkers.byKey[key] != nil else { return }
                        DispatchQueue.main.async {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                proxy.scrollTo(key, anchor: .center)
                            }
                            focusedField = key
                        }
                    }
                }
            }
            .background(Color.bg)
            .navigationTitle(existingTest == nil ? "Add Blood Test" : "Edit Blood Test")
            .inlineNavigationTitle()
            .macSheetFrame()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveTest() }
                        .disabled(isSaving || parsedMarkers.isEmpty || !invalidMarkerKeys.isEmpty)
                }
            }
            .saveRefusedNotice(saveRefused)
        }
    }

    private func markerRow(ref: BloodMarkerRef) -> some View {
        let isInvalid = invalidMarkerKeys.contains(ref.key)
        let isFocusedMarker = focusedMarkerKey == ref.key
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(ref.label)
                    .font(.subheadline)
                    .fontWeight(isFocusedMarker ? .semibold : .regular)
                    .foregroundColor(.textPrimary)
                Spacer(minLength: 8)
                TextField("—", text: binding(for: ref.key))
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .focused($focusedField, equals: ref.key)
                    .accessibilityLabel("Enter \(ref.label) value in \(ref.unit)")
                Text(ref.unit.isEmpty ? " " : ref.unit)
                    .font(.caption)
                    .foregroundColor(.textMuted)
                    .frame(width: 44, alignment: .leading)
            }
            if isInvalid {
                Text("Enter a valid number")
                    .font(.caption2)
                    .foregroundColor(.danger)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 52)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 16)
        .background(isFocusedMarker ? Color.accentColor.opacity(0.12) : Color.clear)
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(
            get: { markerValues[key] ?? "" },
            set: { markerValues[key] = $0 }
        )
    }

    private var parsedMarkers: [String: Double] {
        var result: [String: Double] = [:]
        for (key, str) in markerValues {
            if let val = Self.parseInputValue(str) {
                result[key] = val
            }
        }
        return result
    }

    private func saveTest() {
        guard invalidMarkerKeys.isEmpty else { return }
        let dateStr = hasUnparsedOriginalDate
            ? (existingTest?.date ?? DateFormatting.dateString(testDate))
            : DateFormatting.dateString(testDate)
        let test = BloodTest(
            id: existingTest?.id ?? UUID(),
            date: dateStr,
            markers: parsedMarkers
        )
        commitSheetSave(saving: $isSaving, refused: $saveRefused, dismiss: dismiss) { await onSave(test) }
    }
}
