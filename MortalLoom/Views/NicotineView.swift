import SwiftUI
import Charts

// MARK: - NicotineView

/// Nicotine tracker tab: quick-add, stats, consumption + heart-rate correlation
/// charts, custom logging, and history. Owns only nicotine state.
struct NicotineView: View {
    @State private var nicotineEntries: [NicotineEntry] = []
    @State private var nicotinePresets: [NicotinePreset] = []

    @State private var heartRateModel: NicotineHRCorrelation? = nil
    @State private var cardioRecoveryPoints: [CorrelationEngine.NicotineCardioRecoveryDataPoint] = []

    // Form
    @State private var nicoProduct = ""
    @State private var nicoMgPerUnit = ""
    @State private var nicoCount = "1"
    @State private var nicoDate = Date()

    // Edit sheet
    @State private var showNicotinePresetManager = false

    @State private var toastMessage: String?
    @State private var editingNicotine: NicotineEntry?

    var body: some View {
        VStack(spacing: 16) {
            nicotineQuickAdd
            nicotineStatsBar
            nicotineChart
            nicotineHeartRateCorrelation
            nicotineCardioRecoveryCorrelation
            nicotineCustomForm
            nicotineHistory
        }
        .padding()
        .task { await loadData() }
        .onReceive(NotificationCenter.default.publisher(for: .dataDidSync)) { _ in
            Task { await loadData() }
        }
        .sheet(item: $editingNicotine) { entry in
            NicotineEditSheet(entry: entry) { updated in
                let saved = await DataStore.shared.updateNicotineEntry(updated, replacing: entry)
                await loadData()
                return saved
            } onDelete: {
                await DataStore.shared.removeNicotineEntry(id: entry.id)
                await loadData()
            }
        }
        .sheet(isPresented: $showNicotinePresetManager) {
            NicotinePresetManagerView(presets: $nicotinePresets, onSave: { newPresets in
                Task { await DataStore.shared.setNicotinePresets(newPresets) }
            })
        }
        .toast($toastMessage)
    }

    // MARK: - Data Loading

    private func loadData() async {
        let data = await DataStore.shared.getData()
        nicotineEntries = data.nicotineEntries
        nicotinePresets = data.nicotinePresets
        heartRateModel = CorrelationEngine.nicotineHeartRateCorrelation(
            entries: data.nicotineEntries,
            healthMetrics: data.healthMetrics
        )
        cardioRecoveryPoints = CorrelationEngine.nicotineCardioRecoveryCorrelation(
            entries: data.nicotineEntries,
            healthMetrics: data.healthMetrics
        )
    }

    // MARK: Nicotine Stats

    private var nicotineStatsBar: some View {
        let today = substanceTodayString()
        let todayMg = nicotineEntries.filter { $0.date == today }.reduce(0.0) { $0 + $1.totalMg }
        let avg7 = SubstanceEngine.rollingAverageMg(entries: nicotineEntries, days: 7)
        let avg30 = SubstanceEngine.rollingAverageMg(entries: nicotineEntries, days: 30)
        let weeklyTotal = SubstanceEngine.weeklyTotalMg(entries: nicotineEntries)
        let allTimeAvg = SubstanceEngine.allTimeAverageMg(entries: nicotineEntries)

        return VStack(spacing: 12) {
            HStack(spacing: 0) {
                substanceStatItem(label: "Today", value: String(format: "%.1fmg", todayMg))
                Divider().frame(height: 40)
                substanceStatItem(label: "7d Avg", value: String(format: "%.1fmg", avg7))
                Divider().frame(height: 40)
                substanceStatItem(label: "30d Avg", value: String(format: "%.1fmg", avg30))
            }

            HStack(spacing: 0) {
                substanceStatItem(label: "Weekly", value: String(format: "%.1fmg", weeklyTotal))
                Divider().frame(height: 40)
                substanceStatItem(label: "All-time Avg", value: String(format: "%.1fmg", allTimeAvg))
                Divider().frame(height: 40)
                substanceStatItem(label: "", value: "")  // Placeholder for symmetry
            }
        }
        .padding()
        .cardStyle()
    }

    // MARK: Nicotine Chart

    private var nicotineChart: some View {
        let days = last30DayStrings()
        let dailyData: [DailyAmount] = days.map { day in
            let mg = nicotineEntries.filter { $0.date == day }.reduce(0.0) { $0 + $1.totalMg }
            return DailyAmount(date: day, amount: mg)
        }

        return DailyBarChartCard(
            title: "Daily Nicotine (30 days)",
            data: dailyData,
            barValueLabel: "mg",
            yAxisLabel: "mg",
            color: .warning,
            accessibilityLabel: "Daily nicotine consumption chart showing milligrams over the last 30 days"
        )
    }

    // MARK: Nicotine + Heart Rate Correlation

    @ViewBuilder
    private var nicotineHeartRateCorrelation: some View {
        if let model = heartRateModel, model.hasData {
            let correlationData = model.correlationData
            let highLabel = model.highLabel
            let lowLabel = model.lowLabel
            let avgHigh = model.avgHigh
            let avgLow = model.avgLow

            VStack(alignment: .leading, spacing: 8) {
                Text("Nicotine + Heart Rate Correlation")
                    .font(.headline)
                    .foregroundColor(.textPrimary)

                Chart {
                    ForEach(correlationData, id: \.date) { item in
                        if let hr = item.hr {
                            LineMark(
                                x: .value("Date", item.date),
                                y: .value("bpm", hr),
                                series: .value("Metric", "Heart Rate")
                            )
                            .foregroundStyle(by: .value("Metric", "Heart Rate"))
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                        if let rhr = item.rhr {
                            LineMark(
                                x: .value("Date", item.date),
                                y: .value("bpm", rhr),
                                series: .value("Metric", "Resting HR")
                            )
                            .foregroundStyle(by: .value("Metric", "Resting HR"))
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                    }
                }
                .chartYAxisLabel("bpm")
                .chartForegroundStyleScale([
                    "Heart Rate": Color.red,
                    "Resting HR": Color.blue,
                ])
                .frame(height: Layout.chartFrameHeight)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Nicotine and heart rate correlation chart. Average heart rate on \(highLabel.lowercased()): \(String(format: "%.0f", avgHigh)) bpm. \(lowLabel): \(String(format: "%.0f", avgLow)) bpm")

                let pctDiff = avgLow > 0 ? ((avgHigh - avgLow) / avgLow * 100) : 0
                let direction = pctDiff > 0 ? "higher" : "lower"
                HStack(spacing: 16) {
                    VStack(spacing: 2) {
                        Text(highLabel)
                            .font(.caption2)
                            .foregroundColor(.textMuted)
                        Text(String(format: "%.0f bpm", avgHigh))
                            .font(.subheadline.bold())
                            .foregroundColor(.warning)
                    }
                    VStack(spacing: 2) {
                        Text(lowLabel)
                            .font(.caption2)
                            .foregroundColor(.textMuted)
                        Text(String(format: "%.0f bpm", avgLow))
                            .font(.subheadline.bold())
                            .foregroundColor(.success)
                    }
                    VStack(spacing: 2) {
                        Text("Difference")
                            .font(.caption2)
                            .foregroundColor(.textMuted)
                        Text(String(format: "%.1f%% %@", abs(pctDiff), direction))
                            .font(.subheadline.bold())
                            .foregroundColor(pctDiff > 0 ? .danger : .success)
                    }
                }
                .frame(maxWidth: .infinity)

                Text(model.explanation)
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            .padding()
            .cardStyle()
        }
    }

    // MARK: Nicotine + Cardio Recovery Correlation

    /// Pairs daily nicotine intake with the *next* day's cardio recovery (the
    /// bpm the heart rate drops one minute after exercise — higher is fitter).
    /// Contrasts the user's nicotine days against their clean days, mirroring the
    /// alcohol → sleep card.
    @ViewBuilder
    private var nicotineCardioRecoveryCorrelation: some View {
        let nicotineDays = cardioRecoveryPoints.filter { $0.nicotineMg > 0 }
        let cleanDays = cardioRecoveryPoints.filter { $0.nicotineMg == 0 }

        let avgRecoveryNicotine = nicotineDays.compactAverage(\.nextDayCardioRecovery)
        let avgRecoveryClean = cleanDays.compactAverage(\.nextDayCardioRecovery)

        let hasData = !nicotineDays.isEmpty && !cleanDays.isEmpty
            && avgRecoveryNicotine != nil && avgRecoveryClean != nil

        if hasData {
            VStack(alignment: .leading, spacing: 8) {
                Text("Nicotine + Cardio Recovery")
                    .font(.headline)
                    .foregroundColor(.textPrimary)

                // Last 60 data points max for readability
                let chartData = cardioRecoveryPoints.suffix(60)

                Chart {
                    ForEach(Array(chartData), id: \.date) { item in
                        if item.nicotineMg > 0 {
                            BarMark(
                                x: .value("Date", item.date),
                                y: .value("mg", item.nicotineMg)
                            )
                            .foregroundStyle(Color.warning.opacity(0.3))
                        }
                        if let recovery = item.nextDayCardioRecovery {
                            LineMark(
                                x: .value("Date", item.date),
                                y: .value("Recovery", recovery),
                                series: .value("Metric", "Cardio Recovery")
                            )
                            .foregroundStyle(Color.success)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 14)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                    }
                }
                .chartForegroundStyleScale([
                    "Cardio Recovery": Color.success,
                    "Nicotine": Color.warning.opacity(0.3),
                ])
                .frame(height: Layout.chartFrameHeight)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Nicotine and cardio recovery correlation. Average next-day recovery after nicotine days: \(String(format: "%.0f", avgRecoveryNicotine ?? 0)) bpm. After clean days: \(String(format: "%.0f", avgRecoveryClean ?? 0)) bpm")

                // Higher recovery is better, so baseline = clean: a positive Δ
                // means nicotine days recover *less*.
                let recoveryDiff = substancePctDifference(avgRecoveryClean, avgRecoveryNicotine)

                HStack(spacing: 12) {
                    sleepStatColumn(
                        label: "Recovery (Nicotine)",
                        value: String(format: "%.0f bpm", avgRecoveryNicotine ?? 0),
                        color: .warning
                    )
                    sleepStatColumn(
                        label: "Recovery (Clean)",
                        value: String(format: "%.0f bpm", avgRecoveryClean ?? 0),
                        color: .success
                    )
                    sleepStatColumn(
                        label: "Recovery Δ",
                        value: String(format: "%.1f%%", abs(recoveryDiff ?? 0)) + (recoveryDiff.map { $0 > 0 ? " less" : " more" } ?? ""),
                        color: (recoveryDiff ?? 0) > 0 ? .danger : .success
                    )
                }
                .frame(maxWidth: .infinity)

                Text("A faster 1-minute heart-rate drop after exercise signals better cardiovascular fitness. Nicotine constricts blood vessels and elevates heart rate, which can blunt recovery.")
                    .font(.caption2)
                    .foregroundColor(.textMuted)
            }
            .padding()
            .cardStyle()
        }
    }

    // MARK: Nicotine Quick Add

    private var nicotineQuickAdd: some View {
        QuickAddPresetRow(
            presets: $nicotinePresets,
            accessibilityHint: { "Logs one \($0.name) nicotine entry. Drag to reorder." },
            onAdd: { preset in Task { await quickAddNicotine(preset) } },
            onManage: { showNicotinePresetManager = true },
            persist: { saved in Task { await DataStore.shared.setNicotinePresets(saved) } }
        )
    }

    // MARK: Nicotine Custom Form

    @ViewBuilder
    private var nicotineProductField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Product").font(.caption).foregroundColor(.textMuted)
            TextField("e.g. Zyn 6mg", text: $nicoProduct)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Nicotine product name")
        }
    }

    @ViewBuilder
    private var nicotineMgField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("mg / unit").font(.caption).foregroundColor(.textMuted)
            TextField("6", text: $nicoMgPerUnit)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
                .accessibilityLabel("Milligrams per unit")
        }
    }

    @ViewBuilder
    private var nicotineCountField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Count").font(.caption).foregroundColor(.textMuted)
            TextField("1", text: $nicoCount)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .accessibilityLabel("Number of units")
        }
    }

    @ViewBuilder
    private var nicotineDateField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Date").font(.caption).foregroundColor(.textMuted)
            DatePicker("", selection: $nicoDate, displayedComponents: .date)
                .labelsHidden()
        }
    }

    private var nicotineCustomForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Log Nicotine")
                .font(.headline)
                .foregroundColor(.textPrimary)

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    nicotineProductField.frame(minWidth: 160)
                    nicotineMgField.frame(minWidth: 90)
                    nicotineCountField.frame(minWidth: 70)
                    nicotineDateField.frame(minWidth: 150)
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    nicotineProductField
                    nicotineMgField
                    nicotineCountField
                    nicotineDateField
                }
            }

            Button {
                Task { await addCustomNicotine() }
            } label: {
                Text("Add Entry")
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.warning)
                    .cornerRadius(8)
            }
            .buttonStyle(.plain)
            .disabled(nicoProduct.isEmpty || nicoMgPerUnit.isEmpty)
        }
        .padding()
        .cardStyle()
    }

    // MARK: Nicotine History

    private var nicotineHistory: some View {
        let sorted = nicotineEntries.sorted { $0.date > $1.date }

        return VStack(alignment: .leading, spacing: 8) {
            Text("Nicotine History")
                .font(.headline)
                .foregroundColor(.textPrimary)

            if sorted.isEmpty {
                Text("No entries logged yet.")
                    .font(.caption)
                    .foregroundColor(.textMuted)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(spacing: 0) {
                    // Header row
                    HStack(spacing: 0) {
                        Text("Date").frame(width: 80, alignment: .leading)
                        Text("Product").frame(maxWidth: .infinity, alignment: .leading)
                        Text("mg/unit").frame(width: 60, alignment: .trailing)
                        Text("Qty").frame(width: 36, alignment: .trailing)
                        Text("Total mg").frame(width: 64, alignment: .trailing)
                    }
                    .font(.caption2.bold())
                    .foregroundColor(.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)

                    ForEach(Array(sorted.enumerated()), id: \.element.id) { index, entry in
                        nicotineRow(entry, rowIndex: index)
                    }
                }
            }
        }
        .padding()
        .cardStyle()
    }

    private func nicotineRow(_ entry: NicotineEntry, rowIndex: Int) -> some View {
        HStack(spacing: 0) {
            Text(substanceDisplayDate(entry.date))
                .frame(width: 80, alignment: .leading)
                .lineLimit(1)
            Text(entry.product)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1)
            Text(String(format: "%.1f", entry.mgPerUnit))
                .frame(width: 60, alignment: .trailing)
            Text("\(entry.count)")
                .frame(width: 36, alignment: .trailing)
            Text(String(format: "%.1f", entry.totalMg))
                .frame(width: 64, alignment: .trailing)
                .fontWeight(.semibold)
        }
        .modifier(SubstanceRowChrome(
            rowIndex: rowIndex,
            accessibilityLabel: "\(entry.product): \(String(format: "%.1f", entry.totalMg)) milligrams total, \(String(format: "%.1f", entry.mgPerUnit)) mg per unit, \(entry.count) units",
            onEdit: { editingNicotine = entry },
            onDelete: {
                Task {
                    await DataStore.shared.removeNicotineEntry(id: entry.id)
                    await loadData()
                }
            }
        ))
    }

    // MARK: - Actions

    private func quickAddNicotine(_ preset: NicotinePreset) async {
        let saved: Bool
        let today = substanceTodayString()
        if let original = nicotineEntries.first(where: { $0.product == preset.name && $0.mgPerUnit == preset.mgPerUnit && $0.date == today }) {
            var existing = original
            existing.count += 1
            saved = await DataStore.shared.updateNicotineEntry(existing, replacing: original)
        } else {
            let entry = NicotineEntry(product: preset.name, mgPerUnit: preset.mgPerUnit, count: 1, date: today)
            saved = await DataStore.shared.addNicotineEntry(entry)
        }
        await loadData()
        guard saved else { return }
        showToast($toastMessage, message: "\(preset.name) logged")
    }

    private func addCustomNicotine() async {
        guard let mg = Double(nicoMgPerUnit),
              let count = Int(nicoCount) else { return }
        let entry = NicotineEntry(
            product: nicoProduct,
            mgPerUnit: mg,
            count: count,
            date: DateFormatting.dateString(nicoDate)
        )
        guard await DataStore.shared.addNicotineEntry(entry) else { return }
        let name = nicoProduct.isEmpty ? "Nicotine" : nicoProduct
        nicoProduct = ""
        nicoMgPerUnit = ""
        nicoCount = "1"
        nicoDate = Date()
        await loadData()
        showToast($toastMessage, message: "\(name) logged")
    }
}

// MARK: - Nicotine Preset Manager

struct NicotinePresetManagerView: View {
    @Binding var presets: [NicotinePreset]
    let onSave: ([NicotinePreset]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var newName = ""
    @State private var newMg = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Existing Presets") {
                    ForEach(presets) { preset in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(preset.name)
                                    .font(.subheadline)
                                Text("\(String(format: "%.1f", preset.mgPerUnit))mg")
                                    .font(.caption)
                                    .foregroundColor(.textMuted)
                            }
                            Spacer()
                        }
                    }
                    .onDelete { indexSet in
                        presets.remove(atOffsets: indexSet)
                    }
                    .onMove { from, to in
                        presets.move(fromOffsets: from, toOffset: to)
                    }
                }

                Section("Add Preset") {
                    TextField("Product Name", text: $newName)
                    TextField("mg per unit", text: $newMg)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                    Button("Add") {
                        guard let mg = Double(newMg), !newName.isEmpty else { return }
                        presets.append(NicotinePreset(name: newName, mgPerUnit: mg))
                        newName = ""
                        newMg = ""
                    }
                    .disabled(newName.isEmpty || newMg.isEmpty)
                }
            }
            .navigationTitle("Nicotine Presets")
            .inlineNavigationTitle()
            .macSheetFrame(minHeight: 480, idealHeight: 560)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(presets)
                        dismiss()
                    }
                }
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                #endif
            }
        }
    }
}

private struct NicotineEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var saveRefused = false
    @State private var showDeleteConfirm = false
    @State private var editNicoProduct: String
    @State private var editNicoMg: String
    @State private var editNicoCount: String
    @State private var editNicoDate: Date

    private let entry: NicotineEntry
    private let onSave: (NicotineEntry) async -> Bool
    private let onDelete: () async -> Void

    init(
        entry: NicotineEntry,
        onSave: @escaping (NicotineEntry) async -> Bool,
        onDelete: @escaping () async -> Void
    ) {
        self.entry = entry
        self.onSave = onSave
        self.onDelete = onDelete
        _editNicoProduct = State(initialValue: entry.product)
        _editNicoMg = State(initialValue: String(format: "%.1f", entry.mgPerUnit))
        _editNicoCount = State(initialValue: "\(entry.count)")
        _editNicoDate = State(initialValue: DateFormatting.dateFromString(entry.date) ?? Date())
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Entry") {
                    TextField("Product", text: $editNicoProduct)
                    TextField("mg/unit", text: $editNicoMg)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                    TextField("Count", text: $editNicoCount)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                    DatePicker("Date", selection: $editNicoDate, in: ...Date(), displayedComponents: .date)
                }

                Section {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("Delete Entry", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    #if os(macOS)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    #endif
                }
            }
            .disabled(isSaving)
            .saveRefusedNotice(saveRefused)
            .macGroupedFormStyle()
            .macSheetFrame(minHeight: 360, idealHeight: 480)
            .navigationTitle("Edit Entry")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let mg = Double(editNicoMg),
                              let count = Int(editNicoCount) else { return }
                        let updated = NicotineEntry(
                            id: entry.id,
                            product: editNicoProduct,
                            mgPerUnit: mg,
                            count: count,
                            date: DateFormatting.dateString(editNicoDate)
                        )
                        commitSheetSave(saving: $isSaving, refused: $saveRefused, dismiss: dismiss) {
                            await onSave(updated)
                        }
                    }
                    .disabled(isSaving)
                }
            }
            .alert("Delete Entry", isPresented: $showDeleteConfirm) {
                Button("Delete", role: .destructive) {
                    Task { await onDelete() }
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Are you sure you want to delete this nicotine entry?")
            }
        }
        .interactiveDismissDisabled(isSaving)
    }
}
