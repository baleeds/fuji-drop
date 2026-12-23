import LightsmithKit
import SwiftUI

/// Mark Auto Miss (both editors, `AutoMiss`): what moved since Auto, each ticked to count or
/// unticked as taste, and a note. Marks the edit as it is now; editing on afterwards doesn't
/// change the mark.
struct AutoMissSheet: View {
    let request: AutoMissRequest
    /// The ticked changes and the note; nil changes: remove the mark.
    let write: (_ counted: [String]?, _ note: String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var counted: Set<String>
    @State private var note: String

    init(request: AutoMissRequest, write: @escaping (_ counted: [String]?, _ note: String) -> Void) {
        (self.request, self.write) = (request, write)
        let names = Set(request.changes.map(\.name))
        _counted = State(initialValue: request.existing.map { Set($0.counted).intersection(names) } ?? names)
        _note = State(initialValue: request.existing?.note ?? "")
    }

    private var changes: [AutoMiss.Change] { request.changes }
    private var existing: AutoMiss? { request.existing }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(changes) { change in
                        Toggle(change.text, isOn: Binding(
                            get: { counted.contains(change.name) },
                            set: { if $0 { counted.insert(change.name) } else { counted.remove(change.name) } }))
                    }
                } header: {
                    Text("Changes since Auto")
                } footer: {
                    Text("Untick any change that was taste, not a fix. Editing after marking doesn't change the mark.")
                }
                Section("Note") {
                    TextField("What Auto got wrong (optional)", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                }
                if existing != nil {
                    Section {
                        Button("Remove Mark", role: .destructive) { write(nil, ""); dismiss() }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Mark Auto Miss")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Mark" : "Update") {
                        write(changes.map(\.name).filter(counted.contains), note.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .disabled(counted.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }
}

extension View {
    /// The Mark Auto Miss sheet while `request` is set; `write` gets the ticked changes and the
    /// note (nil changes: remove the mark).
    func autoMissSheet(_ request: Binding<AutoMissRequest?>,
                       write: @escaping (AutoMissRequest, _ counted: [String]?, _ note: String) -> Void) -> some View {
        sheet(item: request) { r in AutoMissSheet(request: r) { write(r, $0, $1) } }
    }
}
