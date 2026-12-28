/// The pages that somebody has visited, for a back and a forward button.
public struct PageHistory<Page: Hashable & Sendable>: Hashable, Sendable {
    public private(set) var page: Page
    private var earlier: [Page] = []
    private var later: [Page] = []

    public init(_ page: Page) { self.page = page }

    public var canGoBack: Bool { !earlier.isEmpty }
    public var canGoForward: Bool { !later.isEmpty }

    public mutating func show(_ new: Page) {
        guard new != page else { return }
        earlier.append(page)
        later = []
        page = new
    }

    public mutating func goBack() {
        guard let new = earlier.popLast() else { return }
        later.append(page)
        page = new
    }

    public mutating func goForward() {
        guard let new = later.popLast() else { return }
        earlier.append(page)
        page = new
    }

    /// For a page that no longer exists. Without an earlier page, `other` takes its place.
    public mutating func remove(_ gone: Page, showing other: Page) {
        earlier = Self.joined(earlier.filter { $0 != gone })
        later = Self.joined(later.filter { $0 != gone })
        if page == gone { page = earlier.popLast() ?? other }
        // Otherwise a button would lead to the page that is already open.
        while earlier.last == page { earlier.removeLast() }
        while later.last == page { later.removeLast() }
    }

    private static func joined(_ pages: [Page]) -> [Page] {
        pages.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }
}
