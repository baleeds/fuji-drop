@testable import LightsmithKit
import XCTest

/// One change written to many photos (a paste, a preset) and undone in one go
/// (docs/PRESETS-PLAN.md, B2), with `LibraryOutboxTests`' library, clock and helpers.
extension LibraryOutboxTests {
    func testMainVariantsChangedAndUndoneTogether() async throws {
        let (phone, _) = try library("iPhone")
        var items: [LibraryPhotoItem] = []
        for n in 1...3 { items.append(try await phone.keep(try keepRequest(n))) }
        try await phone.updateVariant(items[0].mainVariant, of: items[0].key, settings: exposure(0.2), auto: .some(exposure(0.1)))

        let edit = await phone.apply(items.map {
            VariantChange(key: $0.key, variant: $0.mainVariant, settings: exposure(0.9),
                          auto: $0 == items[2] ? .some(exposure(0.4)) : nil)
        })
        XCTAssertEqual(edit.writes.count, 3)
        XCTAssertTrue(edit.skipped.isEmpty)
        for item in items {
            let stored = try await storedVariant(item.mainVariant, of: item)
            XCTAssertEqual(stored?.settings, exposure(0.9))
        }
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 0, "sent in the one flush")

        let left = await phone.undo(edit)
        XCTAssertTrue(left.isEmpty)
        let first = try await storedVariant(items[0].mainVariant, of: items[0])
        XCTAssertEqual(first?.settings, exposure(0.2))
        XCTAssertEqual(first?.auto, exposure(0.1), "the baseline it had")
        let last = try await storedVariant(items[2].mainVariant, of: items[2])
        XCTAssertEqual(last?.settings, EditSettings())
        XCTAssertNil(last?.auto, "the baseline Auto made for the paste goes too")
    }

    func testNewVariantsGoWithUndo() async throws {
        let (phone, _) = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1)), b = try await phone.keep(try keepRequest(2))
        let edit = await phone.apply([a, b].map { VariantChange(key: $0.key, variant: nil, settings: exposure(0.5)) })
        XCTAssertEqual(edit.writes.filter { $0.before == nil }.count, 2)
        for item in [a, b] {
            let live = await phone.variants(of: item.key)
            XCTAssertEqual(live.count, 2)
            let main = await phone.mainVariant(of: item.key)
            XCTAssertEqual(main?.id, item.mainVariant, "a new variant isn't made main")
        }
        await phone.undo(edit)
        for item in [a, b] {
            let live = await phone.variants(of: item.key).map(\.id)
            XCTAssertEqual(live, [item.mainVariant])
        }
    }

    func testAPhotoThatFailsDoesNotStopTheRest() async throws {
        let (phone, _) = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let edit = await phone.apply([
            VariantChange(key: "gone", variant: UUID(), settings: exposure(0.5)),
            VariantChange(key: a.key, variant: a.mainVariant, settings: exposure(0.5)),
            VariantChange(key: a.key, variant: a.mainVariant, settings: exposure(0.5)),  // no change: not counted
        ])
        XCTAssertEqual(edit.skipped.map(\.key), ["gone"])
        XCTAssertEqual(edit.writes.map(\.ref.key), [a.key])
    }

    /// Edited in the editor while the paste was reading it: that edit stays.
    func testAVariantChangedWhilePastingIsLeft() async throws {
        let (phone, _) = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1)), b = try await phone.keep(try keepRequest(2))
        let liveA = await phone.variant(a.mainVariant, of: a.key), liveB = await phone.variant(b.mainVariant, of: b.key)
        let readA = try XCTUnwrap(liveA), readB = try XCTUnwrap(liveB)
        try await phone.updateVariant(a.mainVariant, of: a.key, settings: exposure(-0.3))

        let edit = await phone.apply([(a, readA), (b, readB)].map {
            VariantChange(key: $0.0.key, variant: $0.0.mainVariant, settings: exposure(0.9), expected: .init($0.1))
        })
        XCTAssertEqual(edit.skipped.map(\.key), [a.key])
        XCTAssertEqual(edit.skipped.first?.reason, "changed while pasting")
        XCTAssertEqual(edit.writes.map(\.ref.key), [b.key])
        let stored = try await storedVariant(a.mainVariant, of: a)
        XCTAssertEqual(stored?.settings, exposure(-0.3))
    }

    /// Pasted on the phone while the Mac edits one of the same photos: undo leaves the Mac's
    /// edit, puts the other photo back, and both devices end up agreeing.
    func testUndoLeavesAnEditMadeElsewhere() async throws {
        let (phone, _) = try library("iPhone"), (mac, _) = try library("MacBook")
        let a = try await phone.keep(try keepRequest(1)), b = try await phone.keep(try keepRequest(2))
        try await mac.reconcile()

        clock.advance(10)
        let edit = await phone.apply([a, b].map { VariantChange(key: $0.key, variant: $0.mainVariant, settings: exposure(0.9)) })
        try await mac.reconcile()
        clock.advance(10)
        try await mac.updateVariant(a.mainVariant, of: a.key, settings: exposure(-0.3))
        try await phone.reconcile()

        clock.advance(10)
        let left = await phone.undo(edit)
        XCTAssertEqual(left, [VariantRef(key: a.key, id: a.mainVariant)])
        try await mac.reconcile()
        for library in [phone, mac] {
            let edited = await library.variant(a.mainVariant, of: a.key)
            XCTAssertEqual(edited?.settings, exposure(-0.3))
            let undone = await library.variant(b.mainVariant, of: b.key)
            XCTAssertEqual(undone?.settings, EditSettings())
        }
    }

    func testUndoReportsAVariantDeletedSince() async throws {
        let (phone, _) = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let second = try await phone.duplicateVariant(a.mainVariant, of: a.key)
        let edit = await phone.apply([
            VariantChange(key: a.key, variant: second.id, settings: exposure(0.5)),
            VariantChange(key: a.key, variant: nil, settings: exposure(0.5)),
        ])
        try await phone.deleteVariant(second.id, of: a.key)
        let made = try XCTUnwrap(edit.writes.first { $0.before == nil })
        try await phone.deleteVariant(made.ref.id, of: a.key)
        let left = await phone.undo(edit)
        XCTAssertEqual(left, [VariantRef(key: a.key, id: second.id)], "the rewritten one can't come back; the made one is just gone")
    }

    /// A photo gone, and one whose original won't read: both reported, nothing written.
    func testPasteReportsWhatItCouldNotPasteOnto() async throws {
        let (phone, _) = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        var edit = EditSettings()
        edit.exposure = 0.5
        let outcome = await phone.paste(CopiedEdit(settings: edit), choices: .defaults,
                                        onto: [VariantRef(key: a.key, id: a.mainVariant), VariantRef(key: "gone", id: UUID())],
                                        original: { _ in throw CocoaError(.fileReadCorruptFile) })
        XCTAssertTrue(outcome.edit.writes.isEmpty)
        XCTAssertEqual(Set(outcome.failures.map(\.key)), [a.key, "gone"])
        let main = await phone.mainVariant(of: a.key)
        XCTAssertEqual(main?.settings, EditSettings())
    }

    /// Stopped part way: the photos it never reached are reported as stopped.
    func testAStoppedPasteReportsTheRestAsStopped() async throws {
        let (phone, _) = try library("iPhone")
        var items: [LibraryPhotoItem] = []
        for n in 1...3 { items.append(try await phone.keep(try keepRequest(n))) }
        var edit = EditSettings()
        edit.exposure = 0.5
        let paste = Task {
            await phone.paste(CopiedEdit(settings: edit), choices: .defaults,
                              onto: items.map { VariantRef(key: $0.key, id: $0.mainVariant) },
                              original: { _ in
                                  try await Task.sleep(for: .seconds(30))
                                  throw CocoaError(.fileReadCorruptFile)
                              })
        }
        try await Task.sleep(for: .milliseconds(100))
        paste.cancel()
        let outcome = await paste.value
        XCTAssertTrue(outcome.edit.writes.isEmpty)
        XCTAssertEqual(outcome.failures.map(\.key), items.map(\.key))
        XCTAssertEqual(Set(outcome.failures.map(\.reason)), ["stopped"])
    }
}
