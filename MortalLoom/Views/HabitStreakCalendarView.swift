import SwiftUI

struct HabitStreakCalendarView: View {
    let periods: [HabitStreakCalendar.Period]
    let cadence: HabitCadencePeriod
    /// Called with a day's start when the user confirms logging a check-off.
    /// Nil (or weekly cadence) keeps the calendar read-only.
    var onLog: ((Date) -> Void)? = nil
    /// Called with a day's start when the user confirms removing a check-off.
    var onRemove: ((Date) -> Void)? = nil

    @State private var selectedDay: HabitStreakCalendar.Period?

    private var isWeekly: Bool { cadence == .weekly }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 4), count: isWeekly ? 4 : 7)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let first = periods.first, let last = periods.last {
                Text("\(rangeDate(first.start)) – \(rangeDate(last.start))")
                    .font(.caption)
                    .foregroundStyle(Color.textSecondary)
            }
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(periods) { period in
                    cell(period)
                }
            }
            Text(isWeekly
                 ? "Each square is a week starting Monday. ✓ Target met · • Logged · – No log"
                 : "Each square is a day. ✓ Target met · • Logged · – No log")
                .font(.caption)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Habit streak calendar")
        .confirmationDialog(
            selectedDay.map { rangeDate($0.start) } ?? "",
            isPresented: Binding(get: { selectedDay != nil }, set: { if !$0 { selectedDay = nil } }),
            titleVisibility: .visible,
            presenting: selectedDay
        ) { period in
            Button("Log check-off for \(rangeDate(period.start))") { onLog?(period.start) }
            if period.count > 0 {
                Button("Remove a check-off for \(rangeDate(period.start))", role: .destructive) {
                    onRemove?(period.start)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func isEditable(_ period: HabitStreakCalendar.Period) -> Bool {
        !isWeekly && period.isTracked && (onLog != nil || onRemove != nil)
    }

    private func rangeDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private func cell(_ period: HabitStreakCalendar.Period) -> some View {
        let marker = !period.isTracked ? " " : period.meetsTarget ? "✓" : period.count > 0 ? "•" : "–"
        let color: Color = !period.isTracked ? Color.textMuted.opacity(0.06)
            : period.meetsTarget ? Color.success.opacity(0.28)
            : period.count > 0 ? Color.accentColor.opacity(0.22) : Color.bgInput

        let editable = isEditable(period)

        let content = VStack(spacing: 1) {
            Text(isWeekly ? period.start.formatted(.dateTime.month(.narrow).day()) : period.start.formatted(.dateTime.day()))
                .font(.caption2)
                .foregroundStyle(Color.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Text(marker)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: 32)
        .background(color, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isWeekly ? "Week of \(rangeDate(period.start))" : rangeDate(period.start))
        .accessibilityValue(period.isTracked
                            ? "\(period.count) of \(period.target) logged\(period.meetsTarget ? ", target met" : "")"
                            : "Not tracked")
        .help("\(rangeDate(period.start)): \(period.isTracked ? "\(period.count) / \(period.target)" : "Not tracked")")

        return Group {
            if editable {
                content
                    .contentShape(Rectangle())
                    .onTapGesture { selectedDay = period }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Opens options to log or remove a check-off for this day")
            } else {
                content
            }
        }
    }
}
