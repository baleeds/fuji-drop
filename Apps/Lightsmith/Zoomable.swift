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
    /// The part of the image on screen (normalized, top-left origin), whenever it changes.
    var onVisibleRect: ((CGRect) -> Void)?
    /// A single tap, at a normalized point in the image.
    var onTap: ((CGPoint) -> Void)?
    /// Press and hold (true) and release (false).
    var onHold: ((Bool) -> Void)?
    /// A sharper rendering of part of the image, drawn over it (normalized rect).
    var detail: (image: UIImage, rect: CGRect)?
    /// Drawn over the image and its sharp area, the image's size (the editor's mask tint, a
    /// removal's area, a stroke being painted).
    var overlay: UIImage?
    /// Where the image is on screen (in this view, zoomed and panned), whenever it moves: for
    /// drawing over it (the editor's draw mode). While it's set, one finger is left to what's
    /// drawn over the image; two zoom and pan.
    var onImageFrame: ((CGRect) -> Void)?
    /// While drawing (`onImageFrame`): one finger's stroke over the image, at normalized points
    /// in it (the brush). A second finger, zooming or panning, cancels it.
    var onStroke: ((StrokePhase) -> Void)?
    /// A part to zoom onto (normalized, top-left origin; Portrait's person's face), fitting the
    /// view but never past 100 % of `fullPixels` (the finished picture's size); back to fit when
    /// it goes. Pinching away leaves it as it is.
    var focus: CGRect?
    var fullPixels: CGSize = .zero

    func makeUIView(context: Context) -> ZoomingScrollView {
        ZoomingScrollView(image: image, group: group, maxZoom: maxZoom)
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        view.onVisibleRect = onVisibleRect
        view.onTap = onTap
        view.onHold = onHold
        view.onImageFrame = onImageFrame
        view.onStroke = onStroke
        view.setImage(image)
        view.setDetail(detail)
        view.setOverlay(overlay)
        view.maximumZoomScale = maxZoom
        view.setFocus(focus, fullPixels: fullPixels)
    }
}

/// A one-finger stroke over a zoomable image (`ZoomableImage.onStroke`): points normalized in it.
enum StrokePhase {
    case began(CGPoint), moved(CGPoint), ended, cancelled

    /// Where the finger is, while it's down.
    var point: CGPoint? {
        switch self {
        case .began(let p), .moved(let p): p
        case .ended, .cancelled: nil
        }
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    weak var group: ZoomGroup?
    private let imageView = UIImageView()
    private var laidOutSize: CGSize = .zero
    /// Set while applying a viewport from the group, so the change isn't echoed back.
    private var applying = false
    var onVisibleRect: ((CGRect) -> Void)?
    /// The photo's size at fit zoom, whenever it's laid out (the pager places marks on it).
    var onFitted: ((CGSize) -> Void)?
    // Set again at every SwiftUI update: the gestures change only when one comes or goes.
    var onTap: ((CGPoint) -> Void)? { didSet { if (onTap == nil) != (oldValue == nil) { updateGestures() } } }
    var onHold: ((Bool) -> Void)? { didSet { if (onHold == nil) != (oldValue == nil) { updateGestures() } } }
    private let singleTap = UITapGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    private let doubleTap = UITapGestureRecognizer()
    /// A finger down, at once (no wait, no movement needed): the stroke.
    private let strokePress = UILongPressGestureRecognizer()
    private let strokeDelegate = Simultaneous()
    var onStroke: ((StrokePhase) -> Void)? { didSet { if (onStroke == nil) != (oldValue == nil) { updateGestures() } } }
    private let detailView = UIImageView()
    private let overlayView = UIImageView()
    private var lastVisible: CGRect?
    /// Set: drawing over the image, so one finger is left to that (panning takes two; the hold
    /// for Before and the tap are off).
    var onImageFrame: ((CGRect) -> Void)? {
        didSet {
            if (onImageFrame == nil) != (oldValue == nil) { lastImageFrame = nil; updateGestures() }
            reportImageFrame()
        }
    }
    private var lastImageFrame: CGRect?
    private var drawing: Bool { onImageFrame != nil }

    /// The gestures on for what's set: tap and hold when asked for, not while drawing.
    private func updateGestures() {
        panGestureRecognizer.minimumNumberOfTouches = drawing ? 2 : 1
        singleTap.isEnabled = onTap != nil && !drawing
        hold.isEnabled = onHold != nil && !drawing
        let stroking = drawing && onStroke != nil
        strokePress.isEnabled = stroking
        // Two quick dabs aren't a zoom.
        doubleTap.isEnabled = !stroking
    }

    @objc private func stroked(_ press: UILongPressGestureRecognizer) {
        let p = press.location(in: imageView), size = imageView.bounds.size
        let n = CGPoint(x: p.x / max(size.width, 1), y: p.y / max(size.height, 1))
        switch press.state {
        case .began: onStroke?(.began(n))
        case .changed: onStroke?(.moved(n))
        case .ended: onStroke?(.ended)
        case .cancelled, .failed: onStroke?(.cancelled)
        default: break
        }
    }

    /// Two fingers zooming or panning: the stroke the first began is no stroke.
    private func cancelStroke() {
        guard strokePress.isEnabled, strokePress.state == .began || strokePress.state == .changed else { return }
        strokePress.isEnabled = false
        strokePress.isEnabled = true
    }

    /// Lets the stroke's press and the scroll view's pinch and pan see the same touches, so a
    /// second finger can still zoom (and cancel the stroke).
    private final class Simultaneous: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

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

        doubleTap.addTarget(self, action: #selector(doubleTapped(_:)))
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
        strokePress.addTarget(self, action: #selector(stroked(_:)))
        strokePress.minimumPressDuration = 0
        strokePress.allowableMovement = .greatestFiniteMagnitude
        strokePress.delegate = strokeDelegate
        strokePress.isEnabled = false
        addGestureRecognizer(strokePress)
        detailView.isHidden = true
        // Zoomed past 1:1, show hard-edged pixels (for reading exact values off the scopes).
        detailView.layer.magnificationFilter = .nearest
        imageView.addSubview(detailView)
        overlayView.isHidden = true
        overlayView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.addSubview(overlayView)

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
            onFitted?(imageView.frame.size)
        }
    }

    // MARK: Editor additions

    private var focus: CGRect?

    /// Zooms onto `rect` when it changes (`ZoomableImage.focus`); back to fit when it goes.
    func setFocus(_ rect: CGRect?, fullPixels: CGSize) {
        guard rect != focus else { return }
        let old = focus
        focus = rect
        guard let rect else {
            if old != nil { apply(.fit, animated: true) }
            return
        }
        let fitted = fittedSize()
        guard fitted.width > 0, fitted.height > 0 else { return }
        let full = fullZoom(finished: fullPixels, fitted: fitted, displayScale: traitCollection.displayScale)
        let target = Viewport(zoom: PortraitStrip.zoom(toFit: rect, fitted: fitted, view: bounds.size, full: full),
                              center: CGPoint(x: rect.midX, y: rect.midY))
        if contentSize.width > 0 { apply(target, animated: true) } else { keptViewport = target }
    }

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

    /// Draws `overlay` over the image and its sharp area (nil hides it).
    func setOverlay(_ overlay: UIImage?) {
        guard overlayView.image !== overlay else { return }
        overlayView.image = overlay
        overlayView.isHidden = overlay == nil
        overlayView.frame = imageView.bounds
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

    /// The image's frame in this view's visible coordinates.
    private func reportImageFrame() {
        guard let onImageFrame, contentSize.width > 0 else { return }
        let r = CGRect(x: -contentOffset.x, y: -contentOffset.y, width: contentSize.width, height: contentSize.height)
        guard r != lastImageFrame else { return }
        lastImageFrame = r
        onImageFrame(r)
    }

    private func reportVisible() {
        reportImageFrame()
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

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { cancelStroke() }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { cancelStroke() }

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
