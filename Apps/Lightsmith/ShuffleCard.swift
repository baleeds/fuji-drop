import LightsmithKit
import SwiftUI

/// Shuffle (docs/SHUFFLE-PLAN.md): today's photo to edit, the streak, Edit and Skip; once the
/// day is done, the edit (hold for before), the streak, Keep Editing and Share. A sheet over
/// the Library; Edit and Share close it, then the editor or the export sheet opens.
struct ShuffleCard: View {
    enum Action {
        case edit(VariantRef)
        case share(VariantRef)
        /// Jump to Day: the day the photo `key` was taken, in the Library.
        case day(key: String)
    }

    /// Observed, so the offered photo shows once the Library's listing has it (at launch).
    @ObservedObject var library: LibraryModel
    /// Called with what to open; the sheet is closing.
    let act: (Action) -> Void
    @StateObject private var shuffle = ShuffleModel(session: .shared)
    /// Edit is choosing (or making) the variant: the card stays open and Edit can't run twice.
    @State private var opening = false
    @Environment(\.dismiss) private var dismiss

    /// Past Shuffles, and a day of it.
    enum Page: Hashable {
        case past
        case day(ShufflePast)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Shuffle")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !shuffle.past.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            NavigationLink(value: Page.past) {
                                Label("Past Shuffles", systemImage: "clock.arrow.circlepath")
                            }
                            .disabled(opening)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                            .disabled(opening)
                    }
                    if let today = shuffle.today, today.streak > 0, !today.isDone {
                        let streak = ShuffleModel.streakText(today.streak)
                        ToolbarItem(placement: .topBarLeading) {
                            Label(streak, systemImage: "flame.fill")
                                .labelStyle(.titleAndIcon)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Streak: \(streak)")
                        }
                    }
                }
                .navigationDestination(for: Page.self) { page in
                    switch page {
                    case .past:
                        ShufflePastList(library: library, past: shuffle.past)
                    case .day(let past):
                        ShufflePastDay(library: library, shuffle: shuffle, past: past, jump: jump(to: past.key)) { act($0); dismiss() }
                    }
                }
        }
        .interactiveDismissDisabled(opening)
        .failureAlert($shuffle.error)
    }

    @ViewBuilder private var content: some View {
        if let today = shuffle.today {
            if let offer = today.offer, today.isDone {
                doneView(offer, today: today)
            } else if let offer = today.offer {
                offerView(offer, today: today)
            } else {
                ContentUnavailableView("Nothing to Shuffle Today", systemImage: "shuffle",
                                       description: Text("Every photo good enough for Shuffle has had its turn. New photos join as they're indexed."))
            }
        } else if shuffle.loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("Shuffle Isn't Ready", systemImage: "shuffle",
                                   description: Text("The library is still opening."))
        }
    }

    private func offerView(_ offer: ShuffleDay.Offer, today: ShuffleToday) -> some View {
        let photo = library.libraryPhotos[offer.key]
        return VStack(spacing: 16) {
            Text(ShuffleModel.caption(today))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            ShuffleCard.picture(photo?.picture(of: offer.variant))
            ShufflePhotoDetails(photo: photo, jump: jump(to: offer.key))
                .disabled(opening)
            Spacer(minLength: 0)
            buttons(offer, today: today)
        }
        .padding(.vertical)
    }

    /// The day done: the streak, the edit (hold for before), Keep Editing and Share.
    private func doneView(_ offer: ShuffleDay.Offer, today: ShuffleToday) -> some View {
        let photo = library.libraryPhotos[offer.key]
        return VStack(spacing: 16) {
            VStack(spacing: 2) {
                Label("\(today.streak)", systemImage: "flame.fill")
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .foregroundStyle(.orange)
                Text(today.streak == 1 ? "day streak" : "days in a row")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Streak: \(ShuffleModel.streakText(today.streak))")
            ShuffleEditPicture(photo: photo, variant: offer.variant, rematch: offer.rematch, before: shuffle.befores[offer.key])
            ShufflePhotoDetails(photo: photo, jump: jump(to: offer.key))
                .disabled(opening)
            Spacer(minLength: 0)
            ShuffleDoneButtons(edit: { open(Action.edit) }, share: { open(Action.share) })
                .disabled(opening)
        }
        .padding(.vertical)
    }

    /// Edit or Share: the variant Shuffle edits (chosen, or made, the first time), then the
    /// sheet closes and the parent opens it.
    private func open(_ action: @escaping (VariantRef) -> Action) {
        opening = true
        Task {
            defer { opening = false }
            guard let ref = await shuffle.variantToEdit() else { return }
            act(action(ref))
            dismiss()
        }
    }

    /// Jump to Day: closes the card, then the Library opens the day `key` was taken, on it.
    /// Nil (no button) when the Library doesn't show the photo (gone, or filtered out).
    private func jump(to key: String) -> (() -> Void)? {
        guard library.dayID(of: key) != nil else { return nil }
        return {
            act(.day(key: key))
            dismiss()
        }
    }

    /// A picture whole (the variant Shuffle edits once chosen, else the main one).
    static func picture(_ shown: LibraryPicture?) -> some View {
        // Fitted: the aspect isn't known until the preview has been read.
        LibraryPhotoImage(picture: shown, fill: false)
            .aspectRatio(shown?.aspect ?? 1.5, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal)
            .frame(maxHeight: .infinity)
    }

    private func buttons(_ offer: ShuffleDay.Offer, today: ShuffleToday) -> some View {
        VStack(spacing: 10) {
            Button { open(Action.edit) } label: {
                Label("Edit", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(opening)

            Menu {
                ForEach(ShuffleDay.SkipReason.allCases, id: \.self) { reason in
                    Button(reason.title) { Task { await shuffle.skip(reason) } }
                }
            } label: {
                Label("Skip", systemImage: "forward")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(!today.canSkip || opening)
            .accessibilityHint(today.canSkip ? "Offers another photo" : "Today's last photo can't be skipped")
        }
        .padding(.horizontal)
    }
}

/// A done day's edit, whole, held down for the photo before it: a rematch's before is its
/// earlier edit (the main variant); otherwise the photo as it opened (`before`, rendered).
struct ShuffleEditPicture: View {
    let photo: LibraryModel.LibraryPhoto?
    let variant: UUID?
    let rematch: Bool
    let before: Data?
    @State private var holding = false

    private var hasBefore: Bool { rematch || before != nil }

    var body: some View {
        ZStack {
            ShuffleCard.picture(photo?.picture(of: variant))
            if holding { beforePicture }
        }
        .overlay(alignment: .bottom) {
            Text(holding ? "Before" : "Hold to see before")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(10)
                .opacity(hasBefore ? 1 : 0)
        }
        .onLongPressGesture(minimumDuration: 60, maximumDistance: 80, perform: {}) { pressing in
            holding = pressing && hasBefore
        }
        .accessibilityAction(named: "Show before") { holding.toggle() }
    }

    @ViewBuilder private var beforePicture: some View {
        if rematch, let main = photo?.variants.first(where: \.isMain)?.picture {
            ShuffleCard.picture(main)
        } else if let before, let image = UIImage(data: before) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
                .frame(maxHeight: .infinity)
        }
    }
}

/// The photo's name and the day it was taken, with Jump to Day (`jump`) when the Library
/// shows that day.
struct ShufflePhotoDetails: View {
    let photo: LibraryModel.LibraryPhoto?
    var jump: (() -> Void)?

    var body: some View {
        if let photo {
            VStack(spacing: 2) {
                Text(photo.name).font(.headline)
                if let date = photo.date {
                    Text(date.formatted(date: .long, time: .omitted)).font(.subheadline).foregroundStyle(.secondary)
                }
                if let jump {
                    Button(action: jump) {
                        Label("Jump to Day", systemImage: "calendar")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 4)
                    .accessibilityHint("Closes Shuffle and shows the day this photo was taken")
                }
            }
        }
    }
}

/// A done day's Keep Editing and Share.
struct ShuffleDoneButtons: View {
    let edit: () -> Void
    let share: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Button(action: edit) {
                Label("Keep Editing", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button(action: share) {
                Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(.horizontal)
    }
}

/// Past Shuffles: every day done, newest first, as a grid of its edits.
struct ShufflePastList: View {
    @ObservedObject var library: LibraryModel
    let past: [ShufflePast]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 16) {
                // (Only days whose variant the listing still has: one deleted since the list
                // was read is gone.)
                ForEach(past.filter { day in library.libraryPhotos[day.key]?.variants.contains { $0.id == day.variant } == true }) { day in
                    NavigationLink(value: ShuffleCard.Page.day(day)) {
                        VStack(spacing: 6) {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { LibraryPhotoImage(picture: library.libraryPhotos[day.key]?.picture(of: day.variant)) }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topTrailing) {
                                    if day.rematch {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white)
                                            .padding(5)
                                            .background(.black.opacity(0.55), in: Circle())
                                            .padding(5)
                                            .accessibilityLabel("Rematch")
                                    }
                                }
                            Text(ShuffleModel.dayText(day))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .navigationTitle("Past Shuffles")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One past day: its edit (hold for before), Keep Editing and Share.
struct ShufflePastDay: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var shuffle: ShuffleModel
    let past: ShufflePast
    /// Jump to Day (`ShuffleCard.jump(to:)`).
    let jump: (() -> Void)?
    /// Closes the card and opens the editor or the share sheet.
    let open: (ShuffleCard.Action) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let photo = library.libraryPhotos[past.key]
        VStack(spacing: 16) {
            if past.rematch {
                Text("A rematch: edited again, on a new variant.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ShuffleEditPicture(photo: photo, variant: past.variant, rematch: past.rematch, before: shuffle.befores[past.key])
            ShufflePhotoDetails(photo: photo, jump: jump)
            Spacer(minLength: 0)
            ShuffleDoneButtons(edit: { open(.edit(past.ref)) }, share: { open(.share(past.ref)) })
        }
        .padding(.vertical)
        .navigationTitle(ShuffleModel.dayText(past))
        .navigationBarTitleDisplayMode(.inline)
        // Gone from the list (its variant deleted, here or on another device): back to the
        // list, so Keep Editing can't open what's gone.
        .onChange(of: photo?.variants.contains { $0.id == past.variant } != true) { _, gone in
            if gone { dismiss() }
        }
        .task(id: past.id) {
            guard !past.rematch else { return }
            await shuffle.renderBefore(of: past.key)
        }
    }
}

private extension LibraryModel.LibraryPhoto {
    /// `variant`'s picture, else the main one's.
    func picture(of variant: UUID?) -> LibraryPicture {
        variants.first { $0.id == variant }?.picture ?? picture
    }
}
