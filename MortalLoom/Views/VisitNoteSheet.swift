import SwiftUI

/// Lightweight inline form for adding or editing a doctor visit note from the
/// genome detail sheet. The bigger live-capture flow that walks every priority
/// finding lives in `GenomeVisitModeView` (Visit Mode).
struct VisitNoteSheet: View {
    let finding: PriorityFindingSource
    let existingNote: VisitNote?
    let onSave: (VisitNote) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var providerLabel: String
    @State private var noteBody: String
    @State private var followUp: String
    @State private var isSaving = false
    @State private var saveRefused = false

    init(
        finding: PriorityFindingSource,
        existingNote: VisitNote? = nil,
        onSave: @escaping (VisitNote) async -> Bool
    ) {
        self.finding = finding
        self.existingNote = existingNote
        self.onSave = onSave
        _date = State(initialValue: existingNote.flatMap { DateFormatting.dateFromString($0.date) } ?? Date())
        _providerLabel = State(initialValue: existingNote?.providerLabel ?? "")
        _noteBody = State(initialValue: existingNote?.body ?? "")
        _followUp = State(initialValue: existingNote?.followUp ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("When") {
                    DatePicker("Date", selection: $date, displayedComponents: .date)
                        .datePickerStyle(.compact)
                    TextField("Provider (e.g. Dr. Patel — PCP)", text: $providerLabel)
                }

                Section("Notes from this visit") {
                    TextField("What did your provider say?", text: $noteBody, axis: .vertical)
                        .lineLimit(4...10)
                }

                Section("Follow-up (optional)") {
                    TextField("e.g. Order homocysteine in 2 weeks", text: $followUp)
                }

                if existingNote == nil {
                    Section {
                        Text("Saving auto-marks any pending actions on this finding as 'Discussed' so they drop out of your priorities.")
                            .font(.caption)
                            .foregroundColor(.textMuted)
                    }
                }
            }
            .macGroupedFormStyle()
            .navigationTitle(existingNote == nil ? "Add Visit Note" : "Edit Visit Note")
            .inlineNavigationTitle()
            .macSheetFrame()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(isSaving || noteBody.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .saveRefusedNotice(saveRefused)
        }
    }

    private func save() {
        let note = VisitNote(
            id: existingNote?.id ?? UUID(),
            date: DateFormatting.dateString(date),
            providerLabel: providerLabel.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil
                : providerLabel.trimmingCharacters(in: .whitespaces),
            findingKey: existingNote?.findingKey ?? finding.findingKey,
            body: noteBody.trimmingCharacters(in: .whitespaces),
            followUp: followUp.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil
                : followUp.trimmingCharacters(in: .whitespaces)
        )
        commitSheetSave(saving: $isSaving, refused: $saveRefused, dismiss: dismiss) { await onSave(note) }
    }
}
