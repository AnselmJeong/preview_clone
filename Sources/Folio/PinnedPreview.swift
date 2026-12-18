// Adapted from Leser (https://github.com/stefanradermacher/leser), PinnedPreview.swift,
// Copyright 2026 Stefan Radermacher, licensed under the Apache License, Version 2.0.

import AppKit
import PDFKit

/// A link preview kept open in a small window of its own while reading on, for a reference,
/// figure or table the text keeps coming back to. The window floats above the document windows,
/// can be moved and resized, and its pages can be scrolled and zoomed like those of a document.
@MainActor
final class PinnedPreview: NSObject, NSWindowDelegate {
    /// The pinned previews open, kept until their window closes.
    private static var all: [PinnedPreview] = []

    let panel: NSPanel
    private let pdfView = ReaderPDFView()
    private var observers: [NSObjectProtocol] = []

    /// Size of the pages shown, without the title bar.
    static let defaultSize = NSSize(width: 440, height: 320)

    /// Opens a window showing a place. `frame` is where it appears on screen, for instance where
    /// the popover was; otherwise next to `point`, a point on screen. The window closes with
    /// `owner`, the window the link was in.
    @discardableResult
    static func open(_ destination: PDFDestination, owner: NSWindow?, nightMode: Bool,
                     frame: NSRect? = nil, near point: NSPoint? = nil) -> PinnedPreview? {
        guard let page = destination.page, let document = page.document else { return nil }
        let preview = PinnedPreview(document: document, owner: owner, nightMode: nightMode)
        let panel = preview.panel
        if let frame {
            panel.setFrame(panel.frameRect(forContentRect: frame), display: false)
        } else {
            let size = panel.frameRect(forContentRect: NSRect(origin: .zero, size: defaultSize)).size
            let point = point ?? NSEvent.mouseLocation
            let visible = (NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)?.visibleFrame
                ?? NSRect(origin: .zero, size: size)
            var origin = NSPoint(x: point.x + 16, y: point.y - size.height / 2)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
            panel.setFrame(NSRect(origin: origin, size: size), display: false)
        }
        all.append(preview)
        panel.orderFront(nil)
        preview.show(destination)
        return preview
    }

    private init(document: PDFDocument, owner: NSWindow?, nightMode: Bool) {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
        super.init()
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.minSize = NSSize(width: 200, height: 140)
        panel.delegate = self
        panel.contentView = pdfView

        pdfView.document = document
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true
        pdfView.autoScales = true
        pdfView.nightMode = nightMode
        if !nightMode { pdfView.backgroundColor = .underPageBackgroundColor }

        observers.append(NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: pdfView, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.updateTitle() } })
        if let owner {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: owner, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.panel.close() } })
        }
        updateTitle()
    }

    /// Goes to the place, a little above it as in the preview, or to the top of the page.
    private func show(_ destination: PDFDestination) {
        guard let page = destination.page else { return }
        pdfView.layoutDocumentView()
        let unspecified = CGFloat(kPDFDestinationUnspecifiedValue), y = destination.point.y
        if y == unspecified || !y.isFinite {
            pdfView.go(to: page)
        } else {
            let box = page.bounds(for: .cropBox)
            let x = LinkPreview.previewRect(for: destination)?.minX ?? box.minX
            pdfView.go(to: PDFDestination(page: page, at: CGPoint(x: x, y: min(box.maxY, y + 12))))
        }
        updateTitle()
    }

    private func updateTitle() {
        guard let document = pdfView.document, let page = pdfView.currentPage else { return }
        panel.title = "p. " + PageNumbering.of(document).label(at: document.index(for: page))
    }

    func windowWillClose(_ notification: Notification) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        Self.all.removeAll { $0 === self }
    }
}
