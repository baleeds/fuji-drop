import LightsmithKit
import SwiftUI

/// Shuffle (docs/SHUFFLE-PLAN.md): today's photo to edit, the streak, Edit and Skip. A sheet
/// over the Library; Edit closes it and opens the editor on the variant Shuffle chose.
struct ShuffleCard: View {
    /// Observed, so the offered photo shows once the Library's listing has it (at launch).
    @ObservedObject var library: LibraryModel
    /// Called with the variant to edit; the sheet is closing.
    let edit: (VariantRef) -> Void
    @StateObject private var shuffle = ShuffleModel(session: .shared)
    /// Edit is choosing (or making) the variant: the card stays open and Edit can't run twice.
    @State private var opening = false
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
                    if let today = shuffle.today, today.streak > 0 {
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
            if let offer = today.offer {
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
            if let photo {
                VStack(spacing: 2) {
                    Text(photo.name).font(.headline)
                    if let date = photo.date {
                        Text(date.formatted(date: .long, time: .omitted)).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            buttons(offer, today: today)
        }
        .padding(.vertical)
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
            Button {
                opening = true
                Task {
                    defer { opening = false }
                    guard let ref = await shuffle.variantToEdit() else { return }
                    edit(ref)
                    dismiss()
                }
            } label: {
                Label(today.isDone ? "Edit Again" : "Edit", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(opening)

            if !today.isDone {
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
        }
        .padding(.horizontal)
    }
}
