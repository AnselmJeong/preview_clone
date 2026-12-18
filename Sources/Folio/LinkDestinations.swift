import CoreGraphics
import PDFKit

/// Where links inside a document lead, also where PDFKit cannot tell.
///
/// PDFKit resolves a link's destination itself, but not every form the PDF standard allows: a
/// named destination ("bm_CR12", as in Springer Nature papers) whose entry in the name tree is
/// a dictionary with a `/D` array, the older form, comes back without a page. For such links
/// the destination is read from the PDF itself: the link's `/Dest` or `/A /D`, looked up in the
/// catalog's `/Names /Dests` tree or `/Dests` dictionary, and turned into a page and a point.
@MainActor
final class LinkDestinations {
    let document: PDFDocument
    /// Named destinations by name, read once.
    private var names: [String: CGPDFObjectRef]?
    /// The links of a page by their rectangles, with where they lead, by page index.
    private var links: [Int: [(rect: CGRect, destination: PDFDestination?)]] = [:]
    private var pageIndexes: [OpaquePointer: Int]?

    init(document: PDFDocument) {
        self.document = document
    }

    /// The place a link inside the document leads to, if it has a page.
    func destination(of link: PDFAnnotation) -> PDFDestination? {
        if let destination = link.destination ?? (link.action as? PDFActionGoTo)?.destination,
           destination.page != nil {
            return destination
        }
        guard let page = link.page, page.document === document else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound else { return nil }
        let bounds = link.bounds
        return links(onPage: index).first { entry in
            abs(entry.rect.minX - bounds.minX) < 1.5 && abs(entry.rect.minY - bounds.minY) < 1.5
                && abs(entry.rect.maxX - bounds.maxX) < 1.5 && abs(entry.rect.maxY - bounds.maxY) < 1.5
        }?.destination
    }

    // MARK: Reading the PDF

    private func links(onPage index: Int) -> [(rect: CGRect, destination: PDFDestination?)] {
        if let known = links[index] { return known }
        var found: [(rect: CGRect, destination: PDFDestination?)] = []
        if let dictionary = document.documentRef?.page(at: index + 1)?.dictionary {
            var annotations: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations {
                for i in 0..<CGPDFArrayGetCount(annotations) {
                    var annotation: CGPDFDictionaryRef?
                    guard CGPDFArrayGetDictionary(annotations, i, &annotation), let annotation,
                          Self.name(annotation, "Subtype") == "Link",
                          let rect = Self.rect(annotation)
                    else { continue }
                    found.append((rect, destination(ofLink: annotation)))
                }
            }
        }
        links[index] = found
        return found
    }

    private func destination(ofLink link: CGPDFDictionaryRef) -> PDFDestination? {
        var object: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(link, "Dest", &object), let object {
            return destination(from: object)
        }
        var action: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(link, "A", &action), let action, Self.name(action, "S") == "GoTo",
           CGPDFDictionaryGetObject(action, "D", &object), let object {
            return destination(from: object)
        }
        return nil
    }

    /// A destination given as an array, a name, a string, or a dictionary with `/D`.
    private func destination(from object: CGPDFObjectRef, depth: Int = 0) -> PDFDestination? {
        guard depth < 4 else { return nil }
        switch CGPDFObjectGetType(object) {
        case .array:
            var array: CGPDFArrayRef?
            guard CGPDFObjectGetValue(object, .array, &array), let array else { return nil }
            return destination(fromArray: array)
        case .dictionary:
            var dictionary: CGPDFDictionaryRef?
            var inner: CGPDFObjectRef?
            guard CGPDFObjectGetValue(object, .dictionary, &dictionary), let dictionary,
                  CGPDFDictionaryGetObject(dictionary, "D", &inner), let inner
            else { return nil }
            return destination(from: inner, depth: depth + 1)
        case .string:
            var string: CGPDFStringRef?
            guard CGPDFObjectGetValue(object, .string, &string), let string,
                  let text = CGPDFStringCopyTextString(string) as String?,
                  let named = namedDestinations()[text]
            else { return nil }
            return destination(from: named, depth: depth + 1)
        case .name:
            var name: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(object, .name, &name), let name,
                  let named = namedDestinations()[String(cString: name)]
            else { return nil }
            return destination(from: named, depth: depth + 1)
        default:
            return nil
        }
    }

    /// `[page /XYZ left top zoom]`, `[page /FitH top]`, `[page /FitR left bottom right top]`, …
    private func destination(fromArray array: CGPDFArrayRef) -> PDFDestination? {
        var pageDictionary: CGPDFDictionaryRef?
        guard CGPDFArrayGetDictionary(array, 0, &pageDictionary), let pageDictionary,
              let index = pageIndex(of: pageDictionary), let page = document.page(at: index)
        else { return nil }
        var kind: UnsafePointer<CChar>?
        let fit = CGPDFArrayGetName(array, 1, &kind) ? kind.map { String(cString: $0) } ?? "" : ""
        func number(_ i: Int) -> CGFloat? {
            var value: CGPDFReal = 0
            return CGPDFArrayGetNumber(array, i, &value) ? value : nil
        }
        let unspecified = CGFloat(kPDFDestinationUnspecifiedValue)
        var point = CGPoint(x: unspecified, y: unspecified)
        switch fit {
        case "XYZ":
            point = CGPoint(x: number(2) ?? unspecified, y: number(3) ?? unspecified)
        case "FitH", "FitBH":
            point.y = number(2) ?? unspecified
        case "FitR":
            point = CGPoint(x: number(2) ?? unspecified, y: number(5) ?? unspecified)
        default:
            break
        }
        return PDFDestination(page: page, at: point)
    }

    private func pageIndex(of dictionary: CGPDFDictionaryRef) -> Int? {
        if pageIndexes == nil, let pdf = document.documentRef {
            var indexes: [OpaquePointer: Int] = [:]
            for number in stride(from: 1, through: pdf.numberOfPages, by: 1) {
                if let page = pdf.page(at: number)?.dictionary { indexes[page] = number - 1 }
            }
            pageIndexes = indexes
        }
        return pageIndexes?[dictionary]
    }

    /// The catalog's named destinations: the `/Names /Dests` tree and the older `/Dests` dictionary.
    private func namedDestinations() -> [String: CGPDFObjectRef] {
        if let names { return names }
        var found: [String: CGPDFObjectRef] = [:]
        if let catalog = document.documentRef?.catalog {
            var dests: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(catalog, "Dests", &dests), let dests {
                let box = Box()
                CGPDFDictionaryApplyBlock(dests, { key, value, _ in
                    box.entries[String(cString: key)] = value
                    return true
                }, nil)
                found.merge(box.entries) { first, _ in first }
            }
            var namesDictionary: CGPDFDictionaryRef?
            var tree: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(catalog, "Names", &namesDictionary), let namesDictionary,
               CGPDFDictionaryGetDictionary(namesDictionary, "Dests", &tree), let tree {
                Self.collect(tree, into: &found, depth: 0)
            }
        }
        names = found
        return found
    }

    private final class Box { var entries: [String: CGPDFObjectRef] = [:] }

    private static func collect(_ node: CGPDFDictionaryRef, into found: inout [String: CGPDFObjectRef], depth: Int) {
        guard depth < 32 else { return }
        var pairs: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(node, "Names", &pairs), let pairs {
            let count = CGPDFArrayGetCount(pairs)
            var i = 0
            while i + 1 < count {
                var key: CGPDFStringRef?
                var value: CGPDFObjectRef?
                if CGPDFArrayGetString(pairs, i, &key), let key, let text = CGPDFStringCopyTextString(key) as String?,
                   CGPDFArrayGetObject(pairs, i + 1, &value), let value {
                    found[text] = value
                }
                i += 2
            }
        }
        var kids: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
            for i in 0..<CGPDFArrayGetCount(kids) {
                var kid: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(kids, i, &kid), let kid { collect(kid, into: &found, depth: depth + 1) }
            }
        }
    }

    private static func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }

    private static func rect(_ dictionary: CGPDFDictionaryRef) -> CGRect? {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Rect", &array), let array, CGPDFArrayGetCount(array) == 4 else { return nil }
        var v = [CGPDFReal](repeating: 0, count: 4)
        for i in 0..<4 { guard CGPDFArrayGetNumber(array, i, &v[i]) else { return nil } }
        return CGRect(x: min(v[0], v[2]), y: min(v[1], v[3]), width: abs(v[2] - v[0]), height: abs(v[3] - v[1]))
    }
}
