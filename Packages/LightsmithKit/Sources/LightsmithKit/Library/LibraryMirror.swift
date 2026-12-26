import Foundation

/// The database's mirror of the catalog (`LibraryDatabase`), kept up to date a photo at a time.
extension LightsmithLibrary {
    /// Brings the mirror up to date with the photos changed since last time: their records,
    /// previews or originals. `everything` also looks for what can change without a photo being
    /// marked: photos the database doesn't have yet (a new database, or a catalog it fell behind),
    /// rows for photos the catalog no longer has, and originals not on this device whose status
    /// moved on: arrived, uploaded, stopped being on its way, or (a download the system cleared
    /// from its cache) no longer here. Returns the keys whose rows changed (written or removed).
    @discardableResult
    public func updateMirror(everything: Bool = false) async -> Set<String> {
        var rebuild = entries.takeChanged()
        defer { entries.mirrored() }
        guard everything || !rebuild.isEmpty else { return [] }
        var removed: Set<String> = []
        if everything {
            let statuses: [String: String]
            do {
                statuses = try database.statuses()
            } catch {
                Self.log.error("Library database unreadable: \(error.localizedDescription, privacy: .public)")
                for key in rebuild { entries.touch(key) }
                return []
            }
            // Every photo's record and bookkeeping as the scans read them, not each entry.
            guard let photos = scan({ try entries.photos() }), let items = scan({ try entries.items() }) else {
                for key in rebuild { entries.touch(key) }
                return []
            }
            removed = Set(statuses.keys).filter { !entries.contains($0) }
            for key in entries.keys where !rebuild.contains(key) {
                guard let stored = statuses[key] else { rebuild.insert(key); continue }
                guard let item = items[key], let photo = photos[key] else { continue }
                let status = await originalStatus(of: item, seen: photo.originalSeen,
                                                  firstSeen: Date(timeIntervalSince1970: photo.firstSeen))
                if status.rawValue != stored { rebuild.insert(key) }
            }
        }
        let stored: [String: LibraryDatabase.Mirrored]
        do {
            stored = try database.mirrored(rebuild)
        } catch {
            Self.log.error("Library database unreadable: \(error.localizedDescription, privacy: .public)")
            for key in rebuild { entries.touch(key) }
            return []
        }
        var changes: [String: LibraryDatabase.Mirrored?] = [:]
        for key in removed { changes.updateValue(nil, forKey: key) }
        for key in rebuild {
            // Shapes already read stay known: nothing opens a preview whose version didn't change.
            for row in stored[key]?.variants ?? [] {
                if let aspect = row.aspect { LibraryListing.VariantEntry.rememberAspect(aspect, for: row.previewVersion) }
            }
            let mirrored = await LibraryListing.libraryPhoto(key, in: self).map(mirroredRows)
            // None, though the catalog has it: gone only if its entry reads with no live
            // variant. One that didn't read (the database busy, say) keeps its row and is
            // tried again next time, rather than leaving the Library screens until then.
            if mirrored == nil, entries.contains(key), entries[key].map({ $0.liveMain != nil }) ?? true {
                entries.touch(key)
                continue
            }
            if mirrored != stored[key] { changes.updateValue(mirrored, forKey: key) }
        }
        do {
            try database.write(changes, gone: Set(changes.keys.filter { !entries.contains($0) }))
        } catch {
            Self.log.error("Library database not written: \(error.localizedDescription, privacy: .public)")
            for key in changes.keys { entries.touch(key) }
            return []
        }
        if everything, changes.count > 100 {
            Self.log.notice("Mirror rebuilt: \(changes.count, privacy: .public) photos written")
        }
        return Set(changes.keys)
    }

    /// `key`'s original changed where its record didn't (downloaded, found again): the mirror
    /// rewrites its row next time.
    public func originalChanged(of key: String) { entries.touch(key) }

    /// Originals here may have gone (downloads cleared): every photo's row is checked next time.
    public func originalsChanged() {
        for key in entries.keys { entries.touch(key) }
    }

    private nonisolated func mirroredRows(_ photo: LibraryListing.LibraryPhoto) -> LibraryDatabase.Mirrored {
        let variants = photo.variants.enumerated().map { position, entry in
            LibraryDatabase.VariantRow(
                id: entry.id.uuidString, key: photo.id, position: position, name: entry.name, change: entry.change,
                previewVersion: entry.previewVersion, previewIsStandIn: entry.previewURL != previewURL(for: entry.ref),
                exportState: entry.state.rawValue, isMain: entry.isMain, isEdited: entry.isEdited, aspect: entry.aspect,
                edit: entry.edit.rawValue, hasMasks: entry.hasMasks, autoMissed: entry.autoMissed)
        }
        let row = LibraryDatabase.PhotoRow(
            key: photo.id, name: photo.name, captureDate: photo.date?.timeIntervalSince1970,
            mainVariant: photo.mainVariant.uuidString, originalStatus: photo.originalStatus.rawValue,
            camera: photo.camera.flatMap { try? Self.cameraEncoder.encode($0) },
            cameraModel: photo.camera?.model, lens: photo.camera?.lens, focalLength: photo.camera?.focalLength,
            aperture: photo.camera?.aperture, iso: photo.camera?.iso, filmSimulation: photo.camera?.filmSimulation)
        return LibraryDatabase.Mirrored(photo: row, variants: variants)
    }

    /// The library's own coders: sorted keys, so the same camera details always encode the same
    /// (no needless rewrites).
    private static let cameraEncoder = LibraryCoding.encoder()

    /// The mirrored photos of `keys` (every photo if nil), as the Library screens list them.
    /// Reads only the database: safe off the library's actor.
    public nonisolated func mirroredPhotos(_ keys: Set<String>? = nil) throws -> [String: LibraryListing.LibraryPhoto] {
        listed(Array(try database.mirrored(keys).values))
    }

    /// The newest photos as the Library screens list them, for the first look at launch
    /// (`LibraryDatabase.firstPage`); nil if that's every photo. Reads only the database.
    nonisolated func firstPagePhotos(_ count: Int) throws -> [String: LibraryListing.LibraryPhoto]? {
        try database.firstPage(count).map { listed(Array($0.values)) }
    }

    private nonisolated func listed(_ rows: [LibraryDatabase.Mirrored]) -> [String: LibraryListing.LibraryPhoto] {
        // Across the cores: every photo at launch (11,000 one at a time took an iPhone ~1.6 s).
        return parallelChunks(rows.count) { indices in
            let decoder = LibraryCoding.decoder()
            var photos: [String: LibraryListing.LibraryPhoto] = [:]
            for index in indices {
                let mirrored = rows[index]
                let key = mirrored.photo.key
                let folder = previewFolder(key)
                let variants = mirrored.variants.map { row in
                    LibraryListing.VariantEntry(key: key, row: row,
                                                previewURL: Self.previewURL(of: UUID(uuidString: row.id) ?? UUID(),
                                                                            full: row.previewIsStandIn, in: folder))
                }
                photos[key] = LibraryListing.LibraryPhoto(
                    id: key, name: mirrored.photo.name, date: mirrored.photo.captureDate.map(Date.init(timeIntervalSince1970:)),
                    mainVariant: UUID(uuidString: mirrored.photo.mainVariant) ?? UUID(), variants: variants,
                    originalStatus: OriginalStatus(rawValue: mirrored.photo.originalStatus) ?? .missing,
                    camera: mirrored.photo.camera.flatMap { try? decoder.decode(CameraInfo.self, from: $0) })
            }
            return photos
        }
    }
}
