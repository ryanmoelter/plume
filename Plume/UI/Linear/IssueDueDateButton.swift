import SwiftUI

struct IssueDueDateButton: View {
    let value: String?
    let save: (String?) -> Void

    @State private var showingPicker = false
    @State private var date = Date()
    @State private var hovering = false

    var body: some View {
        let title = value.flatMap(Self.parse)?.formatted(date: .abbreviated, time: .omitted) ?? "Set due date"
        Button(action: show) {
            IssuePropertyLabel(value: title, hovering: hovering) {
                Image(systemName: "calendar").foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .plumeHover { hovering = $0 }
        .help("Due date")
        .accessibilityLabel("Due date")
        .accessibilityValue(value ?? "None")
        .plumeID("issues-due-date", value: value, invoke: show, setValue: { raw in
            if raw.isEmpty { submit(nil) }
            else if Self.parse(raw) != nil { submit(raw) }
        })
        .popover(isPresented: $showingPicker) {
            VStack(spacing: Spacing.s) {
                DatePicker("Due date", selection: $date, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .plumeID("issues-date-picker", value: Self.format(date), setValue: {
                        if let newDate = Self.parse($0) { date = newDate }
                    })
                HStack {
                    Button("Clear", action: clear)
                        .plumeID("issues-clear-date", invoke: clear)
                        .disabled(value == nil)
                    Spacer()
                    Button("Set Date", action: commit)
                        .buttonStyle(.borderedProminent)
                        .plumeID("issues-set-date", invoke: commit)
                }
            }
            .fixedSize()
            .padding()
        }
        .padding(.horizontal, -Spacing.xxs)
    }

    private func show() {
        date = value.flatMap(Self.parse) ?? Date()
        showingPicker = true
    }

    private func clear() { submit(nil) }
    private func commit() { submit(Self.format(date)) }

    private func submit(_ value: String?) {
        showingPicker = false
        save(value)
    }

    // Linear stores a calendar day, independent of the user's UTC offset.
    static func parse(_ value: String) -> Date? {
        let fields = value.split(separator: "-").compactMap { Int($0) }
        guard fields.count == 3, let date = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: fields[0], month: fields[1], day: fields[2], hour: 12)
        ), format(date) == value else { return nil }
        return date
    }

    static func format(_ date: Date) -> String {
        let fields = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", fields.year!, fields.month!, fields.day!)
    }
}
