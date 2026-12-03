import SwiftUI
import UIKit

/// Where a zoomable image is looking: zoom scale (1 = fit) and the visible centre in image
/// coordinates (0…1). Independent of view and image size, so it can be shared between panes.
struct Viewport: Equatable {
    var zoom: CGFloat
    var center: CGPoint

    static let fit = Viewport(zoom: 1, center: CGPoint(x: 0.5, y: 0.5))
}

/// Locks zoom and pan across several zoomable images (the compare view). A pane that loads a
/// new image later picks up the group's current viewport.
@MainActor
final class ZoomGroup {
    private(set) var viewport: Viewport?
    private var members: [Member] = []

    private struct Member { weak var view: ZoomingScrollView? }

    func register(_ view: ZoomingScrollView) {
        members.removeAll { $0.view == nil || $0.view === view }
        members.append(Member(view: view))
    }

    func changed(_ viewport: Viewport, by source: ZoomingScrollView, animated: Bool) {
        self.viewport = viewport
        for member in members {
            if let view = member.view, view !== source { view.apply(viewport, animated: animated) }
        }
    }
}

/// Pinch and double-tap zoom backed by UIScrollView, so the zoom anchors on the pinch centre and
/// continues from the current scale (SwiftUI's MagnifyGesture restarts at 1.0 for each pinch).
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    var group: ZoomGroup?
    /// Maximum zoom over fit. Panes in one group should share it so they stay in step.
    var maxZoom: CGFloat = 4
    /// Horizontal swipe while not zoomed in: +1 for next (swipe left), -1 for previous.
    var onSwipe: ((Int) -> Void)?
    /// The part of the image on screen (normalized, top-left origin), whenever it changes.
    var onVisibleRect: ((CGRect) -> Void)?
    /// A single tap, at a normalized point in the image.
    var onTap: ((CGPoint) -> Void)?
    /// Press and hold (true) and release (false).
    var onHold: ((Bool) -> Void)?
    /// A sharper rendering of part of the image, drawn over it (normalized rect).
    var detail: (image: UIImage, rect: CGRect)?

    func makeUIView(context: Context) -> ZoomingScrollView {
        ZoomingScrollView(image: image, group: group, maxZoom: maxZoom)
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        view.onVisibleRect = onVisibleRect
        view.onTap = onTap
        view.onHold = onHold
        view.setImage(image)
        view.setDetail(detail)
        view.maximumZoomScale = maxZoom
        view.onSwipe = onSwipe
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    weak var group: ZoomGroup?
    private let imageView = UIImageView()
    private var laidOutSize: CGSize = .zero
    /// Set while applying a viewport from the group, so the change isn't echoed back.
    private var applying = false
    var onSwipe: ((Int) -> Void)?
    var onVisibleRect: ((CGRect) -> Void)?
    var onTap: ((CGPoint) -> Void)? { didSet { singleTap.isEnabled = onTap != nil } }
    var onHold: ((Bool) -> Void)? { didSet { hold.isEnabled = onHold != nil } }
    private let singleTap = UITapGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    private let detailView = UIImageView()
    private var lastVisible: CGRect?
    private let swipeLeft = UISwipeGestureRecognizer()
    private let swipeRight = UISwipeGestureRecognizer()
    private let swipeDelegate = SwipeDelegate()

    init(image: UIImage, group: ZoomGroup?, maxZoom: CGFloat) {
        super.init(frame: .zero)
        self.group = group
        imageView.image = image
        addSubview(imageView)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = maxZoom
        bouncesZoom = true
        decelerationRate = .fast
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        singleTap.addTarget(self, action: #selector(tapped(_:)))
        singleTap.require(toFail: doubleTap)
        singleTap.isEnabled = false
        addGestureRecognizer(singleTap)
        hold.addTarget(self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.3
        hold.allowableMovement = 8
        hold.isEnabled = false
        addGestureRecognizer(hold)
        detailView.isHidden = true
        // Zoomed past 1:1, show hard-edged pixels (for reading exact values off the scopes).
        detailView.layer.magnificationFilter = .nearest
        imageView.addSubview(detailView)

        // Swipes step between frames, only at fit zoom (when zoomed, a drag pans instead).
        swipeDelegate.shouldBegin = { [weak self] in
            guard let self else { return false }
            return self.onSwipe != nil && self.zoomScale <= self.minimumZoomScale + 0.01
        }
        for (swipe, direction) in [(swipeLeft, UISwipeGestureRecognizer.Direction.left), (swipeRight, .right)] {
            swipe.direction = direction
            swipe.delegate = swipeDelegate
            swipe.addTarget(self, action: #selector(swiped(_:)))
            addGestureRecognizer(swipe)
        }
        group?.register(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Where this pane was looking when its image was swapped, restored once the new image is
    /// laid out.
    private var keptViewport: Viewport?

    /// Swaps the image and keeps looking at the same spot: compare's full-resolution RAW
    /// replacing the preview, or another frame of the same scene, must not reset the zoom.
    func setImage(_ image: UIImage) {
        guard imageView.image !== image else { return }
        // The image view's frame depends only on the fitted size: when that doesn't change, swap
        // in place, so a pinch or pan in progress carries on (the editor re-renders as you edit).
        if laidOutSize != .zero, fittedSize(for: image.size) == fittedSize() {
            imageView.image = image
            return
        }
        if laidOutSize != .zero, contentSize.width > 0 { keptViewport = viewport }
        imageView.image = image
        laidOutSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Fit the image to the view at zoom 1 whenever the view size or image changes, then
        // return to this pane's own viewport (else the group's). The reset is never reported
        // to the group: if it were (mid-pan, finger down), the other pane would jump to fit.
        if bounds.size != laidOutSize, bounds.width > 0, bounds.height > 0 {
            // The view itself was resized (the editor's scopes shown or hidden): keep looking
            // at the same spot, at the same zoom, rather than falling back to fit.
            if keptViewport == nil, laidOutSize != .zero, contentSize.width > 0, zoomScale > minimumZoomScale + 0.01 {
                keptViewport = viewport(in: laidOutSize)
            }
            laidOutSize = bounds.size
            let restore = keptViewport ?? group?.viewport
            keptViewport = nil
            applying = true
            zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: fittedSize())
            contentSize = imageView.frame.size
            centerContent()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
            applying = false
            if let restore { apply(restore, animated: false) }
            layoutDetail()
            reportVisible()
        }
    }

    // MARK: Editor additions

    private var detailRect: CGRect = .zero

    /// Draws `detail` over the image at its normalized rect (nil hides it).
    func setDetail(_ detail: (image: UIImage, rect: CGRect)?) {
        guard let detail else {
            detailView.isHidden = true
            detailView.image = nil
            return
        }
        guard detailView.image !== detail.image || detailRect != detail.rect else { return }
        detailView.image = detail.image
        detailRect = detail.rect
        detailView.isHidden = false
        layoutDetail()
    }

    private func layoutDetail() {
        // In the image view's own (unzoomed) coordinates; its transform does the zoom.
        let size = imageView.bounds.size
        detailView.frame = CGRect(x: detailRect.minX * size.width, y: detailRect.minY * size.height,
                                  width: detailRect.width * size.width, height: detailRect.height * size.height)
    }

    /// The visible part of the image, normalized.
    var visibleRect: CGRect {
        guard contentSize.width > 0, contentSize.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let r = CGRect(x: contentOffset.x / contentSize.width, y: contentOffset.y / contentSize.height,
                       width: bounds.width / contentSize.width, height: bounds.height / contentSize.height)
        return r.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func reportVisible() {
        guard let onVisibleRect else { return }
        let r = visibleRect
        if let last = lastVisible, abs(last.minX - r.minX) < 0.001, abs(last.minY - r.minY) < 0.001,
           abs(last.width - r.width) < 0.001, abs(last.height - r.height) < 0.001 { return }
        lastVisible = r
        onVisibleRect(r)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let p = tap.location(in: imageView), size = imageView.bounds.size
        guard size.width > 0, size.height > 0, imageView.bounds.contains(p) else { return }
        onTap?(CGPoint(x: p.x / size.width, y: p.y / size.height))
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        switch press.state {
        case .began: onHold?(true)
        case .ended, .cancelled, .failed: onHold?(false)
        default: break
        }
    }

    private func fittedSize() -> CGSize { fittedSize(for: imageView.image?.size ?? .zero) }

    private func fittedSize(for size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        let s = min(bounds.width / size.width, bounds.height / size.height)
        // Whole points, so re-renders of the same picture compare equal.
        return CGSize(width: (size.width * s).rounded(), height: (size.height * s).rounded())
    }

    /// Keep the image centred while it is smaller than the view (letterboxing, or zooming out).
    private func centerContent() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if contentInset != inset { contentInset = inset }
    }

    // MARK: Viewport

    var viewport: Viewport { viewport(in: bounds.size) }

    /// The viewport as it was with the view at `size` (before a resize, `bounds` is already new).
    private func viewport(in size: CGSize) -> Viewport {
        guard contentSize.width > 0, contentSize.height > 0 else { return .fit }
        return Viewport(zoom: zoomScale,
                        center: CGPoint(x: (contentOffset.x + size.width / 2) / contentSize.width,
                                        y: (contentOffset.y + size.height / 2) / contentSize.height))
    }

    func apply(_ target: Viewport, animated: Bool) {
        guard contentSize.width > 0 else { return }
        applying = true
        let change = {
            self.zoomScale = min(max(target.zoom, self.minimumZoomScale), self.maximumZoomScale)
            self.centerContent()
            let x = target.center.x * self.contentSize.width - self.bounds.width / 2
            let y = target.center.y * self.contentSize.height - self.bounds.height / 2
            self.contentOffset = CGPoint(
                x: min(max(x, -self.contentInset.left), max(-self.contentInset.left, self.contentSize.width - self.bounds.width + self.contentInset.right)),
                y: min(max(y, -self.contentInset.top), max(-self.contentInset.top, self.contentSize.height - self.bounds.height + self.contentInset.bottom)))
        }
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut], animations: change) { _ in
                self.applying = false
            }
        } else {
            change()
            applying = false
        }
    }

    /// Shares the current viewport with the group when the user moved this pane.
    private func report(force: Bool = false) {
        guard let group, !applying,
              force || isTracking || isDragging || isDecelerating || isZooming || isZoomBouncing else { return }
        group.changed(viewport, by: self, animated: false)
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        report()
        reportVisible()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        report()
        reportVisible()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        report(force: true)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { report(force: true) }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { report(force: true) }
    }

    @objc private func swiped(_ swipe: UISwipeGestureRecognizer) {
        onSwipe?(swipe === swipeLeft ? 1 : -1)
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        let target: Viewport
        if zoomScale > minimumZoomScale {
            target = .fit
        } else {
            // Zoom to 2.5× centred on the tapped point.
            let p = tap.location(in: imageView)
            let size = imageView.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            target = Viewport(zoom: 2.5, center: CGPoint(x: p.x / size.width, y: p.y / size.height))
        }
        apply(target, animated: true)
        group?.changed(target, by: self, animated: true)
    }
}

/// Lets the frame swipes begin only at fit zoom and run alongside the scroll view's own pan.
private final class SwipeDelegate: NSObject, UIGestureRecognizerDelegate {
    var shouldBegin: () -> Bool = { false }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        shouldBegin()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

// MARK: - Paging

/// Photos-style paging between zoomable photos: the photo follows your finger sideways, the
/// next one slides in beside it (with a small gap), and letting go settles on whichever page
/// is mostly showing. Zoomed in, a drag pans first and pages once the photo's edge is reached
/// (a zoomable scroll view inside a paging one). `previous`/`next` nil: no page that way, so
/// the drag rubber-bands.
///
/// Pages are identified by `ID` (include a version in it if the picture can change), and
/// `load` delivers each page's image, possibly more than once (a quick one, then a sharp one).
/// `onPage` reports a page change made by dragging.
struct PhotoPager<ID: Hashable>: UIViewRepresentable {
    let previous: ID?
    let current: ID
    let next: ID?
    var maxZoom: CGFloat = 4
    let load: @MainActor (ID, @escaping @MainActor (UIImage) -> Void) async -> Void
    let onPage: (ID) -> Void

    func makeUIView(context: Context) -> PagerView<ID> { PagerView(maxZoom: maxZoom) }

    func updateUIView(_ view: PagerView<ID>, context: Context) {
        view.onPage = onPage
        view.load = load
        view.show(previous: previous, current: current, next: next)
    }
}

final class PagerView<ID: Hashable>: UIScrollView, UIScrollViewDelegate {
    /// Black space between photos while one slides over the other.
    private let gap: CGFloat = 20
    private let maxZoom: CGFloat
    /// Left to right: previous, current, next.
    private var pages: [Page] = []
    var onPage: ((ID) -> Void)?
    var load: (@MainActor (ID, @escaping @MainActor (UIImage) -> Void) async -> Void)?

    private final class Page {
        let view: ZoomingScrollView
        var id: ID?
        var task: Task<Void, Never>?
        init(maxZoom: CGFloat) {
            view = ZoomingScrollView(image: UIImage(), group: nil, maxZoom: maxZoom)
        }
    }

    init(maxZoom: CGFloat) {
        self.maxZoom = maxZoom
        super.init(frame: .zero)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .black
        pages = (0..<3).map { _ in Page(maxZoom: maxZoom) }
        pages.forEach { addSubview($0.view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var pageWidth: CGFloat { bounds.width + gap }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // iOS 26's back swipe from anywhere in the content would take over a sideways drag.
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

    private var laidOut: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut, bounds.width > 0 else { return }
        laidOut = bounds.size
        layoutPages()
    }

    private func layoutPages() {
        for (i, page) in pages.enumerated() {
            page.view.frame = CGRect(x: CGFloat(i) * pageWidth, y: 0, width: bounds.width, height: bounds.height)
        }
        contentSize = CGSize(width: pageWidth * 2 + bounds.width, height: bounds.height)
        updateInsets()
        contentOffset = CGPoint(x: pageWidth, y: 0)
    }

    /// No page that way: hide its slot, so the drag rubber-bands at the current photo.
    private func updateInsets() {
        let left = pages[0].id == nil ? -pageWidth : 0
        let right = pages[2].id == nil ? -pageWidth : 0
        let inset = UIEdgeInsets(top: 0, left: left, bottom: 0, right: right)
        if contentInset != inset { contentInset = inset }
    }

    /// Puts the three pages in place, reusing what's already loaded.
    func show(previous: ID?, current: ID, next: ID?) {
        let wanted = [previous, current, next]
        guard wanted != pages.map(\.id) else { return }
        // Keep pages already showing a wanted photo (after a drag, or a strip tap to a neighbour).
        var free = pages
        var placed: [Page?] = wanted.map { id in
            guard let id, let i = free.firstIndex(where: { $0.id == id }) else { return nil }
            return free.remove(at: i)
        }
        for i in placed.indices where placed[i] == nil { placed[i] = free.removeFirst() }
        pages = placed.map { $0! }
        for (page, id) in zip(pages, wanted) where page.id != id {
            page.task?.cancel()
            page.id = id
            page.view.setImage(UIImage())
            if let id { fill(page, id) }
        }
        // Off-screen photos go back to fit.
        for page in [pages[0], pages[2]] where page.view.zoomScale > 1 { page.view.apply(.fit, animated: false) }
        if bounds.width > 0 { layoutPages() }
    }

    private func fill(_ page: Page, _ id: ID) {
        guard let load else { return }
        page.task = Task { @MainActor [weak page] in
            await load(id) { image in
                guard let page, page.id == id else { return }
                page.view.setImage(image)
            }
        }
    }

    // MARK: Settling

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // A flick turns the page; otherwise whichever is mostly showing.
        var page = (contentOffset.x / pageWidth).rounded()
        if velocity.x > 0.3 { page = (contentOffset.x / pageWidth).rounded(.up) }
        if velocity.x < -0.3 { page = (contentOffset.x / pageWidth).rounded(.down) }
        let lowest: CGFloat = pages[0].id == nil ? 1 : 0, highest: CGFloat = pages[2].id == nil ? 1 : 2
        page = min(max(page, max(lowest, 0)), min(highest, 2))
        page = min(max(page, 0), 2)
        // Never more than one page per drag.
        targetContentOffset.pointee = CGPoint(x: page * pageWidth, y: 0)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settle() }

    /// Landed on a neighbour: it becomes the current page (the pages rotate, nothing reloads).
    private func settle() {
        let page = Int((contentOffset.x / pageWidth).rounded())
        guard page != 1, let id = pages[page].id else { return }
        if page == 2 {
            pages = [pages[1], pages[2], pages[0]]
        } else {
            pages = [pages[2], pages[0], pages[1]]
        }
        // The far page is unknown until the parent says; empty it.
        let far = page == 2 ? pages[2] : pages[0]
        far.task?.cancel()
        far.id = nil
        far.view.setImage(UIImage())
        for page in [pages[0], pages[2]] where page.view.zoomScale > 1 { page.view.apply(.fit, animated: false) }
        layoutPages()
        onPage?(id)
    }
}
