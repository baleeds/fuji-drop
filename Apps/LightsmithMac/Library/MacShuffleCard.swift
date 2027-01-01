import LightsmithKit
import SwiftUI

/// Shuffle on the Mac (docs/SHUFFLE-PLAN.md, step 4), as on the iPhone: today's photo, Edit and
/// Skip; once the day is done, the streak, the edit (hold for before), Keep Editing and Share.
/// A sheet over the Library; Edit and Share close it, then the editor or the export opens.
struct MacShuffleCard: View {
    @ObservedObject var model: MacLibraryModel
    let actions: LibraryActions
    @StateObject private var shuffle = ShuffleModel(session: .shared)
    /// Edit or Share is choosing (or making) the variant: the card stays open, nothing runs twice.
    @State private var opening = false
    /// Today's card, Past Shuffles, or one past day.
    @State private var page = Page.today
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch page {
                case .today: content
                case .past: pastList
                case .day(let past): pastDay(past)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Page-sized (most of the window), so the photo sits large; no smaller than this.
        .frame(minWidth: 620, maxWidth: .infinity, minHeight: 720, maxHeight: .infinity)
        .presentationSizing(.page)
        // A day gone from the list (its variant deleted, here or on another device): back to
        // the list, so Keep Editing can't open what's gone.
        .onChange(of: pastDayGone) { _, gone in
            if gone { page = .past }
        }
        .failureAlert($shuffle.error)
        .interactiveDismissDisabled(opening)
    }

    /// The past day shown has lost its variant (the listing no longer has it).
    private var pastDayGone: Bool {
        guard case .day(let day) = page else { return false }
        return model.listing.libraryPhotos[day.key]?.variants.contains { $0.id == day.variant } != true
    }

    private var header: some View {
        HStack {
            if let back = page.back {
                Button { page = back } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(opening)
            } else if !shuffle.past.isEmpty {
                Button { page = .past } label: { Label("Past Shuffles", systemImage: "clock.arrow.circlepath") }
                    .disabled(opening)
            }
            if page == .today, let today = shuffle.today, today.streak > 0, !today.isDone {
                let streak = ShuffleModel.streakText(today.streak)
                Label(streak, systemImage: "flame.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Streak: \(streak)")
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(opening)
        }
        .overlay { Text(page.title).font(.headline) }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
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
            ProgressView()
        } else {
            ContentUnavailableView("Shuffle Isn't Ready", systemImage: "shuffle",
                                   description: Text("The library is still opening."))
        }
    }

    private func offerView(_ offer: ShuffleDay.Offer, today: ShuffleToday) -> some View {
        let photo = model.listing.libraryPhotos[offer.key]
        return VStack(spacing: 14) {
            Text(ShuffleModel.caption(today))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            MacShuffleCard.picture(photo?.entry(offer.variant))
            MacShufflePhotoDetails(photo: photo, jump: jump(to: offer.key))
                .disabled(opening)
            HStack(spacing: 12) {
                Menu {
                    ForEach(ShuffleDay.SkipReason.allCases, id: \.self) { reason in
                        Button(reason.title) { Task { await shuffle.skip(reason) } }
                    }
                } label: {
                    Label("Skip", systemImage: "forward")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .controlSize(.large)
                .disabled(!today.canSkip || opening)
                .help(today.canSkip ? "Offers another photo" : "Today's last photo can't be skipped")
                Button { open(Action.edit) } label: {
                    Label("Edit", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(opening)
            }
        }
        .padding(20)
    }

    /// The day done: the streak, the edit (hold for before), Keep Editing and Share.
    private func doneView(_ offer: ShuffleDay.Offer, today: ShuffleToday) -> some View {
        let photo = model.listing.libraryPhotos[offer.key]
        return VStack(spacing: 14) {
            VStack(spacing: 2) {
                Label("\(today.streak)", systemImage: "flame.fill")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(.orange)
                Text(today.streak == 1 ? "day streak" : "days in a row")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Streak: \(ShuffleModel.streakText(today.streak))")
            MacShuffleEditPicture(photo: photo, variant: offer.variant, rematch: offer.rematch, before: shuffle.befores[offer.key])
            MacShufflePhotoDetails(photo: photo, jump: jump(to: offer.key))
                .disabled(opening)
            doneButtons(edit: { open(.edit) }, export: { open(.share) })
        }
        .padding(20)
    }

    private func doneButtons(edit: @escaping () -> Void, export: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button(action: export) {
                Label("Export…", systemImage: "square.and.arrow.up")
            }
            .controlSize(.large)
            Button(action: edit) {
                Label("Keep Editing", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .disabled(opening)
    }

    // MARK: Past Shuffles

    private var pastList: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 14)], spacing: 18) {
                // (Only days whose variant the listing still has: one deleted since the list
                // was read is gone.)
                ForEach(shuffle.past.filter { day in model.listing.libraryPhotos[day.key]?.variants.contains { $0.id == day.variant } == true }) { past in
                    Button { page = .day(past) } label: {
                        VStack(spacing: 6) {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { PreviewImage(entry: model.listing.libraryPhotos[past.key]?.entry(past.variant), pixels: PreviewTiers.smallPixels) }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topTrailing) {
                                    if past.rematch {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white)
                                            .padding(5)
                                            .background(.black.opacity(0.55), in: Circle())
                                            .padding(5)
                                            .help("A rematch")
                                    }
                                }
                            Text(ShuffleModel.dayText(past))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(20)
        }
    }

    private func pastDay(_ past: ShufflePast) -> some View {
        let photo = model.listing.libraryPhotos[past.key]
        return VStack(spacing: 14) {
            if past.rematch {
                Text("A rematch: edited again, on a new variant.").foregroundStyle(.secondary)
            }
            MacShuffleEditPicture(photo: photo, variant: past.variant, rematch: past.rematch, before: shuffle.befores[past.key])
            MacShufflePhotoDetails(photo: photo, jump: jump(to: past.key))
                .disabled(opening)
            doneButtons(edit: { open(past.ref, .edit) }, export: { open(past.ref, .share) })
        }
        .padding(20)
        .task(id: past.id) {
            guard !past.rematch else { return }
            await shuffle.renderBefore(of: past.key)
        }
    }

    static func picture(_ entry: LibraryListing.VariantEntry?) -> some View {
        PreviewImage(entry: entry, pixels: 1920, contentMode: .fit)
            .aspectRatio(entry?.aspect ?? 1.5, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .frame(maxHeight: .infinity)
    }

    private enum Action { case edit, share }

    enum Page: Equatable {
        case today, past
        case day(ShufflePast)

        var title: String {
            switch self {
            case .today: "Shuffle"
            case .past: "Past Shuffles"
            case .day(let past): ShuffleModel.dayText(past)
            }
        }

        var back: Page? {
            switch self {
            case .today: nil
            case .past: .today
            case .day: .past
            }
        }
    }

    /// Edit or Share: the variant Shuffle edits (chosen, or made, the first time), then the
    /// sheet closes and the editor or the export opens.
    private func open(_ action: Action) {
        opening = true
        Task {
            defer { opening = false }
            guard let ref = await shuffle.variantToEdit() else { return }
            open(ref, action)
        }
    }

    /// Jump to Day: closes the card and shows the day `key` was taken in the Library, `key`
    /// selected. Nil (no button) once the Library no longer has the photo.
    private func jump(to key: String) -> (() -> Void)? {
        guard model.listing.libraryPhotos[key] != nil else { return nil }
        return {
            dismiss()
            model.showDay(of: key)
        }
    }

    /// Closes the card, then opens `ref` in the editor or the export.
    private func open(_ ref: VariantRef, _ action: Action) {
        dismiss()
        switch action {
        case .edit:
            model.editingFromShuffle = true
            model.edit(ref.key, variant: ref.id)
        case .share:
            actions.export([ref.key], variant: ref.id)
        }
    }
}

/// A done day's edit, whole, held down for the photo before it: a rematch's before is its
/// earlier edit (the main variant); otherwise the photo as it opened (`before`, rendered).
struct MacShuffleEditPicture: View {
    let photo: LibraryListing.LibraryPhoto?
    let variant: UUID?
    let rematch: Bool
    let before: Data?
    @State private var holding = false

    private var hasBefore: Bool { rematch || before != nil }

    var body: some View {
        ZStack {
            MacShuffleCard.picture(photo?.entry(variant))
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
        if rematch {
            MacShuffleCard.picture(photo?.main)
        } else if let before, let image = NSImage(data: before) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .frame(maxHeight: .infinity)
        }
    }
}

/// The photo's name and the day it was taken, with Jump to Day (`jump`) when there's a day to
/// go to.
struct MacShufflePhotoDetails: View {
    let photo: LibraryListing.LibraryPhoto?
    var jump: (() -> Void)?

    var body: some View {
        if let photo {
            VStack(spacing: 2) {
                Text(photo.name).font(.headline)
                if let date = photo.date {
                    Text(date.formatted(date: .long, time: .omitted)).foregroundStyle(.secondary)
                }
                if let jump {
                    Button(action: jump) {
                        Label("Jump to Day", systemImage: "calendar")
                    }
                    .buttonStyle(.link)
                    .padding(.top, 2)
                    .help("Closes Shuffle and shows the day this photo was taken in the Library")
                }
            }
        }
    }
}

private extension LibraryListing.LibraryPhoto {
    /// `variant`'s entry, else the main one.
    func entry(_ variant: UUID?) -> LibraryListing.VariantEntry? {
        variants.first { $0.id == variant } ?? main
    }
}
