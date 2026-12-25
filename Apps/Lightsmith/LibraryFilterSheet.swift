import LightsmithKit
import SwiftUI

/// The Library's filters on the iPhone (`LibraryFilter`, as on the Mac's Filter panel): the
/// camera's details of every photo, and what the index knows of the photos measured so far
/// (the Mac's rows, and this iPhone's own while it charges).
struct LibraryFilterSheet: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject private var indexer = AppLibrary.shared.indexer
    @State private var facets = LibraryFacets()
    @State private var keyword = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let name = library.similarName {
                    Section {
                        HStack {
                            Label("Like \(name)", systemImage: PhotoAction.moreLikeThis.symbol(.init(count: 1)))
                            Spacer()
                            Button("Remove", systemImage: "xmark.circle.fill") { library.filter.similar = nil }
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("More Like This")
                    } footer: {
                        Text(LibraryDatabase.similarExplanation)
                    }
                }
                Section("Date") {
                    optionalDate("From", \.from)
                    optionalDate("To", \.to)
                }
                Section("Camera") {
                    choice("Camera", \.cameras, facets.cameras)
                    choice("Lens", \.lenses, facets.lenses)
                    choice("Film Simulation", \.filmSimulations, facets.filmSimulations)
                    Picker("ISO", selection: $library.filter.iso) {
                        ForEach(LibraryFilter.ISO.allCases, id: \.self) { Text($0.title) }
                    }
                    Picker("Aperture", selection: $library.filter.aperture) {
                        ForEach(LibraryFilter.Aperture.allCases, id: \.self) { Text($0.title) }
                    }
                }
                Section {
                    keywords
                    Picker("Quality", selection: $library.filter.quality) {
                        ForEach(LibraryFilter.Quality.allCases, id: \.self) { Text($0.title) }
                    }
                    Toggle("Sharp only", isOn: $library.filter.sharpOnly)
                    Picker("Faces", selection: $library.filter.faces) {
                        ForEach(LibraryFilter.Faces.allCases, id: \.self) { Text($0.title) }
                    }
                    Toggle("Hide receipts and screenshots", isOn: $library.filter.hideUtility)
                } header: {
                    Text("What's in them")
                } footer: {
                    if indexer.done < indexer.total {
                        Text("These look at the \(indexer.done.formatted()) of \(indexer.total.formatted()) photos indexed so far. This iPhone indexes while it charges.")
                        if !indexer.running, !indexer.passedOver.isEmpty {
                            Text("Left for later: " + indexer.passedOver.sorted { $0.value > $1.value }
                                .map { $0.key.describe($0.value) }.joined(separator: ", ") + ".")
                        }
                    }
                }
                Section("Edits") {
                    Picker("Edited", selection: $library.filter.edited) {
                        ForEach(LibraryFilter.Edited.allCases, id: \.self) { Text($0.title) }
                    }
                    Toggle("With masks", isOn: $library.filter.hasMasks)
                    Toggle("Marked Auto Miss", isOn: $library.filter.autoMissed)
                    Toggle("With variants", isOn: $library.filter.hasVariants)
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear") { library.filter = LibraryFilter() }
                        .disabled(library.filter.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: indexer.revision) { facets = await AppLibrary.shared.feed.facets() }
        }
    }

    // MARK: Keywords

    @ViewBuilder private var keywords: some View {
        TextField("Keywords: beach, dog, sky…", text: $keyword)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit { add(keyword) }
        ForEach(suggestions, id: \.self) { label in
            Button("Add \(LibraryKeywords.name(label))") { add(label) }
        }
        ForEach(library.filter.keywords, id: \.self) { word in
            HStack {
                Text(LibraryKeywords.name(word))
                Spacer()
                Button("Remove", systemImage: "xmark.circle.fill") { library.filter.keywords.removeAll { $0 == word } }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Labels the library has that hold what's typed, commonest first.
    private var suggestions: [String] {
        facets.keywordSuggestions(for: keyword, excluding: library.filter.keywords)
    }

    private func add(_ word: String) {
        keyword = ""
        library.filter.addKeyword(word)
    }

    // MARK: Parts

    private func optionalDate(_ title: String, _ path: WritableKeyPath<LibraryFilter, Date?>) -> some View {
        Group {
            Toggle(title, isOn: Binding(get: { library.filter[keyPath: path] != nil },
                                        set: { library.filter[keyPath: path] = $0 ? Date() : nil }))
            if library.filter[keyPath: path] != nil {
                DatePicker(title, selection: Binding(get: { library.filter[keyPath: path] ?? Date() },
                                                     set: { library.filter[keyPath: path] = $0 }),
                           displayedComponents: .date)
            }
        }
    }

    /// One value of a camera field, or any.
    private func choice(_ title: String, _ path: WritableKeyPath<LibraryFilter, Set<String>>,
                        _ values: [(value: String, count: Int)]) -> some View {
        Picker(title, selection: Binding(get: { library.filter[keyPath: path].first },
                                         set: { library.filter[keyPath: path] = $0.map { [$0] } ?? [] })) {
            Text("Any").tag(String?.none)
            ForEach(values, id: \.value) { value in
                Text("\(value.value) (\(value.count.formatted()))").tag(String?.some(value.value))
            }
        }
        .disabled(values.isEmpty)
    }
}
