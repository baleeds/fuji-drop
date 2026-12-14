import LightsmithKit
import SwiftUI
import UIKit

/// Photos-style paging through a list of zoomable photos (the Library viewer and the import
/// viewer), on a paging collection view:
/// - **Every page is in the layout**, so quick flicks carry on through as many photos as you
///   like, and a new drag can start mid-glide.
/// - **`current` follows your finger:** it changes as soon as a photo covers most of the
///   screen, so the header and strips keep up. Setting it from outside (a strip tap) scrolls
///   there.
/// - **Neighbours load ahead:** two each side are fetched at `.nearby` priority while you look
///   at one, and dropped if they scroll away first (`ImagePipeline`).
/// - **Zoom:** each page zooms on its own. Zoomed in, a drag pans first and pages at the
///   photo's edge. A page that leaves the screen goes back to fit.
/// - **Marks slide with their photo:** `overlay` draws a page's marks (keep circle, status)
///   on the photo as it sits at fit zoom, and moves with it while paging.
///
/// `version(id)` says when a page's picture changed (a preview arrived, an edit was saved):
/// that page loads again without losing its place.
struct PhotoPager<ID: Hashable, Overlay: View>: View {
    let pages: [ID]
    @Binding var current: ID
    var version: (ID) -> AnyHashable = { _ in 0 }
    var maxZoom: CGFloat = 4
    /// Delivers `id`'s picture at about `pixels` on its long side, possibly more than once (a
    /// quick one, then a sharp one). `.nearby` requests are fetches ahead, whose result isn't
    /// shown; they should go through `ImagePipeline` so the page finds them cached.
    let load: @MainActor (ID, Int, ImagePipeline.Priority, @escaping @MainActor (UIImage) -> Void) async -> Void
    /// A page's marks, laid over the photo as it sits at fit zoom (centred in the page), given
    /// that size and the page's.
    @ViewBuilder let overlay: (ID, _ fitted: CGSize, _ page: CGSize) -> Overlay

    /// Black space between photos while one slides over the other.
    static var gap: CGFloat { 20 }

    @StateObject private var scroll = PagerScroll()

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                PagerCollection(pages: pages, current: $current, version: version, maxZoom: maxZoom,
                                load: load, scroll: scroll)
                    // Wider than the screen by the gap, so pages snap with the gap between them.
                    .frame(width: geo.size.width + Self.gap, height: geo.size.height)
                PagerOverlays(scroll: scroll, pages: pages, size: geo.size, overlay: overlay)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
        }
    }
}

/// Where the pager is scrolled, and each page's photo size at fit zoom, for the marks layer.
@MainActor
final class PagerScroll: ObservableObject {
    @Published var offset: CGFloat = 0
    @Published var fitted: [AnyHashable: CGSize] = [:]
}

/// The marks of the pages on screen, placed over their photos as they scroll.
private struct PagerOverlays<ID: Hashable, Overlay: View>: View {
    @ObservedObject var scroll: PagerScroll
    let pages: [ID]
    let size: CGSize
    let overlay: (ID, CGSize, CGSize) -> Overlay

    var body: some View {
        let pageWidth = size.width + PhotoPager<ID, Overlay>.gap
        let first = max(0, Int((scroll.offset / max(pageWidth, 1)).rounded(.down)))
        ZStack(alignment: .topLeading) {
            ForEach(Array(pages.enumerated().dropFirst(first).prefix(2)), id: \.element) { index, id in
                let fitted = scroll.fitted[AnyHashable(id)] ?? .zero
                overlay(id, fitted, size)
                    .frame(width: fitted.width, height: fitted.height)
                    .frame(width: size.width, height: size.height)
                    .offset(x: CGFloat(index) * pageWidth - scroll.offset)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

// MARK: - Collection view

private struct PagerCollection<ID: Hashable>: UIViewRepresentable {
    let pages: [ID]
    @Binding var current: ID
    let version: (ID) -> AnyHashable
    let maxZoom: CGFloat
    let load: @MainActor (ID, Int, ImagePipeline.Priority, @escaping @MainActor (UIImage) -> Void) async -> Void
    let scroll: PagerScroll

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PagerCollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = PhotoPager<ID, EmptyView>.gap
        layout.sectionInset = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: PhotoPager<ID, EmptyView>.gap)
        let view = PagerCollectionView(frame: .zero, collectionViewLayout: layout)
        view.isPagingEnabled = true
        view.showsHorizontalScrollIndicator = false
        view.backgroundColor = .black
        view.contentInsetAdjustmentBehavior = .never
        view.alwaysBounceHorizontal = true
        view.register(PageCell.self, forCellWithReuseIdentifier: PageCell.reuseID)
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: PagerCollectionView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.apply(pages: pages, current: current)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegateFlowLayout, UICollectionViewDataSourcePrefetching {
        var parent: PagerCollection?
        private weak var view: PagerCollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<Int, ID>?
        private var versions: [ID: AnyHashable] = [:]
        private var prefetches: [ID: Task<Void, Never>] = [:]
        /// The page `current` was last set to from here (scrolling), so its echo doesn't scroll.
        private var reported: ID?
        /// Scrolling to a page set from outside: the pages passed on the way aren't reported.
        private var jumping = false
        private var lastSize: CGSize = .zero

        func attach(_ view: PagerCollectionView) {
            self.view = view
            view.delegate = self
            view.prefetchDataSource = self
            dataSource = UICollectionViewDiffableDataSource(collectionView: view) { [weak self] view, path, id in
                let cell = view.dequeueReusableCell(withReuseIdentifier: PageCell.reuseID, for: path) as! PageCell
                self?.configure(cell, id)
                return cell
            }
            view.onResize = { [weak self] in self?.resized() }
        }

        private func configure(_ cell: PageCell, _ id: ID) {
            guard let parent else { return }
            let version = parent.version(id)
            let scroll = parent.scroll
            cell.zoom.maximumZoomScale = parent.maxZoom
            // Laid out during SwiftUI's update at times: published just after.
            cell.zoom.onFitted = { size in DispatchQueue.main.async { scroll.fitted[AnyHashable(id)] = size } }
            let pixels = pixels
            cell.show(id: AnyHashable(id), version: version) { [load = parent.load] deliver in
                await load(id, pixels, .visible, deliver)
            }
        }

        /// The screen's long edge in pixels: what a page shows at fit zoom.
        private var pixels: Int {
            let size = view?.bounds.size ?? .zero
            let scale = view?.traitCollection.displayScale ?? 3
            return Int(max(size.width, size.height) * scale)
        }

        // MARK: Updates from SwiftUI

        func apply(pages: [ID], current: ID) {
            guard let dataSource, let view else { return }
            var snapshot = NSDiffableDataSourceSnapshot<Int, ID>()
            snapshot.appendSections([0])
            snapshot.appendItems(pages)
            let old = dataSource.snapshot()
            let changed = pages.filter { id in
                let version = parent?.version(id) ?? AnyHashable(0)
                defer { versions[id] = version }
                return versions[id] != nil && versions[id] != version && old.itemIdentifiers.contains(id)
            }
            if !changed.isEmpty { snapshot.reconfigureItems(changed) }
            if old.itemIdentifiers != pages || !changed.isEmpty {
                dataSource.apply(snapshot, animatingDifferences: false)
            }
            // Moved from outside (a strip tap, a delete): go there. Its own scrolling's echo
            // (current == reported) doesn't move it.
            if current != reported, let index = pages.firstIndex(of: current), view.bounds.width > 0,
               !view.isTracking, !view.isDecelerating {
                reported = current
                let shown = Int((view.contentOffset.x / pageWidth).rounded())
                if shown != index {
                    let animated = abs(shown - index) == 1 && view.window != nil
                    jumping = animated
                    view.setContentOffset(CGPoint(x: CGFloat(index) * pageWidth, y: 0), animated: animated)
                    if !animated { publishOffset() }
                }
            }
        }

        private var pageWidth: CGFloat { max((view?.bounds.width ?? 1), 1) }

        /// A new size (first layout, rotation, the page area growing or shrinking): keep the
        /// page that's on screen in place. Mid-drag or mid-glide, only the layout changes, so
        /// the scroll carries on to its page.
        private func resized() {
            guard let view, view.bounds.size != lastSize, view.bounds.width > 0 else { return }
            let oldWidth = lastSize.width
            lastSize = view.bounds.size
            view.collectionViewLayout.invalidateLayout()
            guard !view.isTracking, !view.isDecelerating, !jumping else { return }
            view.layoutIfNeeded()
            let index: Int
            if oldWidth > 0 {
                index = Int((view.contentOffset.x / oldWidth).rounded())
            } else if let current = parent?.current, let i = parent?.pages.firstIndex(of: current) {
                index = i
                reported = current
            } else {
                index = 0
            }
            view.contentOffset = CGPoint(x: CGFloat(index) * pageWidth, y: 0)
            publishOffset()
        }

        private func publishOffset() {
            guard let view, let scroll = parent?.scroll else { return }
            let offset = view.contentOffset.x
            DispatchQueue.main.async { scroll.offset = offset }
        }

        // MARK: Layout

        func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> CGSize {
            // A page is the screen; the collection view is wider by the gap.
            CGSize(width: collectionView.bounds.width - PhotoPager<ID, EmptyView>.gap, height: collectionView.bounds.height)
        }

        // MARK: Scrolling

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { jumping = false }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { jumping = false }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let parent, scrollView.bounds.width > 0 else { return }
            let moving = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            // Set from outside, this runs inside SwiftUI's update: publish just after.
            if moving || jumping { parent.scroll.offset = scrollView.contentOffset.x } else { publishOffset() }
            guard !jumping, moving else { return }
            // Whichever photo covers most of the screen is current, live.
            let index = Int((scrollView.contentOffset.x / pageWidth).rounded())
            guard parent.pages.indices.contains(index) else { return }
            let id = parent.pages[index]
            if id != reported {
                reported = id
                if parent.current != id { parent.current = id }
            }
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                            forItemAt indexPath: IndexPath) {
            // Off the screen: back to fit for next time.
            (cell as? PageCell)?.resetZoom()
        }

        // MARK: Fetching ahead

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard let parent else { return }
            for path in indexPaths {
                guard let id = dataSource?.itemIdentifier(for: path), prefetches[id] == nil else { continue }
                let load = parent.load, pixels = pixels
                prefetches[id] = Task { await load(id, pixels, .nearby) { _ in } }
            }
            // Fetching ahead only matters a few pages out; forget old ones.
            if prefetches.count > 8 {
                let keep = Set(indexPaths.compactMap { dataSource?.itemIdentifier(for: $0) })
                for (id, task) in prefetches where !keep.contains(id) {
                    task.cancel()
                    prefetches[id] = nil
                }
            }
        }

        func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            for path in indexPaths {
                guard let id = dataSource?.itemIdentifier(for: path) else { continue }
                prefetches.removeValue(forKey: id)?.cancel()
            }
        }
    }
}

/// The paging collection view; turns off iOS 26's back swipe from anywhere in the content
/// while it's on screen, so a sideways drag pages instead of navigating back (the edge swipe
/// still goes back).
final class PagerCollectionView: UICollectionView {
    var onResize: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onResize?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { navigationController?.interactiveContentPopGestureRecognizer?.isEnabled = false }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { navigationController?.interactiveContentPopGestureRecognizer?.isEnabled = true }
    }

    private var navigationController: UINavigationController? {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let nav = next as? UINavigationController { return nav }
            if let vc = next as? UIViewController, let nav = vc.navigationController { return nav }
            responder = next
        }
        return nil
    }
}

/// One page: a zoomable photo.
private final class PageCell: UICollectionViewCell {
    static let reuseID = "PhotoPage"
    let zoom = ZoomingScrollView(image: UIImage(), group: nil, maxZoom: 4)
    private var id: AnyHashable?
    private var version: AnyHashable?
    private var task: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .black
        zoom.frame = contentView.bounds
        zoom.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(zoom)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `id`'s picture. The same page with a new version keeps its picture until the new
    /// one arrives; a different page starts blank.
    func show(id: AnyHashable, version: AnyHashable,
              load: @escaping @MainActor (@escaping @MainActor (UIImage) -> Void) async -> Void) {
        guard id != self.id || version != self.version else { return }
        if id != self.id {
            zoom.setImage(UIImage())
            zoom.apply(.fit, animated: false)
        }
        self.id = id
        self.version = version
        task?.cancel()
        task = Task { @MainActor [weak self] in
            await load { image in
                guard let self, self.id == id, !Task.isCancelled else { return }
                self.zoom.setImage(image)
            }
        }
    }

    func resetZoom() {
        if zoom.zoomScale > zoom.minimumZoomScale { zoom.apply(.fit, animated: false) }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        task?.cancel()
        task = nil
        id = nil
        version = nil
        zoom.onFitted = nil
        zoom.setImage(UIImage())
    }
}
