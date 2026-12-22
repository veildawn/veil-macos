import VeilProtocol

/// One request at a time, even if a resize or a filter change shows the end of the list again.
public struct SkillMarketPages: Sendable {
    public struct Request: Equatable, Sendable {
        public let query: String
        public let page: UInt32
        fileprivate let sequence: Int
    }

    public enum Phase: Sendable {
        case loading, more, complete, failed
    }

    public private(set) var request = Request(query: "", page: 0, sequence: 0)
    public private(set) var items: [VPSkillMarketEntry] = []
    public private(set) var phase = Phase.loading

    public init() {}

    public mutating func search(_ query: String) {
        items.removeAll()
        start(query, page: 0)
    }

    public mutating func advance(after page: Request) {
        guard page == request, phase == .more else { return }
        start(page.query, page: page.page + 1)
    }

    public mutating func retry() {
        guard phase == .failed else { return }
        start(request.query, page: request.page)
    }

    private mutating func start(_ query: String, page: UInt32) {
        request = Request(query: query, page: page, sequence: request.sequence + 1)
        phase = .loading
    }

    public mutating func receive(_ response: VPSkillMarketResponse?, for page: Request) {
        guard page == request, phase == .loading else { return }
        guard let response else {
            phase = .failed
            return
        }
        for item in response.entries where !items.contains(where: { $0.name == item.name && $0.source == item.source }) {
            items.append(item)
        }
        phase = response.hasMore_p ? .more : .complete
    }
}
