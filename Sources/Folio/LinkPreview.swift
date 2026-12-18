// Adapted from Leser (https://github.com/stefanradermacher/leser), LinkPreview.swift,
// Copyright 2026 Stefan Radermacher, licensed under the Apache License, Version 2.0.
// Changes: no references into other documents; the preview is cropped to the text column the
// destination is in (two-column papers, reference lists), and follows night mode.

import AppKit
import PDFKit

/// Shows where a link inside the document leads while the pointer rests on it, without going
/// there: the target place, in a small popover. Citations such as "[12]" in papers made with
/// hyperref are links to the reference list, so the entry shows up in place. Page references in
/// the text, like "(see page 12)", count as links too. The preview can be pinned, with its pin
/// button or from the context menu of the link; it then stays open in a window of its own
/// (`PinnedPreview`).
@MainActor
final class LinkPreview: NSObject {
    /// Something the pointer can rest on that leads elsewhere in the document.
    private struct Target {
        /// Tells targets apart: the link annotation, or the reference's page and position.
        let id: AnyHashable
        let page: PDFPage
        /// The area on the page the popover points at, in page coordinates.
        let bounds: CGRect
        let destination: PDFDestination
    }

    private weak var view: ReaderPDFView?
    private var timer: Timer?
    private var popover: NSPopover?
    /// The target the pointer is on, or whose preview is shown.
    private var current: Target?
    /// Ends the preview a moment after the pointer has left the link, unless it went there.
    private var closeTimer: Timer?

    /// How long the pointer has to rest on a link before its preview appears.
    private static let delay: TimeInterval = 0.45
    /// Width of the preview in points.
    private static let width: CGFloat = 440
    /// How long a preview stays open after the pointer has left its link, to reach the preview.
    private static let grace: TimeInterval = 0.4

    init(view: ReaderPDFView) {
        self.view = view
    }

    /// Follows the pointer: starts the preview for a link it rests on, ends it when it leaves.
    func pointerMoved(to location: NSPoint) {
        let target = target(at: location)
        if popover != nil {
            // Back on the link, or perhaps on the way to the preview.
            if target?.id == current?.id {
                closeTimer?.invalidate()
                closeTimer = nil
                return
            }
            if target == nil {
                closeSoon()
                return
            }
        }
        guard target?.id != current?.id else { return }
        close()
        current = target
        guard target != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.show() }
        }
    }

    /// The pointer has left the view, perhaps for the preview.
    func pointerLeft() {
        if popover != nil { closeSoon() } else { close() }
    }

    /// Ends the preview after a moment, unless the pointer is on it or back on its link by then.
    private func closeSoon() {
        guard closeTimer == nil else { return }
        closeTimer = Timer.scheduledTimer(withTimeInterval: Self.grace, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.closeTimer = nil
                if !self.pointerIsOnPreviewOrLink { self.close() }
            }
        }
    }

    private var pointerIsOnPreviewOrLink: Bool {
        if let window = popover?.contentViewController?.view.window, window.frame.contains(NSEvent.mouseLocation) {
            return true
        }
        guard let view, let window = view.window, let current else { return false }
        let location = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return view.bounds.contains(location) && target(at: location)?.id == current.id
    }

    /// Ends the preview, for instance on a click, a scroll or a key.
    func close() {
        timer?.invalidate()
        timer = nil
        closeTimer?.invalidate()
        closeTimer = nil
        popover?.close()
        popover = nil
        current = nil
    }

    private func show() {
        guard let view, let target = current, let image = Self.image(of: target.destination) else { return }
        let content = PreviewContent()
        let imageView = NSImageView(image: image)
        imageView.imageScaling = .scaleNone
        imageView.frame = NSRect(origin: .zero, size: image.size)
        if view.nightMode {
            imageView.wantsLayer = true
            imageView.layerUsesCoreImageFilters = true
            imageView.contentFilters = ReaderPDFView.nightFilters()
        }
        content.frame = imageView.frame
        content.addSubview(imageView)
        let pin = NSButton(image: NSImage(systemSymbolName: "pin", accessibilityDescription: nil) ?? NSImage(),
                           target: self, action: #selector(pinShown))
        pin.bezelStyle = .circular
        pin.controlSize = .small
        pin.toolTip = "미리보기 고정"
        pin.setAccessibilityLabel("미리보기 고정")
        pin.sizeToFit()
        pin.frame.origin = NSPoint(x: content.frame.width - pin.frame.width - 6,
                                   y: content.frame.height - pin.frame.height - 6)
        pin.autoresizingMask = [.minXMargin, .minYMargin]
        content.addSubview(pin)
        content.onExit = { [weak self] in self?.closeSoon() }
        let controller = NSViewController()
        controller.view = content

        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = content.frame.size
        popover.behavior = .applicationDefined
        popover.animates = true
        let anchor = view.convert(target.bounds, from: target.page)
        // Above a reference in the lower half of the view, below one in the upper half, so
        // that the preview stays over the document rather than the toolbar.
        let upper = view.isFlipped ? anchor.midY < view.bounds.midY : anchor.midY > view.bounds.midY
        popover.show(relativeTo: anchor, of: view, preferredEdge: upper != view.isFlipped ? .minY : .maxY)
        self.popover = popover
    }

    // MARK: Pinning

    /// The place the link or reference at a point of the view leads to, for the context menu.
    func place(at location: NSPoint) -> PDFDestination? {
        target(at: location)?.destination
    }

    /// Pins the preview of a link, from its context menu; `point` is where on screen it was.
    func pin(_ destination: PDFDestination, near point: NSPoint) {
        close()
        PinnedPreview.open(destination, owner: view?.window, nightMode: view?.nightMode ?? false, near: point)
    }

    /// Pins the preview shown, in its place.
    @objc private func pinShown() {
        guard let popover, let destination = current?.destination,
              let content = popover.contentViewController?.view, let window = content.window
        else { return }
        let frame = window.convertToScreen(content.convert(content.bounds, to: nil))
        close()
        PinnedPreview.open(destination, owner: view?.window, nightMode: view?.nightMode ?? false, frame: frame)
    }

    /// PDFKit shows its own tooltip on a link, "Go to page 84", which would cover the preview
    /// and counts the position in the file rather than the printed page number. It is taken
    /// off again right after PDFKit sets it, only while the pointer is on a link.
    private func removeLinkToolTips() {
        func remove(in view: NSView) {
            view.removeAllToolTips()
            view.subviews.forEach(remove)
        }
        if let documentView = view?.documentView { remove(in: documentView) }
    }

    /// A link or page reference at a point of the view that leads somewhere in this document.
    private func target(at location: NSPoint) -> Target? {
        if let link = internalLink(at: location), let page = link.page,
           let destination = Self.destination(of: link) {
            removeLinkToolTips()
            return Target(id: ObjectIdentifier(link), page: page, bounds: link.bounds, destination: destination)
        }
        guard let view, let (page, reference) = view.pageReference(at: location),
              let targetPage = view.document?.page(at: reference.target)
        else { return nil }
        let bounds = reference.bounds.dropFirst().reduce(reference.bounds[0]) { $0.union($1) }
        return Target(id: [ObjectIdentifier(page), reference.location] as [AnyHashable],
                      page: page, bounds: bounds, destination: Self.top(of: targetPage))
    }

    private static func top(of page: PDFPage) -> PDFDestination {
        let unspecified = CGFloat(kPDFDestinationUnspecifiedValue)
        return PDFDestination(page: page, at: CGPoint(x: unspecified, y: unspecified))
    }

    /// A link at a point of the view that leads somewhere in this document.
    private func internalLink(at location: NSPoint) -> PDFAnnotation? {
        guard let view, let page = view.page(for: location, nearest: false),
              let annotation = page.annotation(at: view.convert(location, to: page)),
              annotation.type == "Link", let destination = Self.destination(of: annotation),
              let target = destination.page, target.document === page.document
        else { return nil }
        return annotation
    }

    static func destination(of link: PDFAnnotation) -> PDFDestination? {
        link.destination ?? (link.action as? PDFActionGoTo)?.destination
    }

    // MARK: The picture

    /// The part of the target page to show: from a little above the place the link points to,
    /// as wide as the text column there (one column of a two-column paper, so that a reference
    /// entry is shown large enough to read) and about half as high; from the top of the page,
    /// as wide as its text, if the link names no place.
    static func previewRect(for destination: PDFDestination) -> CGRect? {
        guard let page = destination.page else { return nil }
        let box = page.bounds(for: .cropBox)
        let unspecified = CGFloat(kPDFDestinationUnspecifiedValue)
        let pointY = destination.point.y, pointX = destination.point.x
        let hasY = pointY != unspecified && pointY.isFinite
        let top = hasY ? min(box.maxY, pointY + 12) : box.maxY

        var minX = box.minX, maxX = box.maxX
        if hasY, pointX != unspecified, pointX.isFinite,
           let column = textColumn(on: page, containing: CGPoint(x: pointX, y: pointY)) {
            minX = column.minX
            maxX = column.maxX
        } else if let text = textBounds(on: page, in: box) {
            minX = text.minX
            maxX = text.maxX
        }
        minX = max(box.minX, minX - 10)
        maxX = min(box.maxX, maxX + 10)
        let width = maxX - minX
        guard width > 40 else { return nil }
        let height = min(box.height, max(width * 0.5, 110))
        return CGRect(x: minX, y: max(box.minY, top - height), width: width, height: min(height, top - box.minY))
    }

    /// The horizontal extent of the text column a point is in, if the page has two columns
    /// there: text on both halves, around the point's height, and a gap between them.
    private static func textColumn(on page: PDFPage, containing point: CGPoint) -> CGRect? {
        let box = page.bounds(for: .cropBox)
        let band = CGRect(x: box.minX, y: point.y - 160, width: box.width, height: 180).intersection(box)
        guard !band.isEmpty else { return nil }
        let mid = box.midX
        let left = CGRect(x: band.minX, y: band.minY, width: mid - band.minX - 4, height: band.height)
        let right = CGRect(x: mid + 4, y: band.minY, width: band.maxX - mid - 4, height: band.height)
        let gutter = CGRect(x: mid - 3, y: band.minY, width: 6, height: band.height)
        guard let leftText = textBounds(on: page, in: left), let rightText = textBounds(on: page, in: right),
              textBounds(on: page, in: gutter) == nil
        else { return nil }
        return point.x < mid ? leftText : rightText
    }

    /// Where text lies inside a rectangle of a page, in page coordinates.
    private static func textBounds(on page: PDFPage, in rect: CGRect) -> CGRect? {
        guard let selection = page.selection(for: rect),
              let string = selection.string, string.contains(where: { $0.isLetter || $0.isNumber })
        else { return nil }
        let bounds = selection.bounds(for: page).intersection(rect)
        return bounds.isNull || bounds.isEmpty ? nil : bounds
    }

    private static func image(of destination: PDFDestination) -> NSImage? {
        guard let page = destination.page, let rect = previewRect(for: destination) else { return nil }
        let scale = width / rect.width
        let size = CGSize(width: width, height: (rect.height * scale).rounded())
        return NSImage(size: size, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(origin: .zero, size: size))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -rect.minX, y: -rect.minY)
            // draw(with:to:) puts the box's origin at (0, 0); keep page coordinates absolute.
            let box = page.bounds(for: .cropBox)
            context.translateBy(x: box.minX, y: box.minY)
            page.draw(with: .cropBox, to: context)
            return true
        }
    }
}

/// The content of the preview, which tells when the pointer leaves it.
private final class PreviewContent: NSView {
    var onExit: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseExited(with event: NSEvent) {
        onExit?()
    }
}
