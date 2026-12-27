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
    @Published private(set) var marked = [String: CatalogEntry]()
    @Published var report: RemovalReport?
    var completedIndex: CatalogIndex? { phase == .finished ? index : nil }
    var residueScanner: ResidueScanner {
        var scanner = ResidueScanner.local
        scanner.catalog = index
        return scanner
    }

    func mark(_ entry: CatalogEntry, checked: Bool, policy: RemovalPolicy = .current) {
        if checked {
            guard entry.kind != .app, policy.blocked(entry) == nil else { return }
            marked[entry.path] = entry
        } else {
            marked.removeValue(forKey: entry.path)
        }
    }

    func clearMarks() { marked.removeAll() }

    func refreshAfterRemoval(_ result: RemovalReport, uninstall: Bool) async {
        report = result
        if !uninstall { clearMarks() }
        await updateIndex(after: result)
    }

    func updateIndex(after result: RemovalReport, external: Bool = false) async {
        guard !result.moved.isEmpty || result.recovery != nil else { return }
        marked = marked.filter { path, _ in
            !result.moved.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
        }
        // A residue cleanup must never start a full-disk search.
        if external && (phase != .finished || result.recovery != nil) {
            if phase != .idle { outdated = true }
            return
        }
        queryTask?.cancel()
        current.page = 0
        if phase == .finished, let index, result.recovery == nil,
           let counts = try? await Task.detached(operation: {
               try index.discard(result.moved, directories: result.directories)
           }).value {
            progress.total = counts.total
            progress.applications = counts.applications
            progress.installers = counts.installers
            entries = []
            hasNext = false
            fetch()
            return
        }
        if external { outdated = true; fetch(); return }
        scanTask?.cancel()
        phase = .idle
        start(roots: scanRoots)
    }

    var running: Bool { phase == .scanning || phase == .stopping }
    private var scanRoots = DiskWalker.localRoots
    private var index: CatalogIndex?
    private var scanTask: Task<Void, Never>?
    private var queryTask: Task<Void, Never>?
    private var current = CatalogQuery()
    private var lastRefresh = Date.distantPast

    func start(roots: [String] = DiskWalker.localRoots) {
        guard !running else { return }
        scanRoots = roots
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
            await self?.finish(result, stopped: stopped, from: store)
        }
    }

    private func finish(_ result: CatalogProgress?, stopped: Bool, from store: CatalogIndex) {
        guard index === store else { return }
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
