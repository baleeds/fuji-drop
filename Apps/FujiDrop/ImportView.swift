import FujiDropKit
import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    @StateObject private var model = ImportModel()

    var body: some View {
        NavigationStack {
            ImportContent(model: model, camera: model.camera)
        }
    }
}

/// Navigation values.
struct DayRef: Hashable { let id: String }
struct MomentRef: Hashable { let ids: [String] }

private struct ImportContent: View {
    @ObservedObject var model: ImportModel
    @ObservedObject var camera: CameraSession
    @State private var showSettings = false

    var body: some View {
        Group {
            if model.library != nil {
                DaysFeed(model: model)
            } else {
                ConnectView(camera: camera, phoneStatus: model.phoneStatus,
                            connect: { Task { await camera.start() } },
                            cancelPhone: { model.reset() },
                            pickedFromPhone: { urls, folder in model.importFromPhone(urls, folder: folder) })
            }
        }
        .navigationTitle(model.library != nil ? "Fuji Drop" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.library != nil {
                ToolbarItem(placement: .topBarTrailing) { SettingsButton(showSettings: $showSettings) }
            }
        }
        .onChange(of: camera.catalogComplete) {
            if camera.catalogComplete {
                model.catalogReady()
            } else if model.library == .camera {
                model.reset()
            }
        }
        .sheet(isPresented: $showSettings) {
            TuningView(grouper: $model.grouper, cacheUsage: model.cacheUsage, log: camera.log,
                       clearCache: model.clearCache,
                       disconnectTitle: model.library?.closeTitle ?? "Close") {
                showSettings = false
                model.close()
            }
            .presentationDetents([.medium, .large])
        }
        .navigationDestination(for: DayRef.self) { ref in
            MomentsFeed(model: model, dayID: ref.id, showSettings: $showSettings)
        }
        .navigationDestination(for: MomentRef.self) { ref in
            MomentDetailView(model: model, ids: ref.ids)
        }
    }
}

struct SettingsButton: View {
    @Binding var showSettings: Bool
    var body: some View {
        Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
            .accessibilityLabel("Settings")
    }
}

/// Small time + frame-count label laid over a photo.
struct PhotoLabel: View {
    let title: String
    var count: Int = 1

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            if count > 1 {
                Image(systemName: "square.stack").imageScale(.small)
                Text("\(count)")
            }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.45), in: Capsule())
        .padding(10)
    }
}

// MARK: - Days

private struct DaysFeed: View {
    @ObservedObject var model: ImportModel

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(model.days) { day in
                    NavigationLink(value: DayRef(id: day.id)) {
                        DayCollage(model: model, day: day)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 16)
        }
        .onAppear { model.loadDaySamples() }
    }
}

/// One large photo and two small ones, spread across the day, with the date over the photo.
private struct DayCollage: View {
    @ObservedObject var model: ImportModel
    let day: ImportModel.Day

    var body: some View {
        let samples = day.sampleIDs
        GeometryReader { geo in
            HStack(spacing: 2) {
                PreviewImage(shot: samples.first.flatMap { model.shots[$0] })
                    .frame(width: samples.count > 1 ? geo.size.width * 2 / 3 - 1 : geo.size.width)
                if samples.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(samples.dropFirst(), id: \.self) { id in
                            PreviewImage(shot: model.shots[id])
                        }
                    }
                    .frame(width: geo.size.width / 3 - 1)
                }
            }
        }
        .frame(height: 280)
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                .frame(height: 90)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(day.title).font(.title3.weight(.semibold))
                Text(subtitle).font(.caption)
            }
            .foregroundStyle(.white)
            .padding(14)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        let shots = day.shotIDs.count == 1 ? "1 shot" : "\(day.shotIDs.count) shots"
        return [shots, model.dayTimeSpan(day)].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Moments of one day

private struct MomentsFeed: View {
    @ObservedObject var model: ImportModel
    let dayID: String
    @Binding var showSettings: Bool

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(model.moments, id: \.first) { ids in
                    NavigationLink(value: MomentRef(ids: ids)) {
                        MomentTile(model: model, ids: ids)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.dayProcessed < model.order.count { progress }
        }
        .navigationTitle(model.days.first { $0.id == dayID }?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { SettingsButton(showSettings: $showSettings) }
        .onAppear { if model.selectedDayID != dayID { model.select(dayID: dayID) } }
    }

    private var progress: some View {
        VStack(spacing: 4) {
            ProgressView(value: Double(model.dayProcessed), total: Double(max(model.order.count, 1)))
            Text(progressText).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var progressText: String {
        var text = "Reading previews \(model.dayProcessed) of \(model.order.count)"
        if let left = model.previewTimeRemaining {
            text += left < 60 ? " · about \(Int(left.rounded())) s" : " · about \(Int((left / 60).rounded())) min"
        }
        return text
    }
}

/// A moment as one full-width photo (its middle frame for now; the suggested pick later).
private struct MomentTile: View {
    @ObservedObject var model: ImportModel
    let ids: [String]

    var body: some View {
        let hero = ids[ids.count / 2]
        PreviewImage(shot: model.shots[hero])
            .aspectRatio(model.aspect(hero), contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                PhotoLabel(title: time, count: ids.count)
            }
            .contentShape(Rectangle())
    }

    private var time: String {
        ids.first.flatMap { model.shots[$0]?.date }?.formatted(date: .omitted, time: .shortened) ?? ""
    }
}

// MARK: - Connect

private struct ConnectView: View {
    @ObservedObject var camera: CameraSession
    /// Progress while finding photos on the phone.
    let phoneStatus: String?
    let connect: () -> Void
    let cancelPhone: () -> Void
    /// Picked URLs, and whether they're folders (searched with subfolders) or files.
    let pickedFromPhone: ([URL], Bool) -> Void

    @State private var showPicker = false
    @State private var pickFolder = true

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.on.rectangle").font(.system(size: 48)).foregroundStyle(.secondary)
            Text(status).font(.headline).multilineTextAlignment(.center)
            if let phoneStatus {
                ProgressView()
                if !phoneStatus.isEmpty {
                    Text(phoneStatus).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel, action: cancelPhone).buttonStyle(.bordered)
            } else if camera.phase == .idle {
                Button("Connect camera", action: connect).buttonStyle(.borderedProminent)
                phoneMenu
            } else if case .failed = camera.phase {
                Button("Try again", action: connect).buttonStyle(.bordered)
                phoneMenu
            } else {
                ProgressView()
                if case .loadingCatalog = camera.phase {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(catalogProgress)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("X-T1: USB mode MTP(PTP), connect with a USB-C to micro-USB data cable, turn the camera on. Or choose photos already on the phone, an SD card reader or iCloud Drive.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(32)
        .fileImporter(isPresented: $showPicker,
                      allowedContentTypes: pickFolder ? [.folder] : [.image],
                      allowsMultipleSelection: !pickFolder) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty:
                pickedFromPhone(urls, pickFolder)
            case .success:
                break
            case .failure(let error):
                camera.record("Phone picker failed: \(error.localizedDescription)")
            }
        }
        .onChange(of: camera.phase) {
            if case .loadingCatalog = camera.phase, catalogStart == nil { catalogStart = Date() }
            if camera.phase == .idle { catalogStart = nil }
        }
    }

    @State private var catalogStart: Date?

    /// Photos already on the phone (Files app): a whole folder with its subfolders, or files.
    private var phoneMenu: some View {
        Menu {
            Button { pick(folder: true) } label: {
                Label("Folder (with subfolders)", systemImage: "folder")
            }
            Button { pick(folder: false) } label: {
                Label("Individual photos", systemImage: "photo.on.rectangle")
            }
        } label: {
            Label("Choose from phone", systemImage: "iphone")
        }
        .buttonStyle(.bordered)
    }

    private func pick(folder: Bool) {
        pickFolder = folder
        showPicker = true
    }

    /// "412 files · 6 s": a running count, since iOS can't tell us the total up front.
    private var catalogProgress: String {
        let elapsed = catalogStart.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let files = camera.files.count == 1 ? "1 file" : "\(camera.files.count) files"
        return "\(files) found · \(elapsed) s"
    }

    private var status: String {
        if phoneStatus != nil { return "Finding photos on the phone…" }
        switch camera.phase {
        case .idle: return "Connect your camera"
        case .waitingForAuthorization: return "Waiting for permission…"
        case .searching: return "Looking for the camera…"
        case .opening(let n): return "Opening \(n)…"
        case .loadingCatalog(let n): return "Reading \(n)'s card…"
        case .ready(let n): return "\(n) ready"
        case .failed(let reason): return reason
        }
    }
}

