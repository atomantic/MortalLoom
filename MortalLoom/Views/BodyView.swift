import SwiftUI
import Charts
import HealthKit

// MARK: - Weight Data Point

private struct WeightPoint: Identifiable {
    let id = UUID()
    let date: Date
    let value: Double
}

// MARK: - Cardio Data Point

private struct CardioPoint: Identifiable {
    let id = UUID()
    let date: Date
    let value: Double
}

// MARK: - BodyView

struct BodyView: View {
    private enum EntrySaveState { case idle, saving, refused }

    @State private var eyeExams: [EyeExam] = []
    @State private var sortedEyeExams: [EyeExam] = []
    @State private var showingAddExam = false
    @State private var editingExam: EyeExam?
    @State private var isLoading = true

    // Body composition
    @State private var weightPoints: [WeightPoint] = []
    @State private var latestWeight: Double?
    @State private var latestBodyFat: Double?
    @State private var latestLeanMass: Double?
    @State private var weightDate: Date?
    @State private var bodyFatDate: Date?

    // Cardio fitness
    @State private var latestVO2Max: Double?
    @State private var vo2MaxDate: Date?
    @State private var vo2MaxHistory: [CardioPoint] = []
    @State private var latestRestingHR: Double?
    @State private var restingHRDate: Date?
    @State private var latestHRV: Double?
    @State private var hrvDate: Date?
    @State private var userAge: Int = 0
    @State private var userSex: BiologicalSex?

    // Cardio recovery
    @State private var latestCardioRecovery: Double?
    @State private var cardioRecoveryDate: Date?

    // BMI ↔ breathing disturbances
    @State private var bmiBreathingPoints: [CorrelationEngine.BMIBreathingDataPoint] = []
    @State private var exerciseCardioRecoveryPoints: [CorrelationEngine.ExerciseCardioRecoveryDataPoint] = []

    // Blood pressure
    @State private var bpHistory: [CardioFitnessEngine.BloodPressurePoint] = []
    @State private var bpReadings: [BloodPressureReading] = []
    @State private var showingBPReadings = false
    @State private var readingPendingDelete: BloodPressureReading?
    @State private var showingBPEntry = false
    @State private var manualBPSystolic = ""
    @State private var manualBPDiastolic = ""
    @State private var pressureSave: EntrySaveState = .idle

    // Gait & activity
    @State private var gaitSummary: GaitEngine.GaitSummary?
    @State private var functionalAge: FunctionalAgeEngine.FunctionalAgeSummary?
    @State private var latestDaylightMinutes: Double?
    @State private var latestStandMinutes: Double?
    @State private var latestBasalEnergy: Double?

    // Manual entry
    @State private var manualEntries: [BodyEntry] = []
    @State private var showingManualEntry = false
    @State private var showingManualEntries = false
    @State private var entryPendingDelete: BodyEntry?
    @State private var manualWeight = ""
    @State private var manualBodyFat = ""
    @State private var weightSave: EntrySaveState = .idle

    @State private var healthKit = HealthKitService.shared
    @State private var containerWidth: CGFloat = Layout.defaultContainerWidth
    private var isWide: Bool { containerWidth >= Layout.wideThreshold }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if isWide {
                    HStack(alignment: .top, spacing: 16) {
                        bodyCompositionSection
                            .frame(maxWidth: .infinity)
                        cardioFitnessSection
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    bodyCompositionSection
                    cardioFitnessSection
                }
                bmiBreathingSection
                exerciseCardioRecoverySection
                bloodPressureSection
                gaitSection
                functionalAgeSection
                activitySection
                eyePrescriptionSection.proGated()
            }
            .padding()
            .readContainerWidth { containerWidth = $0 }
        }
        .background(Color.bg)
        .sheet(isPresented: $showingAddExam) {
            EyeExamFormView(onSave: { exam in
                let saved = await DataStore.shared.addEyeExam(exam)
                await loadData()
                return saved
            })
        }
        .sheet(item: $editingExam) { exam in
            EyeExamFormView(existing: exam, onSave: { updated in
                let saved = await DataStore.shared.updateEyeExam(updated, replacing: exam)
                await loadData()
                return saved
            }, onDelete: {
                Task {
                    await DataStore.shared.removeEyeExam(id: exam.id)
                    await loadData()
                }
            })
        }
        .task {
            await healthKit.requestAuthorization()
            await loadData()
            await loadHealthKitData()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dataDidSync)) { _ in
            Task {
                await loadData()
                await loadHealthKitData()
            }
        }
    }

    // MARK: - Body Composition Section

    private var bodyCompositionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Body Composition")
                .font(.headline)
                .foregroundColor(.textPrimary)

            // Weight chart
            if !weightPoints.isEmpty {
                Chart(weightPoints) { point in
                    LineMark(
                        x: .value("Date", point.date),
                        y: .value("Weight", point.value)
                    )
                    .foregroundStyle(Color.accentColor)
                    .interpolationMethod(.catmullRom)
                    if weightPoints.count <= 90 {
                        PointMark(
                            x: .value("Date", point.date),
                            y: .value("Weight", point.value)
                        )
                        .foregroundStyle(Color.accentColor)
                        .symbolSize(20)
                    }
                }
                .chartYAxisLabel("lbs")
                .frame(height: Layout.chartFrameHeight)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Weight trend chart showing \(weightPoints.count) data points over time in pounds")
            } else {
                Text("No weight data available")
                    .font(.subheadline)
                    .foregroundColor(.textMuted)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            }

            // Latest values
            HStack(spacing: 16) {
                StatCell(label: "Weight", value: latestWeight.map { String(format: "%.1f lbs", $0) } ?? "—", date: weightDate)
                StatCell(label: "Body Fat", value: latestBodyFat.map { String(format: "%.1f%%", $0) } ?? "—", date: bodyFatDate)
                StatCell(label: "Lean Mass", value: latestLeanMass.map { String(format: "%.1f lbs", $0) } ?? "—")
            }

            // Manual entry toggle
            Button(action: { showingManualEntry.toggle() }) {
                HStack {
                    Image(systemName: "square.and.pencil")
                    Text(showingManualEntry ? "Hide Manual Entry" : "Add Manual Entry")
                }
                .font(.subheadline)
                .foregroundColor(.accentColor)
            }
            .disabled(weightSave == .saving)
            .accessibilityLabel(showingManualEntry ? "Hide manual weight entry form" : "Show manual weight entry form")

            if showingManualEntry {
                manualEntryForm
            }

            if !manualEntries.isEmpty {
                manualEntriesSection
            }
        }
        .padding()
        .cardStyle()
        .alert(
            "Delete Manual Entry",
            isPresented: Binding(
                get: { entryPendingDelete != nil },
                set: { if !$0 { entryPendingDelete = nil } }
            ),
            presenting: entryPendingDelete
        ) { entry in
            Button("Delete", role: .destructive) {
                deleteManualEntry(entry)
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("Delete the manual entry from \(DateFormatting.displayDate(entry.date))?")
        }
    }

    private var manualEntriesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(
                "Manual Entries (\(manualEntries.count))",
                isExpanded: $showingManualEntries
            ) {
                VStack(spacing: 0) {
                    ForEach(manualEntries) { entry in
                        manualEntryRow(entry)
                        if entry.id != manualEntries.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.subheadline)
            .foregroundColor(.textSecondary)

            if weightSave == .refused && !showingManualEntry {
                SaveRefusedNotice()
            }
        }
    }

    private func manualEntryRow(_ entry: BodyEntry) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(DateFormatting.displayDate(entry.date))
                    .font(.caption.bold())
                    .foregroundColor(.textPrimary)
                Text(Self.manualEntrySummary(entry))
                    .font(.caption)
                    .foregroundColor(.textSecondary)
                    .monospacedDigit()
            }
            Spacer()
            Button(role: .destructive) {
                entryPendingDelete = entry
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundColor(.danger)
                    .padding(6)
            }
            .buttonStyle(.borderless)
            .disabled(weightSave == .saving)
            .accessibilityLabel("Delete manual entry from \(DateFormatting.displayDate(entry.date))")
        }
        .padding(.vertical, 6)
    }

    nonisolated static func manualEntrySummary(_ entry: BodyEntry) -> String {
        var parts: [String] = []
        if let weight = entry.weightLbs, entry.weightFromHealthKit != true {
            parts.append(String(format: "%.1f lbs", weight))
        }
        if let fat = entry.bodyFatPct, entry.bodyFatFromHealthKit != true {
            parts.append(String(format: "%.1f%% fat", fat))
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    nonisolated static func validateManualMeasurements(weightText: String, bodyFatText: String, locale: Locale = .current) -> (weight: Double, fat: Double?)? {
        guard let weight = DecimalInput.parse(weightText, locale: locale), weight > 0 else { return nil }
        let trimmedFat = bodyFatText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedFat.isEmpty {
            return (weight, nil)
        }
        guard let fat = DecimalInput.parse(trimmedFat, locale: locale), (1.0...75.0).contains(fat) else { return nil }
        return (weight, fat)
    }

    nonisolated static func manualBodyEntries(from entries: [BodyEntry]) -> [BodyEntry] {
        entries
            .filter {
                ($0.weightLbs != nil && $0.weightFromHealthKit != true) ||
                ($0.bodyFatPct != nil && $0.bodyFatFromHealthKit != true)
            }
            .sorted { $0.date > $1.date }
    }

    private var manualMeasurements: (weight: Double, fat: Double?)? {
        Self.validateManualMeasurements(weightText: manualWeight, bodyFatText: manualBodyFat)
    }

    private var manualEntryForm: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Weight (lbs)")
                    .font(.subheadline)
                    .foregroundColor(.textSecondary)
                Spacer()
                TextField("0.0", text: $manualWeight)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .accessibilityLabel("Weight in pounds")
            }
            HStack {
                Text("Body Fat %")
                    .font(.subheadline)
                    .foregroundColor(.textSecondary)
                Spacer()
                TextField("optional", text: $manualBodyFat)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .accessibilityLabel("Body fat percentage, optional")
            }
            Button(action: saveManualEntry) {
                Text("Save Entry")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.accentColor)
                    .cornerRadius(8)
            }
            .disabled(manualMeasurements == nil)
            if weightSave == .refused { SaveRefusedNotice() }
        }
        .disabled(weightSave == .saving)
        .padding(12)
        .background(Color.bgInput)
        .cornerRadius(8)
    }

    // MARK: - Cardio Fitness Section

    @ViewBuilder
    private var cardioFitnessSection: some View {
        if latestVO2Max != nil || latestRestingHR != nil || latestHRV != nil {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text("Cardio Fitness")
                        .font(.headline)
                        .foregroundColor(.textPrimary)
                    CitationBadge(
                        ids: [
                            CitationLibrary.acsmGuidelines.id,
                            CitationLibrary.coleHrr1999.id,
                            CitationLibrary.kodamaFitness2009.id,
                        ],
                        claim: "VO2 Max thresholds, HR Recovery classification, and longevity impact"
                    )
                    Spacer()
                }

                // VO2 Max chart
                if !vo2MaxHistory.isEmpty {
                    Chart(vo2MaxHistory) { point in
                        LineMark(
                            x: .value("Date", point.date),
                            y: .value("VO2 Max", point.value)
                        )
                        .foregroundStyle(Color.accentColor)
                        .interpolationMethod(.catmullRom)
                        PointMark(
                            x: .value("Date", point.date),
                            y: .value("VO2 Max", point.value)
                        )
                        .foregroundStyle(Color.accentColor)
                        .symbolSize(20)
                    }
                    .chartYAxisLabel("mL/kg/min")
                    .frame(height: Layout.chartFrameHeight)
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("VO2 Max trend chart showing \(vo2MaxHistory.count) readings over time")
                }

                // Metric cards
                HStack(spacing: 12) {
                    if let vo2 = latestVO2Max {
                        cardioMetricCard(
                            label: "VO2 Max",
                            value: String(format: "%.1f", vo2),
                            unit: "mL/kg/min",
                            date: vo2MaxDate,
                            classification: CardioFitnessEngine.classifyVO2Max(vo2, age: userAge, sex: userSex).rawValue,
                            classificationColor: CardioFitnessEngine.classifyVO2Max(vo2, age: userAge, sex: userSex).color.semanticColor,
                            icon: CardioFitnessEngine.classifyVO2Max(vo2, age: userAge, sex: userSex).systemImage
                        )
                    }
                    if let rhr = latestRestingHR {
                        let zone = CardioFitnessEngine.classifyRestingHR(rhr)
                        cardioMetricCard(
                            label: "Resting HR",
                            value: String(format: "%.0f", rhr),
                            unit: "bpm",
                            date: restingHRDate,
                            classification: zone.rawValue,
                            classificationColor: zone.color.semanticColor,
                            icon: "heart.fill"
                        )
                    }
                    if let hrv = latestHRV {
                        let level = CardioFitnessEngine.classifyHRV(hrv, age: userAge)
                        cardioMetricCard(
                            label: "HRV",
                            value: String(format: "%.0f", hrv),
                            unit: "ms",
                            date: hrvDate,
                            classification: level.rawValue,
                            classificationColor: level.color.semanticColor,
                            icon: "waveform.path.ecg"
                        )
                    }
                }

                // HR Recovery card
                if let rec = latestCardioRecovery {
                    let level = CardioFitnessEngine.classifyRecovery(rec)
                    cardioMetricCard(
                        label: "HR Recovery",
                        value: String(format: "%.0f", rec),
                        unit: "bpm drop/1min",
                        date: cardioRecoveryDate,
                        classification: level.rawValue,
                        classificationColor: level.color.semanticColor,
                        icon: level.systemImage
                    )
                }

                // Longevity impact
                if let vo2 = latestVO2Max {
                    let impact = CardioFitnessEngine.vo2MaxLongevityImpact(vo2, age: userAge, sex: userSex)
                    HStack(spacing: 6) {
                        Image(systemName: impact >= 0 ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundColor(impact >= 0 ? .success : .danger)
                            .font(.caption)
                        Text("VO2 Max fitness level: \(impact >= 0 ? "+" : "")\(String(format: "%.1f", impact)) years estimated life expectancy impact")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("VO2 Max fitness impact: \(impact >= 0 ? "plus" : "minus") \(String(format: "%.1f", abs(impact))) years on life expectancy")
                }

                if let rec = latestCardioRecovery {
                    let recImpact = CardioFitnessEngine.recoveryLongevityImpact(rec)
                    HStack(spacing: 6) {
                        Image(systemName: recImpact >= 0 ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundColor(recImpact >= 0 ? .success : .danger)
                            .font(.caption)
                        Text("HR recovery \(String(format: "%.0f", rec)) bpm: \(recImpact >= 0 ? "+" : "")\(String(format: "%.1f", recImpact)) years estimated life expectancy impact")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    }
                }
            }
            .padding()
            .cardStyle()
        }
    }

    /// Leading-aligned metric card: an icon+label header, a bold value, and
    /// optional unit / classification / date lines. The icon and classification
    /// share `classificationColor`; `valueColor` tints the value independently.
    /// Used for cardio readings as well as the gait, mobility, and activity metrics.
    /// `accessibilityLabel` overrides the default value+unit spoken label — pass a
    /// fully spelled-out string when the abbreviated unit reads poorly via VoiceOver.
    private func cardioMetricCard(label: String, value: String, unit: String? = nil, date: Date? = nil, classification: String? = nil, classificationColor: Color, icon: String, valueColor: Color = .textPrimary, accessibilityLabel: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundColor(classificationColor)
                Text(label)
                    .font(.caption)
                    .foregroundColor(.textMuted)
            }
            Text(value)
                .font(.title3)
                .fontWeight(.bold)
                .foregroundColor(valueColor)
            if let unit {
                Text(unit)
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            if let classification {
                Text(classification)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(classificationColor)
            }
            if let date {
                Text(date.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel ?? "\(label): \(value)\(unit.map { " \($0)" } ?? "")\(classification.map { ", \($0)" } ?? "")")
    }

    // MARK: - BMI ↔ Breathing Disturbances Section

    /// Overlays weight-derived BMI against nightly breathing disturbances
    /// (apnea/hypopnea events per hour) to surface the obesity↔apnea link. BMI is
    /// reconstructed from the user's weigh-in history anchored on their stored
    /// BMI, since the app records a single BMI rather than a height.
    @ViewBuilder
    private var bmiBreathingSection: some View {
        // Need at least two paired nights for the overlay to read as a trend.
        if bmiBreathingPoints.count >= 2 {
            let chartData = bmiBreathingPoints.suffix(90)
            let avgBMI = chartData.map(\.bmi).reduce(0, +) / Double(chartData.count)
            let avgDisturbances = chartData.map(\.breathingDisturbances).reduce(0, +) / Double(chartData.count)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text("BMI + Breathing Disturbances")
                        .font(.headline)
                        .foregroundColor(.textPrimary)
                    CitationBadge(
                        ids: [
                            CitationLibrary.youngApnea2008.id,
                            CitationLibrary.whoBmi.id,
                        ],
                        claim: "Obesity as a risk factor for sleep-disordered breathing and its mortality impact"
                    )
                    Spacer()
                }

                Chart {
                    ForEach(Array(chartData), id: \.date) { item in
                        if let d = DateFormatting.dateFromString(item.date) {
                            LineMark(
                                x: .value("Date", d),
                                y: .value("BMI", item.bmi),
                                series: .value("Metric", "BMI")
                            )
                            .foregroundStyle(Color.accentColor)
                            .interpolationMethod(.catmullRom)
                            LineMark(
                                x: .value("Date", d),
                                y: .value("Events/hr", item.breathingDisturbances),
                                series: .value("Metric", "Breathing Disturbances")
                            )
                            .foregroundStyle(Color.warning)
                            .interpolationMethod(.catmullRom)
                        }
                    }
                }
                .chartForegroundStyleScale([
                    "BMI": Color.accentColor,
                    "Breathing Disturbances": Color.warning,
                ])
                .chartLegend(position: .top, alignment: .leading)
                .frame(height: Layout.chartFrameHeight)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("BMI and breathing disturbances chart over \(chartData.count) nights. Average BMI \(String(format: "%.1f", avgBMI)), average \(String(format: "%.1f", avgDisturbances)) breathing events per hour.")

                HStack(spacing: 12) {
                    cardioMetricCard(
                        label: "Avg BMI",
                        value: String(format: "%.1f", avgBMI),
                        classificationColor: .accentColor,
                        icon: "scalemass.fill"
                    )
                    cardioMetricCard(
                        label: "Avg Disturbances",
                        value: String(format: "%.1f", avgDisturbances),
                        unit: "events/hr",
                        classificationColor: .warning,
                        icon: "lungs.fill"
                    )
                }

                Text("Higher body-mass index is a leading risk factor for obstructive sleep apnea. BMI here is estimated from your weigh-in history anchored on your recorded BMI; overlaying it against nightly breathing disturbances can reveal whether body-composition changes track with disordered breathing.")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            .padding()
            .cardStyle()
        }
    }

    // MARK: - Exercise → Cardio Recovery Section

    /// Weekly training load (total exercise minutes) plotted against that week's
    /// average heart-rate recovery — a fitness-improvement feedback loop. Each
    /// point is one ISO week; weeks trending up and to the right mean more
    /// training is tracking with a faster (fitter) post-exercise heart-rate drop.
    @ViewBuilder
    private var exerciseCardioRecoverySection: some View {
        // Need at least three weeks for a scatter to read as a relationship
        // rather than a couple of incidental dots.
        if exerciseCardioRecoveryPoints.count >= 3 {
            let points = exerciseCardioRecoveryPoints.suffix(52) // ~one year of weeks
            let avgExercise = points.map(\.weekExerciseMinutes).reduce(0, +) / Double(points.count)
            let avgRecovery = points.map(\.avgCardioRecovery).reduce(0, +) / Double(points.count)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text("Exercise + Cardio Recovery")
                        .font(.headline)
                        .foregroundColor(.textPrimary)
                    CitationBadge(
                        ids: [
                            CitationLibrary.coleHrr1999.id,
                            CitationLibrary.acsmGuidelines.id,
                        ],
                        claim: "Heart-rate recovery after exercise as a marker of cardiorespiratory fitness and mortality risk"
                    )
                    Spacer()
                }

                Chart(Array(points), id: \.date) { item in
                    PointMark(
                        x: .value("Weekly Exercise (min)", item.weekExerciseMinutes),
                        y: .value("Avg Recovery (bpm)", item.avgCardioRecovery)
                    )
                    .foregroundStyle(Color.accentColor)
                    .symbolSize(60)
                }
                .chartXAxisLabel("Weekly exercise (min)")
                .chartYAxisLabel("Avg HR recovery (bpm)")
                .frame(height: Layout.chartFrameHeight)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Exercise and cardio recovery scatter over \(points.count) weeks. Average \(String(format: "%.0f", avgExercise)) exercise minutes per week and \(String(format: "%.0f", avgRecovery)) bpm average heart-rate recovery.")

                HStack(spacing: 12) {
                    cardioMetricCard(
                        label: "Avg Weekly Exercise",
                        value: String(format: "%.0f", avgExercise),
                        unit: "min/wk",
                        classificationColor: .accentColor,
                        icon: "figure.run"
                    )
                    cardioMetricCard(
                        label: "Avg HR Recovery",
                        value: String(format: "%.0f", avgRecovery),
                        unit: "bpm drop/1min",
                        classificationColor: .success,
                        icon: "heart.fill"
                    )
                }

                Text("A faster 1-minute heart-rate drop after exercise signals better cardiovascular fitness. Plotting each week's training load against its average recovery shows whether building exercise volume is tracking with fitness gains.")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            .padding()
            .cardStyle()
        }
    }

    // MARK: - Blood Pressure Section

    private var bloodPressureSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Blood Pressure")
                    .font(.headline)
                    .foregroundColor(.textPrimary)
                Spacer()
                Button(action: { showingBPEntry.toggle() }) {
                    Image(systemName: showingBPEntry ? "minus.circle.fill" : "plus.circle.fill")
                        .font(.title2)
                        .foregroundColor(.accentColor)
                }
                .disabled(pressureSave == .saving)
                .accessibilityLabel(showingBPEntry ? "Hide blood pressure entry" : "Add blood pressure reading")
            }

            if !bpHistory.isEmpty {
                Chart(bpHistory) { point in
                    LineMark(
                        x: .value("Date", point.date),
                        y: .value("Systolic", point.systolic)
                    )
                    .foregroundStyle(Color.danger)
                    .interpolationMethod(.catmullRom)
                    LineMark(
                        x: .value("Date", point.date),
                        y: .value("Diastolic", point.diastolic)
                    )
                    .foregroundStyle(Color.accentColor)
                    .interpolationMethod(.catmullRom)
                    if bpHistory.count <= 90 {
                        PointMark(
                            x: .value("Date", point.date),
                            y: .value("Systolic", point.systolic)
                        )
                        .foregroundStyle(Color.danger)
                        .symbolSize(20)
                        PointMark(
                            x: .value("Date", point.date),
                            y: .value("Diastolic", point.diastolic)
                        )
                        .foregroundStyle(Color.accentColor)
                        .symbolSize(20)
                    }
                }
                .chartYAxisLabel("mmHg")
                .frame(height: Layout.chartFrameHeight)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Blood pressure trend chart showing \(bpHistory.count) readings")
            }

            if let latest = bpHistory.last {
                let category = CardioFitnessEngine.classifyBP(systolic: latest.systolic, diastolic: latest.diastolic)
                cardioMetricCard(
                    label: "Latest Reading",
                    value: "\(Int(latest.systolic))/\(Int(latest.diastolic))",
                    unit: "mmHg",
                    date: latest.date,
                    classification: category.rawValue,
                    classificationColor: category.color.semanticColor,
                    icon: category.systemImage
                )

                let impact = CardioFitnessEngine.bpLongevityImpact(systolic: latest.systolic, diastolic: latest.diastolic)
                HStack(spacing: 6) {
                    Image(systemName: impact >= 0 ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                        .foregroundColor(impact >= 0 ? .success : .danger)
                        .font(.caption)
                    Text("Blood pressure \(Int(latest.systolic))/\(Int(latest.diastolic)): \(impact >= 0 ? "+" : "")\(String(format: "%.1f", impact)) years estimated life expectancy impact")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }
            }

            if bpHistory.isEmpty && !showingBPEntry {
                EmptyStateView(
                    icon: "heart.text.clipboard",
                    title: "No blood pressure data yet.",
                    subtitle: "Tap + to enter a reading or sync from Apple Health."
                )
            }

            if showingBPEntry {
                bpEntryForm
            }

            if !bpReadings.isEmpty {
                bpReadingsSection
            }
        }
        .padding()
        .cardStyle()
        .alert(
            "Delete Blood Pressure Reading",
            isPresented: Binding(
                get: { readingPendingDelete != nil },
                set: { if !$0 { readingPendingDelete = nil } }
            ),
            presenting: readingPendingDelete
        ) { reading in
            Button("Delete", role: .destructive) {
                deleteBPReading(reading)
            }
            Button("Cancel", role: .cancel) {}
        } message: { reading in
            Text("Delete the \(Self.readingValue(reading)) reading from \(Self.readingWhen(reading))?")
        }
    }

    private var bpReadingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(
                "Manual Readings (\(bpReadings.count))",
                isExpanded: $showingBPReadings
            ) {
                LazyVStack(spacing: 0) {
                    ForEach(bpReadings) { reading in
                        bpReadingRow(reading)
                        if reading.id != bpReadings.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.subheadline)
            .foregroundColor(.textSecondary)

            if pressureSave == .refused && !showingBPEntry {
                SaveRefusedNotice()
            }
        }
    }

    private func bpReadingRow(_ reading: BloodPressureReading) -> some View {
        let value = Self.readingValue(reading)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.readingWhen(reading))
                    .font(.caption.bold())
                    .foregroundColor(.textPrimary)
                Text(value)
                    .font(.caption)
                    .foregroundColor(.textSecondary)
                    .monospacedDigit()
            }
            Spacer()
            Button(role: .destructive) {
                readingPendingDelete = reading
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundColor(.danger)
                    .padding(6)
            }
            .buttonStyle(.borderless)
            .disabled(pressureSave == .saving)
            .accessibilityLabel("Delete reading \(value) from \(Self.readingWhen(reading))")
        }
        .padding(.vertical, 6)
    }

    // A file from elsewhere can hold values that do not fit in an Int.
    private static func readingValue(_ reading: BloodPressureReading) -> String {
        String(format: "%.0f/%.0f mmHg", reading.systolic, reading.diastolic)
    }

    private static func readingWhen(_ reading: BloodPressureReading) -> String {
        let day = DateFormatting.displayDate(reading.date)
        guard reading.time != nil, let timestamp = reading.timestamp else { return day }
        return "\(day), \(timestamp.formatted(date: .omitted, time: .shortened))"
    }

    private var manualPressure: (systolic: Double, diastolic: Double)? {
        guard let systolic = Double(manualBPSystolic),
              let diastolic = Double(manualBPDiastolic),
              Int(exactly: systolic.rounded(.towardZero)) != nil,
              Int(exactly: diastolic.rounded(.towardZero)) != nil else { return nil }
        return (systolic, diastolic)
    }

    private var bpEntryForm: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Systolic (top)")
                    .font(.subheadline)
                    .foregroundColor(.textSecondary)
                Spacer()
                TextField("120", text: $manualBPSystolic)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .accessibilityLabel("Systolic pressure")
            }
            HStack {
                Text("Diastolic (bottom)")
                    .font(.subheadline)
                    .foregroundColor(.textSecondary)
                Spacer()
                TextField("80", text: $manualBPDiastolic)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .accessibilityLabel("Diastolic pressure")
            }
            Button(action: saveBPEntry) {
                Text("Save Reading")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.accentColor)
                    .cornerRadius(8)
            }
            .disabled(manualPressure == nil)
            if pressureSave == .refused { SaveRefusedNotice() }
        }
        .disabled(pressureSave == .saving)
        .padding(12)
        .background(Color.bgInput)
        .cornerRadius(8)
    }

    // MARK: - Gait & Mobility Section

    @ViewBuilder
    private var gaitSection: some View {
        if let gait = gaitSummary, (gait.avgWalkingSpeed != nil || gait.avgWalkingDistance != nil) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text("Gait & Mobility")
                        .font(.headline)
                        .foregroundColor(.textPrimary)
                    CitationBadge(
                        ids: [
                            CitationLibrary.studenskiGait2011.id,
                            CitationLibrary.hausdorffFalls2001.id,
                        ],
                        claim: "Walking speed as a predictor of mortality; gait variability and fall risk"
                    )
                    Spacer()
                }

                HStack(spacing: 12) {
                    if let speed = gait.avgWalkingSpeed, let level = gait.speedLevel {
                        cardioMetricCard(
                            label: "Walk Speed",
                            value: String(format: "%.2f", speed),
                            unit: "m/s",
                            classification: level.rawValue,
                            classificationColor: level.color.semanticColor,
                            icon: level.systemImage,
                            accessibilityLabel: "Walking speed: \(String(format: "%.2f", speed)) meters per second, \(level.rawValue)"
                        )
                    }

                    if let dist = gait.avgWalkingDistance {
                        cardioMetricCard(
                            label: "Daily Distance",
                            value: String(format: "%.1f", dist),
                            unit: "km avg",
                            classificationColor: .accentColor,
                            icon: "figure.walk",
                            accessibilityLabel: "Daily walking distance: \(String(format: "%.1f", dist)) kilometers average"
                        )
                    }

                    cardioMetricCard(
                        label: "Fall Risk",
                        value: gait.fallRisk.rawValue,
                        unit: gait.avgAsymmetry.map { String(format: "%.1f%% asym", $0) },
                        classificationColor: gait.fallRisk.color.semanticColor,
                        icon: "exclamationmark.shield",
                        valueColor: gait.fallRisk.color.semanticColor,
                        accessibilityLabel: "Fall risk: \(gait.fallRisk.rawValue)\(gait.avgAsymmetry.map { String(format: ", %.1f percent asymmetry", $0) } ?? "")"
                    )
                }

                // Longevity impact
                if let years = gait.longevityYears {
                    HStack(spacing: 6) {
                        Image(systemName: years >= 0 ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundColor(years >= 0 ? .success : .danger)
                            .font(.caption)
                        Text("Walking speed: \(years >= 0 ? "+" : "")\(String(format: "%.1f", years)) years estimated life expectancy impact")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    }

                    Text("Source: Studenski et al., JAMA 2011 — walking speed as predictor of survival")
                        .font(.caption2)
                        .foregroundColor(.textMuted)
                }
            }
            .padding()
            .cardStyle()
        }
    }

    // MARK: - Functional Age Section

    @ViewBuilder
    private var functionalAgeSection: some View {
        if let fa = functionalAge {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text("Functional Age")
                        .font(.headline)
                        .foregroundColor(.textPrimary)
                    CitationBadge(
                        ids: [
                            CitationLibrary.bohannonGaitNorms2011.id,
                            CitationLibrary.studenskiGait2011.id,
                        ],
                        claim: "Age-normative gait and stair speed inverted to estimate functional age"
                    )
                    Spacer()
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(format: "%.0f", fa.functionalAge))
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .foregroundColor(fa.level.color.semanticColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("functional years")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                        HStack(spacing: 4) {
                            Image(systemName: fa.level.systemImage)
                                .font(.caption)
                            Text(fa.level.rawValue)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(fa.level.color.semanticColor)
                    }
                    Spacer()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(functionalAgeAccessibilityLabel(fa))

                Text(functionalAgeGapDescription(fa))
                    .font(.subheadline)
                    .foregroundColor(.textSecondary)

                // What's driving the number — per-signal breakdown vs. age norms.
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("What's driving this")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.textSecondary)
                    ForEach(fa.components, id: \.kind) { component in
                        functionalAgeComponentRow(component, age: fa.chronologicalAge)
                    }
                    if fa.asymmetryAdjustment != 0 {
                        functionalAgeAsymmetryRow(fa.asymmetryAdjustment)
                    }
                }

                if let guidance = functionalAgeGuidance(fa) {
                    Text(guidance)
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }

                if fa.componentCount < 2 {
                    Text("Estimate based on a single mobility signal — add stair or walking-speed data for a more reliable read.")
                        .font(.caption2)
                        .foregroundColor(.textMuted)
                }

                Text("Estimated from your everyday (free-living) walking and stair speed from Apple Health, compared against age norms (Bohannon 2011; Studenski 2011) and adjusted for gait asymmetry. This is a mobility estimate — not the same as a biological or epigenetic (DNA-methylation) age test, and not a clinical measure.")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            .padding()
            .cardStyle()
        }
    }

    private func functionalAgeGapDescription(_ fa: FunctionalAgeEngine.FunctionalAgeSummary) -> String {
        let years = abs(fa.gapYears)
        let chrono = fa.chronologicalAge
        // Key the wording off the same bucket the badge shows, so "On Par" never
        // pairs with a "2 years older" sentence.
        if fa.level == .onPar {
            return "On par with your chronological age (\(chrono))."
        }
        let direction = fa.gapYears < 0 ? "younger" : "older"
        return String(format: "About %.0f years %@ than your chronological age (%d).", years, direction, chrono)
    }

    /// One breakdown row: a mobility signal, its measured-vs-expected speed, and the
    /// years it contributes (older/younger/on par).
    @ViewBuilder
    private func functionalAgeComponentRow(
        _ component: FunctionalAgeEngine.Component,
        age: Int
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(component.kind.rawValue)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.textPrimary)
                Text(String(format: "%.2f m/s · ~%.2f expected at %d", component.measured, component.expected, age))
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            Spacer()
            functionalAgeGapChip(component.gapYears)
        }
    }

    @ViewBuilder
    private func functionalAgeAsymmetryRow(_ adjustment: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Gait asymmetry")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.textPrimary)
                Text(adjustment > 0 ? "Uneven gait adds years" : "Even gait trims years")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            Spacer()
            functionalAgeGapChip(adjustment)
        }
    }

    /// Color-coded "+N yr / on par / −N yr" chip shared by the breakdown rows.
    @ViewBuilder
    private func functionalAgeGapChip(_ gapYears: Double) -> some View {
        let rounded = gapYears.rounded()
        let (label, colorName): (String, String) = {
            if rounded >= 1 { return (String(format: "+%.0f yr", rounded), "orange") }
            if rounded <= -1 { return (String(format: "%.0f yr", rounded), "blue") }
            return ("on par", "gray")
        }()
        Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundColor(colorName == "gray" ? .textSecondary : colorName.semanticColor)
    }

    /// Actionable hint keyed off the signal driving the estimate older, if any.
    private func functionalAgeGuidance(_ fa: FunctionalAgeEngine.FunctionalAgeSummary) -> String? {
        guard let driver = fa.primaryDriver, driver.gapYears >= 3 else { return nil }
        switch driver.kind {
        case .walkingSpeed:
            return "Walking speed is the biggest factor here. Regular brisk walking and lower-body strength work (squats, sit-to-stands) tend to raise it over time."
        case .stairSpeed:
            return "Stair speed is the biggest factor here. Stair climbing and leg-power exercises tend to improve it over time."
        }
    }

    private func functionalAgeAccessibilityLabel(_ fa: FunctionalAgeEngine.FunctionalAgeSummary) -> String {
        let years = abs(fa.gapYears)
        let base = String(format: "Functional age: %.0f years, %@", fa.functionalAge, fa.level.rawValue)
        if fa.level == .onPar {
            return base + ", on par with your chronological age of \(fa.chronologicalAge)"
        }
        let direction = fa.gapYears < 0 ? "younger" : "older"
        return base + String(format: ", about %.0f years %@ than your chronological age of %d", years, direction, fa.chronologicalAge)
    }

    // MARK: - Activity Metrics Section

    @ViewBuilder
    private var activitySection: some View {
        if latestStandMinutes != nil || latestBasalEnergy != nil || latestDaylightMinutes != nil {
            VStack(alignment: .leading, spacing: 12) {
                Text("Activity & Environment")
                    .font(.headline)
                    .foregroundColor(.textPrimary)

                HStack(spacing: 12) {
                    if let stand = latestStandMinutes {
                        cardioMetricCard(
                            label: "Stand Time",
                            value: String(format: "%.0f", stand),
                            unit: "min/day avg",
                            classificationColor: .accentColor,
                            icon: "figure.stand",
                            accessibilityLabel: "Stand time: \(String(format: "%.0f", stand)) minutes per day average"
                        )
                    }

                    if let basal = latestBasalEnergy {
                        cardioMetricCard(
                            label: "Basal Energy",
                            value: String(format: "%.0f", basal),
                            unit: "kcal/day",
                            classificationColor: .orange,
                            icon: "flame",
                            accessibilityLabel: "Basal energy: \(String(format: "%.0f", basal)) kilocalories per day"
                        )
                    }

                    if let daylight = latestDaylightMinutes {
                        cardioMetricCard(
                            label: "Daylight",
                            value: String(format: "%.0f", daylight),
                            unit: "min/day avg",
                            classificationColor: .yellow,
                            icon: "sun.max.fill",
                            valueColor: daylight >= 30 ? .success : .warning,
                            accessibilityLabel: "Daylight exposure: \(String(format: "%.0f", daylight)) minutes per day average, \(daylight >= 30 ? "meeting" : "below") recommended 30 minutes"
                        )
                    }
                }

                if latestDaylightMinutes != nil {
                    Text("Aim for 30+ minutes of outdoor daylight daily for circadian regulation, vitamin D synthesis, and mood support.")
                        .font(.caption2)
                        .foregroundColor(.textMuted)
                }
            }
            .padding()
            .cardStyle()
        }
    }

    // MARK: - Eye Prescriptions Section

    private var eyePrescriptionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Eye Prescriptions (\(eyeExams.count))")
                    .font(.headline)
                    .foregroundColor(.textPrimary)
                Spacer()
                Button(action: { showingAddExam = true }) {
                    Image(systemName: "plus.circle.fill")
                        .font(.title2)
                        .foregroundColor(.accentColor)
                }
                .accessibilityLabel("Add eye exam")
            }

            if eyeExams.isEmpty {
                EmptyStateView(
                    icon: "eye",
                    title: "No eye exams recorded yet.",
                    subtitle: "Tap + to add your first exam."
                )
            } else {
                eyeExamTable
            }
        }
        .padding()
        .cardStyle()
    }

    private var eyeExamTable: some View {
        VStack(spacing: 0) {
            ForEach(sortedEyeExams) { exam in
                eyeExamRow(exam)
                if exam.id != sortedEyeExams.last?.id {
                    Divider()
                }
            }
        }
    }

    private func eyeExamRow(_ exam: EyeExam) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DateFormatting.displayDate(exam.date))
                .font(.caption.bold())
                .foregroundColor(.textPrimary)

            HStack(spacing: 8) {
                eyeExamEyeBlock(
                    label: "L",
                    sph: exam.leftSphere,
                    cyl: exam.leftCylinder,
                    axis: exam.leftAxis
                )
                eyeExamEyeBlock(
                    label: "R",
                    sph: exam.rightSphere,
                    cyl: exam.rightCylinder,
                    axis: exam.rightAxis
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { editingExam = exam }
        .contextMenu {
            Button(action: { editingExam = exam }) {
                Label("Edit", systemImage: "pencil")
            }
            Button(role: .destructive, action: {
                Task {
                    await DataStore.shared.removeEyeExam(id: exam.id)
                    await loadData()
                }
            }) {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func eyeExamEyeBlock(label: String, sph: Double?, cyl: Double?, axis: Int?) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2.bold())
                .foregroundColor(.accentColor)
                .frame(width: 12, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                eyeExamMetricLine(name: "SPH", value: formatSphere(sph))
                eyeExamMetricLine(name: "CYL", value: formatSphere(cyl))
                eyeExamMetricLine(name: "AXIS", value: formatAxis(axis))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func eyeExamMetricLine(name: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(name)
                .font(.caption2)
                .foregroundColor(.textMuted)
            Spacer(minLength: 2)
            Text(value)
                .font(.caption)
                .foregroundColor(.textPrimary)
                .monospacedDigit()
        }
    }

    // MARK: - Formatting

    private func formatSphere(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%+.2f", value)
    }

    private func formatAxis(_ value: Int?) -> String {
        guard let value else { return "—" }
        return "\(value)\u{00B0}"
    }

    // MARK: - Data Loading

    private func loadData() async {
        let data = await DataStore.shared.getData()
        eyeExams = data.eyeExams
        sortedEyeExams = data.eyeExams.sorted(by: { $0.date > $1.date })
        manualEntries = Self.manualBodyEntries(from: data.bodyEntries)
        bpHistory = CardioFitnessEngine.bloodPressureSeries(metrics: data.healthMetrics,
                                                            readings: data.bloodPressureReadings)
        bpReadings = BloodPressureReading.chronological(data.bloodPressureReadings).reversed()
        userSex = data.profile.biologicalSex
        userAge = 0
        if let birthStr = data.profile.birthDate,
           let birthDate = DateFormatting.dateFromString(birthStr) {
            userAge = Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year ?? 0
        }
        isLoading = false
    }

    private func loadHealthKitData() async {
        // Weight history for chart (last 365 days)
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -365, to: end) ?? end

        // Run all HealthKit queries in parallel
        async let weightData = healthKit.dailyStats(
            for: .bodyMass,
            unit: .pound(),
            aggregation: .average,
            from: start,
            to: end
        )
        async let latestWeightResult = healthKit.latestValue(for: .bodyMass, unit: .pound())
        async let latestFatResult = healthKit.latestValue(for: .bodyFatPercentage, unit: .percent())
        async let latestLeanResult = healthKit.latestValue(for: .leanBodyMass, unit: .pound())

        // Cardio fitness queries
        async let vo2Result = healthKit.latestValue(for: .vo2Max, unit: HKUnit(from: "ml/kg*min"))
        async let rhrResult = healthKit.latestValue(for: .restingHeartRate, unit: HKUnit.count().unitDivided(by: .minute()))
        async let hrvResult = healthKit.latestValue(for: .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli))
        async let vo2History = healthKit.dailyStats(
            for: .vo2Max,
            unit: HKUnit(from: "ml/kg*min"),
            aggregation: .average,
            from: start,
            to: end
        )

        let (wd, lw, lf, ll, vo2, rhr, hrv, vo2h) = await (weightData, latestWeightResult, latestFatResult, latestLeanResult, vo2Result, rhrResult, hrvResult, vo2History)

        // Cardio recovery
        if let rec = await healthKit.latestValue(for: .heartRateRecoveryOneMinute, unit: .count().unitDivided(by: .minute())) {
            latestCardioRecovery = rec.value
            cardioRecoveryDate = rec.date
        }

        let data = await DataStore.shared.getData()
        let weight = BodyEntry.latest(in: data.bodyEntries, value: \.weightLbs,
                                      imported: \.weightFromHealthKit, live: lw)
        let fat = BodyEntry.latest(in: data.bodyEntries, value: \.bodyFatPct,
                                   imported: \.bodyFatFromHealthKit,
                                   live: lf.map { ($0.value * 100, $0.date) })
        latestWeight = weight?.value
        weightDate = weight?.date
        latestBodyFat = fat?.value
        bodyFatDate = fat?.date
        latestLeanMass = ll?.value

        // Fill gaps in the HealthKit series and include manually logged days
        // even when HealthKit returned readings for part of the chart.
        let firstChartDay = Calendar.current.startOfDay(for: start)
        let liveDays = Set(wd.map { DateFormatting.dateString($0.date) })
        let manualDays = Set(data.bodyEntries.filter { $0.weightLbs != nil && $0.weightFromHealthKit != true }.map(\.date))
        let livePoints = wd.compactMap { sample -> WeightPoint? in
            guard !manualDays.contains(DateFormatting.dateString(sample.date)) else { return nil }
            return WeightPoint(date: sample.date, value: sample.value)
        }
        let storedPoints = data.bodyEntries.compactMap { entry -> WeightPoint? in
            guard let w = entry.weightLbs, let d = DateFormatting.dateFromString(entry.date),
                  wd.isEmpty || d >= firstChartDay else { return nil }
            if entry.weightFromHealthKit == true && (liveDays.contains(entry.date) || manualDays.contains(entry.date)) {
                return nil
            }
            return WeightPoint(date: d, value: w)
        }
        weightPoints = (livePoints + storedPoints).sorted { $0.date < $1.date }

        if weightPoints.isEmpty, let w = latestWeight, let d = weightDate {
            weightPoints = [WeightPoint(date: d, value: w)]
        }

        if latestLeanMass == nil, let w = latestWeight, let bf = latestBodyFat {
            latestLeanMass = w * (1 - bf / 100)
        }

        // Cardio fitness
        if let v = vo2 {
            latestVO2Max = v.value
            vo2MaxDate = v.date
        }
        if let r = rhr {
            latestRestingHR = r.value
            restingHRDate = r.date
        }
        if let h = hrv {
            latestHRV = h.value
            hrvDate = h.date
        }
        vo2MaxHistory = vo2h.map { CardioPoint(date: $0.date, value: $0.value) }

        // Gait/activity from stored health metrics
        let metricsByDateDesc = data.healthMetrics.sorted { $0.date > $1.date }

        // BMI ↔ breathing disturbances: reconstruct BMI from weigh-in history,
        // anchored on the stored BMI + latest weight, and pair with each night.
        bmiBreathingPoints = CorrelationEngine.bmiBreathingCorrelation(
            bodyEntries: data.bodyEntries,
            healthMetrics: data.healthMetrics,
            referenceBMI: data.profile.lifestyle.bmi,
            referenceWeightLbs: latestWeight
        )

        // Exercise ↔ cardio recovery: weekly training load vs that week's average
        // heart-rate recovery, a fitness-improvement feedback loop.
        exerciseCardioRecoveryPoints = CorrelationEngine.exerciseCardioRecoveryCorrelation(
            healthMetrics: data.healthMetrics
        )

        let recentMetrics = metricsByDateDesc.prefix(30)
        gaitSummary = GaitEngine.summarize(metrics: Array(recentMetrics), age: userAge)
        functionalAge = FunctionalAgeEngine.summarize(metrics: Array(recentMetrics), age: userAge)

        // Latest averages for activity section
        latestStandMinutes = recentMetrics.compactAverage(\.standMinutes)
        latestBasalEnergy = recentMetrics.compactAverage(\.basalEnergy)
        latestDaylightMinutes = recentMetrics.compactAverage(\.daylightMinutes)
    }

    private func saveManualEntry() {
        guard weightSave != .saving, let measurements = manualMeasurements else { return }
        let date = Date()
        let entry = BodyEntry(date: DateFormatting.dateString(date), weightLbs: measurements.weight,
                              bodyFatPct: measurements.fat)
        weightSave = .saving
        Task {
            guard await DataStore.shared.addBodyEntry(entry) else {
                weightSave = .refused
                return
            }
            weightPoints.append(WeightPoint(date: date, value: measurements.weight))
            latestWeight = measurements.weight
            weightDate = date
            if let fat = measurements.fat {
                latestBodyFat = fat
                bodyFatDate = date
            }
            latestLeanMass = latestBodyFat.map { measurements.weight * (1 - $0 / 100) }
            manualWeight = ""
            manualBodyFat = ""
            showingManualEntry = false
            await loadData()
            await loadHealthKitData()
            weightSave = .idle
        }
    }

    private func deleteManualEntry(_ entry: BodyEntry) {
        guard weightSave != .saving else { return }
        weightSave = .saving
        Task {
            guard await DataStore.shared.removeBodyEntry(id: entry.id, manualOnly: true) else {
                weightSave = .refused
                return
            }
            await loadData()
            await loadHealthKitData()
            weightSave = .idle
        }
    }

    private func saveBPEntry() {
        guard pressureSave != .saving, let pressure = manualPressure else { return }
        let date = Date()
        let reading = BloodPressureReading(
            date: DateFormatting.dateString(date),
            time: BloodPressureReading.timeString(date),
            systolic: pressure.systolic,
            diastolic: pressure.diastolic
        )
        pressureSave = .saving
        Task {
            guard await DataStore.shared.addBloodPressureReading(reading) else {
                pressureSave = .refused
                return
            }
            await loadData()
            manualBPSystolic = ""
            manualBPDiastolic = ""
            showingBPEntry = false
            pressureSave = .idle
        }
    }

    private func deleteBPReading(_ reading: BloodPressureReading) {
        guard pressureSave != .saving else { return }
        pressureSave = .saving
        Task {
            guard await DataStore.shared.removeBloodPressureReading(id: reading.id) else {
                pressureSave = .refused
                return
            }
            await loadData()
            pressureSave = .idle
        }
    }
}

// MARK: - Eye Exam Form

struct EyeExamFormView: View {
    let existing: EyeExam?
    let onSave: (EyeExam) async -> Bool
    let onDelete: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var examDate: Date
    @State private var leftSphere: String
    @State private var leftCylinder: String
    @State private var leftAxis: String
    @State private var rightSphere: String
    @State private var rightCylinder: String
    @State private var rightAxis: String
    @State private var showDeleteConfirm = false
    @State private var isSaving = false
    @State private var saveRefused = false
    @FocusState private var focusedField: EyeField?

    enum EyeField {
        case leftSphere, leftCylinder, rightSphere, rightCylinder, leftAxis, rightAxis
        var isSigned: Bool {
            switch self {
            case .leftAxis, .rightAxis: false
            default: true
            }
        }
    }

    init(existing: EyeExam? = nil, onSave: @escaping (EyeExam) async -> Bool, onDelete: (() -> Void)? = nil) {
        self.existing = existing
        self.onSave = onSave
        self.onDelete = onDelete

        let date: Date
        if let existing, let d = DateFormatting.dateFromString( existing.date) {
            date = d
        } else {
            date = Date()
        }

        _examDate = State(initialValue: date)
        _leftSphere = State(initialValue: existing?.leftSphere.map { DecimalInput.format($0) } ?? "")
        _leftCylinder = State(initialValue: existing?.leftCylinder.map { DecimalInput.format($0) } ?? "")
        _leftAxis = State(initialValue: existing?.leftAxis.map { String($0) } ?? "")
        _rightSphere = State(initialValue: existing?.rightSphere.map { DecimalInput.format($0) } ?? "")
        _rightCylinder = State(initialValue: existing?.rightCylinder.map { DecimalInput.format($0) } ?? "")
        _rightAxis = State(initialValue: existing?.rightAxis.map { String($0) } ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if exam == nil {
                    Text("Fix invalid values before saving.")
                        .font(.caption)
                        .foregroundColor(.danger)
                }

                Section("Exam Date") {
                    DatePicker("Date", selection: $examDate, displayedComponents: .date)
                        .datePickerStyle(.compact)
                }

                Section("Left Eye (OS)") {
                    fieldRow("SPH (Sphere)", text: $leftSphere, field: .leftSphere)
                    fieldRow("CYL (Cylinder)", text: $leftCylinder, field: .leftCylinder)
                    fieldRow("AXIS", text: $leftAxis, field: .leftAxis)
                }

                Section("Right Eye (OD)") {
                    fieldRow("SPH (Sphere)", text: $rightSphere, field: .rightSphere)
                    fieldRow("CYL (Cylinder)", text: $rightCylinder, field: .rightCylinder)
                    fieldRow("AXIS", text: $rightAxis, field: .rightAxis)
                }

                if onDelete != nil {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Label("Delete Eye Exam", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .macGroupedFormStyle()
            .navigationTitle(existing == nil ? "Add Eye Exam" : "Edit Eye Exam")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveExam() }
                        .disabled(isSaving || exam == nil)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if let field = focusedField, field.isSigned {
                        Button("+/−") { toggleSign(for: field) }
                    }
                    Spacer()
                }
            }
            .macSheetFrame(minHeight: 480, idealHeight: 560)
            .saveRefusedNotice(saveRefused)
            .alert("Delete Eye Exam", isPresented: $showDeleteConfirm) {
                Button("Delete", role: .destructive) {
                    onDelete?()
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Are you sure you want to delete this eye exam?")
            }
        }
    }

    private func fieldRow(_ label: String, text: Binding<String>, field: EyeField) -> some View {
        HStack {
            Text(label)
                .foregroundColor(.textPrimary)
            Spacer()
            TextField("—", text: text)
                .keyboardType(field.isSigned ? .decimalPad : .numberPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
                .focused($focusedField, equals: field)
        }
    }

    private func toggleSign(for field: EyeField) {
        let binding: Binding<String>
        switch field {
        case .leftSphere: binding = $leftSphere
        case .leftCylinder: binding = $leftCylinder
        case .rightSphere: binding = $rightSphere
        case .rightCylinder: binding = $rightCylinder
        case .leftAxis, .rightAxis: return
        }
        if binding.wrappedValue.hasPrefix("-") {
            binding.wrappedValue = String(binding.wrappedValue.dropFirst())
        } else if !binding.wrappedValue.isEmpty {
            binding.wrappedValue = "-" + binding.wrappedValue
        }
    }

    /// Nil when a non-empty field cannot be parsed, so that saving never
    /// replaces a value with nothing.
    nonisolated static func makeExam(
        id: UUID, date: String,
        leftSphere: String, leftCylinder: String, leftAxis: String,
        rightSphere: String, rightCylinder: String, rightAxis: String,
        locale: Locale = .current
    ) -> EyeExam? {
        let powers = [leftSphere, leftCylinder, rightSphere, rightCylinder]
        let axes = [leftAxis, rightAxis].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !powers.contains(where: { DecimalInput.isInvalid($0, locale: locale) }),
              axes.allSatisfy({ $0.isEmpty || Int($0) != nil }) else { return nil }
        return EyeExam(
            id: id,
            date: date,
            leftSphere: DecimalInput.parse(leftSphere, locale: locale),
            leftCylinder: DecimalInput.parse(leftCylinder, locale: locale),
            leftAxis: Int(axes[0]),
            rightSphere: DecimalInput.parse(rightSphere, locale: locale),
            rightCylinder: DecimalInput.parse(rightCylinder, locale: locale),
            rightAxis: Int(axes[1])
        )
    }

    private var exam: EyeExam? {
        Self.makeExam(
            id: existing?.id ?? UUID(), date: DateFormatting.dateString(examDate),
            leftSphere: leftSphere, leftCylinder: leftCylinder, leftAxis: leftAxis,
            rightSphere: rightSphere, rightCylinder: rightCylinder, rightAxis: rightAxis
        )
    }

    private func saveExam() {
        guard let exam else { return }
        commitSheetSave(saving: $isSaving, refused: $saveRefused, dismiss: dismiss) { await onSave(exam) }
    }
}
