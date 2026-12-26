import LightsmithKit
import SwiftUI

/// Shuffle (docs/SHUFFLE-PLAN.md): today's photo to edit, the streak, Edit and Skip; once the
/// day is done, the edit (hold for before), the streak, Keep Editing and Share. A sheet over
/// the Library; Edit and Share close it, then the editor or the export sheet opens.
struct ShuffleCard: View {
    enum Action {
        case edit(VariantRef)
        case share(VariantRef)
    }

    /// Observed, so the offered photo shows once the Library's listing has it (at launch).
    @ObservedObject var library: LibraryModel
    /// Called with what to open; the sheet is closing.
    let act: (Action) -> Void
    @StateObject private var shuffle = ShuffleModel(session: .shared)
    /// Edit is choosing (or making) the variant: the card stays open and Edit can't run twice.
    @State private var opening = false
    /// The done screen's picture is held down: it shows the photo before the edit.
    @State private var holding = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Shuffle")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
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
            picture(photo, offer: offer)
            details(photo)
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
            ZStack {
                picture(photo, offer: offer)
                if holding { before(photo, offer: offer) }
            }
            .overlay(alignment: .bottom) {
                Text(holding ? "Before" : "Hold to see before")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(10)
                    .opacity(hasBefore(offer) ? 1 : 0)
            }
            .onLongPressGesture(minimumDuration: 60, maximumDistance: 80, perform: {}) { pressing in
                holding = pressing && hasBefore(offer)
            }
            .accessibilityAction(named: "Show before") { holding.toggle() }
            details(photo)
            Spacer(minLength: 0)
            doneButtons(offer)
        }
        .padding(.vertical)
    }

    /// A rematch's before is its earlier edit (the main variant); otherwise the photo as it
    /// opened, rendered once the day is done.
    private func hasBefore(_ offer: ShuffleDay.Offer) -> Bool { offer.rematch || shuffle.before != nil }

    @ViewBuilder private func before(_ photo: LibraryModel.LibraryPhoto?, offer: ShuffleDay.Offer) -> some View {
        if offer.rematch, let main = photo?.variants.first(where: \.isMain)?.picture {
            LibraryPhotoImage(picture: main, fill: false)
                .aspectRatio(main.aspect ?? 1.5, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
        } else if let data = shuffle.before, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
        }
    }

    @ViewBuilder private func details(_ photo: LibraryModel.LibraryPhoto?) -> some View {
        if let photo {
            VStack(spacing: 2) {
                Text(photo.name).font(.headline)
                if let date = photo.date {
                    Text(date.formatted(date: .long, time: .omitted)).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func doneButtons(_ offer: ShuffleDay.Offer) -> some View {
        VStack(spacing: 10) {
            Button { open(Action.edit) } label: {
                Label("Keep Editing", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button { open(Action.share) } label: {
                Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .disabled(opening)
        .padding(.horizontal)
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

    /// The picture of the variant Shuffle edits once chosen (the edit as it stands), else the
    /// main one, whole.
    private func picture(_ photo: LibraryModel.LibraryPhoto?, offer: ShuffleDay.Offer) -> some View {
        let shown = photo?.variants.first { $0.id == offer.variant }?.picture ?? photo?.picture
        // Fitted: the aspect isn't known until the preview has been read.
        return LibraryPhotoImage(picture: shown, fill: false)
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
