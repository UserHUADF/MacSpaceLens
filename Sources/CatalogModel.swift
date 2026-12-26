import SwiftUI

@MainActor
final class CatalogModel: ObservableObject {
    enum Phase { case idle, scanning, stopping, stopped, finished, failed }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var progress = CatalogProgress()
    @Published private(set) var entries = [CatalogEntry]()
    @Published private(set) var searching = false
    @Published private(set) var hasNext = false
    @Published private(set) var searchFailed = false
    @Published var outdated = false
    var running: Bool { phase == .scanning || phase == .stopping }
    private var index: CatalogIndex?
    private var scanTask: Task<Void, Never>?
    private var queryTask: Task<Void, Never>?
    private var current = CatalogQuery()
    private var lastRefresh = Date.distantPast

    func start(roots: [String] = DiskWalker.localRoots) {
        guard !running else { return }
        queryTask?.cancel()
        entries = []
        searching = false
        hasNext = false
        searchFailed = false
        outdated = false
        progress = CatalogProgress()
        index = nil
        guard let store = try? CatalogIndex() else { phase = .failed; return }
        index = store
        phase = .scanning
        current.page = 0
        lastRefresh = .distantPast
        scanTask = Task.detached(priority: .utility) { [weak self] in
            let result = try? store.scan(roots: roots) { status in
                Task { @MainActor [weak self] in
                    guard let self, self.index === store, self.phase == .scanning else { return }
                    self.progress = status
                    let interval: TimeInterval = self.entries.isEmpty && self.current.text.isEmpty ? 0.7 : 3
                    if !self.searching && self.current.page == 0 &&
                        Date().timeIntervalSince(self.lastRefresh) >= interval {
                        self.fetch()
                    }
                }
            }
            let stopped = Task.isCancelled
            await self?.finish(result, stopped: stopped)
        }
    }

    private func finish(_ result: CatalogProgress?, stopped: Bool) {
        scanTask = nil
        guard let result else {
            queryTask?.cancel()
            searching = false
            phase = .failed
            return
        }
        progress = result
        phase = stopped || phase == .stopping ? .stopped : .finished
        fetch()
    }

    func stop() {
        guard phase == .scanning else { return }
        phase = .stopping
        scanTask?.cancel()
    }

    func show(_ query: CatalogQuery) {
        let typing = current.text != query.text
        current = query
        if phase == .idle { start(); return }
        entries = []
        hasNext = false
        fetch(debounce: typing)
    }

    private func fetch(debounce: Bool = false) {
        guard let index else { return }
        queryTask?.cancel()
        let query = current
        searching = true
        searchFailed = false
        lastRefresh = Date()
        queryTask = Task.detached(priority: .userInitiated) { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(220)) }
            if Task.isCancelled { return }
            let result = try? index.page(query)
            if Task.isCancelled { return }
            await self?.display(result, for: query, from: index)
        }
    }

    private func display(_ result: [CatalogEntry]?, for query: CatalogQuery, from store: CatalogIndex) {
        guard current == query, index === store, !Task.isCancelled else { return }
        searching = false
        searchFailed = result == nil
        let rows = result ?? []
        hasNext = rows.count > CatalogQuery.pageSize
        entries = Array(rows.prefix(CatalogQuery.pageSize))
    }

    deinit {
        scanTask?.cancel()
        queryTask?.cancel()
    }
}
