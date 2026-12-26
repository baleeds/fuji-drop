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
    /// The done screen's picture is held down: it shows the photo before the edit.
    @State private var holding = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 620, height: 720)
        .failureAlert($shuffle.error)
        .interactiveDismissDisabled(opening)
    }

    private var header: some View {
        HStack {
            if let today = shuffle.today, today.streak > 0, !today.isDone {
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
        .overlay { Text("Shuffle").font(.headline) }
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
            picture(photo?.variants.first { $0.id == offer.variant } ?? photo?.main)
            details(photo)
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
        let hasBefore = offer.rematch || shuffle.before != nil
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
            ZStack {
                picture(photo?.variants.first { $0.id == offer.variant } ?? photo?.main)
                if holding { before(photo, offer: offer) }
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
            details(photo)
            HStack(spacing: 12) {
                Button { open(Action.share) } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                }
                .controlSize(.large)
                Button { open(Action.edit) } label: {
                    Label("Keep Editing", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .disabled(opening)
        }
        .padding(20)
    }

    private func picture(_ entry: LibraryListing.VariantEntry?) -> some View {
        PreviewImage(entry: entry, pixels: 1200, contentMode: .fit)
            .aspectRatio(entry?.aspect ?? 1.5, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .frame(maxHeight: .infinity)
    }

    /// A rematch's before is its earlier edit (the main variant); otherwise the photo as it
    /// opened, rendered once the day is done.
    @ViewBuilder private func before(_ photo: LibraryListing.LibraryPhoto?, offer: ShuffleDay.Offer) -> some View {
        if offer.rematch {
            picture(photo?.main)
        } else if let data = shuffle.before, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private func details(_ photo: LibraryListing.LibraryPhoto?) -> some View {
        if let photo {
            VStack(spacing: 2) {
                Text(photo.name).font(.headline)
                if let date = photo.date {
                    Text(date.formatted(date: .long, time: .omitted)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private enum Action { case edit, share }

    /// Edit or Share: the variant Shuffle edits (chosen, or made, the first time), then the
    /// sheet closes and the editor or the export opens.
    private func open(_ action: Action) {
        opening = true
        Task {
            defer { opening = false }
            guard let ref = await shuffle.variantToEdit() else { return }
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
}
