import LightsmithKit
import SwiftUI

/// The toolbar's Filter button: filled while filters are on, with a popover of them.
struct LibraryFilterButton: View {
    @ObservedObject var model: MacLibraryModel
    @State private var shown = false

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            Label("Filter", systemImage: model.filter.isEmpty ? "line.3.horizontal.decrease.circle"
                                                                : "line.3.horizontal.decrease.circle.fill")
        }
        .help("Filter the library by date, camera, what's in the photos and how good they are")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            LibraryFilterPanel(model: model, indexer: model.session.indexer)
        }
    }
}

/// The filters (`LibraryFilter`): the camera's details from every photo, and what the index has
/// measured (keywords, quality, sharpness, faces) from the photos indexed so far.
private struct LibraryFilterPanel: View {
    @ObservedObject var model: MacLibraryModel
    @ObservedObject var indexer: LibraryIndexer
    @State private var facets = LibraryFacets()
    @State private var keyword = ""

    var body: some View {
        Form {
            Section("Date") {
                optionalDate("From", \.from)
                optionalDate("To", \.to)
            }
            Section("Camera") {
                choice("Camera", \.cameras, facets.cameras)
                choice("Lens", \.lenses, facets.lenses)
                choice("Film Simulation", \.filmSimulations, facets.filmSimulations)
                Picker("ISO", selection: $model.filter.iso) {
                    ForEach(LibraryFilter.ISO.allCases, id: \.self) { Text($0.title) }
                }
                Picker("Aperture", selection: $model.filter.aperture) {
                    ForEach(LibraryFilter.Aperture.allCases, id: \.self) { Text($0.title) }
                }
            }
            Section {
                keywordField
                Picker("Quality", selection: $model.filter.quality) {
                    ForEach(LibraryFilter.Quality.allCases, id: \.self) { Text($0.title) }
                }
                Toggle("Sharp only", isOn: $model.filter.sharpOnly)
                    .help("Leaves out the softest quarter of the library")
                Picker("Faces", selection: $model.filter.faces) {
                    Text("Any").tag(LibraryFilter.Faces.any)
                    Text("With faces").tag(LibraryFilter.Faces.with)
                    Text("No faces").tag(LibraryFilter.Faces.without)
                }
                Toggle("Hide receipts and screenshots", isOn: $model.filter.hideUtility)
            } header: {
                Text("What's in them")
            } footer: {
                if indexer.done < indexer.total {
                    Text("These look at the \(indexer.done.formatted()) of \(indexer.total.formatted()) photos indexed so far.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Edits") {
                Picker("Edited", selection: $model.filter.edited) {
                    Text("Any").tag(LibraryFilter.Edited.any)
                    Text("Edited").tag(LibraryFilter.Edited.edited)
                    Text("Not edited").tag(LibraryFilter.Edited.unedited)
                }
            }
            HStack {
                Spacer()
                Button("Clear Filters") { model.filter = LibraryFilter() }
                    .disabled(model.filter.isEmpty)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .task(id: indexer.revision) { facets = await model.session.feed.facets() }
    }

    // MARK: Keywords

    @ViewBuilder private var keywordField: some View {
        LabeledContent("Keywords") {
            VStack(alignment: .trailing, spacing: 6) {
                TextField("Beach, dog, sky…", text: $keyword)
                    .onSubmit { addKeyword(keyword) }
                if !suggestions.isEmpty {
                    HStack {
                        ForEach(suggestions, id: \.self) { label in
                            Button(LibraryKeywords.name(label)) { addKeyword(label) }
                                .buttonStyle(.link)
                        }
                    }
                    .font(.caption)
                }
                if !model.filter.keywords.isEmpty {
                    HStack {
                        ForEach(model.filter.keywords, id: \.self) { word in
                            Button {
                                model.filter.keywords.removeAll { $0 == word }
                            } label: {
                                Label(LibraryKeywords.name(word), systemImage: "xmark.circle.fill")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    /// Labels the library has that hold what's typed, commonest first.
    private var suggestions: [String] {
        let typed = keyword.trimmingCharacters(in: .whitespaces).lowercased()
        guard !typed.isEmpty else { return [] }
        return facets.keywords.map(\.value).filter { $0.contains(typed) && !model.filter.keywords.contains($0) }.prefix(4).map { $0 }
    }

    private func addKeyword(_ word: String) {
        let word = word.trimmingCharacters(in: .whitespaces).lowercased()
        keyword = ""
        guard !word.isEmpty, !model.filter.keywords.contains(word) else { return }
        model.filter.keywords.append(word)
    }

    // MARK: Pieces

    private func optionalDate(_ title: String, _ path: WritableKeyPath<LibraryFilter, Date?>) -> some View {
        HStack {
            Toggle(title, isOn: Binding(get: { model.filter[keyPath: path] != nil },
                                        set: { model.filter[keyPath: path] = $0 ? Date() : nil }))
            Spacer()
            if model.filter[keyPath: path] != nil {
                DatePicker(title, selection: Binding(get: { model.filter[keyPath: path] ?? Date() },
                                                     set: { model.filter[keyPath: path] = $0 }),
                           displayedComponents: .date)
                    .labelsHidden()
            }
        }
    }

    /// One value of a camera field, or any.
    private func choice(_ title: String, _ path: WritableKeyPath<LibraryFilter, Set<String>>,
                        _ values: [(value: String, count: Int)]) -> some View {
        Picker(title, selection: Binding(get: { model.filter[keyPath: path].first },
                                         set: { model.filter[keyPath: path] = $0.map { [$0] } ?? [] })) {
            Text("Any").tag(String?.none)
            ForEach(values, id: \.value) { value in
                Text("\(value.value) (\(value.count.formatted()))").tag(String?.some(value.value))
            }
        }
        .disabled(values.isEmpty)
    }
}
