import PDFKit
import SwiftUI

/// A PDF drawn in process, where the wheel reaches it the way it reaches QuickLook's text view.
struct PDFSurface: NSViewRepresentable {
    let url: URL
    var pageNumber: Int? = nil

    func makeNSView(context: Context) -> PDFView {
        let view = PreviewPDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
        if let pageNumber, let document = view.document,
            pageNumber >= 1, pageNumber <= document.pageCount,
            let page = document.page(at: pageNumber - 1),
            view.currentPage !== page
        {
            view.go(to: page)
        }
    }

    static func dismantleNSView(_ view: PDFView, coordinator: ()) {
        view.document = nil
    }
}

/// Interactive in-app PDF viewer opened on Return for page-matched content hits; closes on Escape.
struct PDFPageViewer: NSViewRepresentable {
    let url: URL
    let pageNumber: Int

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(url: url)
        if let document = view.document, pageNumber >= 1, pageNumber <= document.pageCount,
            let page = document.page(at: pageNumber - 1)
        {
            view.go(to: page)
        }
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {}

    static func dismantleNSView(_ view: PDFView, coordinator: ()) {
        view.document = nil
    }
}

/// Clicking a page must not move the keyboard off the search field.
private final class PreviewPDFView: PDFView, KeyboardFocusRefusing {}
