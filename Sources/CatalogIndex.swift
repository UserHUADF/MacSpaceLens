import Foundation
import SQLite3

// Retain the identity captured during the scan, even after paging or filtering.
struct DiskStamp: Hashable {
    let id: FileID
    let changed: Int64
    let restricted: Bool

    init(id: FileID, changed: Int64, restricted: Bool) {
        self.id = id
        self.changed = changed
        self.restricted = restricted
    }

    init(_ info: stat) {
        id = FileID(device: info.st_dev, inode: info.st_ino)
        changed = Int64(info.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_ctimespec.tv_nsec)
        restricted = info.st_flags & UInt32(SF_DATALESS | SF_IMMUTABLE | SF_RESTRICTED | UF_IMMUTABLE) != 0 ||
            (info.st_mode & S_IFMT == S_IFREG && info.st_nlink != 1)
    }
}

struct CatalogEntry: Identifiable, Equatable {
    let path: String
    let kind: FileKind
    let bytes: Int64
    let modified: Int64
    let partial: Bool
    let stamp: DiskStamp
    var title: String?
    var version: String?
    var identifier: String?
    var id: String { path }
    var name: String { title ?? (path as NSString).lastPathComponent }
}

struct CatalogQuery: Equatable {
    enum Sort: String, CaseIterable {
        case size = "占用最大", recent = "最近修改", name = "名称"
        var column: String {
            switch self {
            case .size: return "bytes DESC"
            case .recent: return "modified DESC"
            case .name: return "coalesce(title, name) COLLATE NOCASE"
            }
        }
    }

    var kind: FileKind?
    var text = ""
    var folder = ""
    var hideEmbedded = false
    var sort = Sort.size
    var page = 0
    static let pageSize = 100
}

struct CatalogProgress {
    var total = 0
    var applications = 0
    var installers = 0
    var skipped = 0
    var examples = [String]()

    func count(_ kind: FileKind?) -> Int {
        switch kind {
        case .app: return applications
        case .installer: return installers
        default: return total
        }
    }
}

// A private SQLite temporary database lives only for this scan. One connection,
// serialized in small batches, keeps search available while walking the disk.
final class CatalogIndex: @unchecked Sendable {
    private let db: OpaquePointer
    private let lock = NSLock()
    private var addFolder: OpaquePointer?
    private var addEntry: OpaquePointer?
    private var lastFolder = ""
    private var folderID: Int64 = 0
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    enum Failure: Error { case storage }

    init() throws {
        var handle: OpaquePointer?
        guard sqlite3_open("", &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.storage
        }
        db = handle
        let setup = """
        PRAGMA journal_mode=OFF;
        PRAGMA synchronous=OFF;
        PRAGMA cache_size=-16384;
        CREATE TABLE folders(path TEXT NOT NULL);
        CREATE TABLE files(folder INTEGER, name TEXT, kind INTEGER, bytes INTEGER,
                           modified INTEGER, partial INTEGER, title TEXT, version TEXT, identifier TEXT,
                           device INTEGER, inode INTEGER, changed INTEGER, restricted INTEGER);
        CREATE INDEX bundles ON files(kind) WHERE kind > 0;
        """
        guard sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO folders VALUES (?)", -1, &addFolder, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO files VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", -1, &addEntry, nil) == SQLITE_OK else {
            throw Failure.storage
        }
    }

    deinit {
        sqlite3_finalize(addEntry)
        sqlite3_finalize(addFolder)
        sqlite3_close(db)
    }

    private func insert(_ item: CatalogEntry) throws {
        let path = item.path
        guard let slash = path.utf8.lastIndex(of: 47) else { throw Failure.storage }
        let folder = String(path[...slash])
        if folder != lastFolder {
            sqlite3_reset(addFolder)
            sqlite3_bind_text(addFolder, 1, folder, -1, transient)
            guard sqlite3_step(addFolder) == SQLITE_DONE else { throw Failure.storage }
            folderID = sqlite3_last_insert_rowid(db)
            lastFolder = folder
        }
        sqlite3_reset(addEntry)
        sqlite3_bind_int64(addEntry, 1, folderID)
        sqlite3_bind_text(addEntry, 2, String(path[path.utf8.index(after: slash)...]), -1, transient)
        sqlite3_bind_int(addEntry, 3, Int32(item.kind.rawValue))
        sqlite3_bind_int64(addEntry, 4, item.bytes)
        sqlite3_bind_int64(addEntry, 5, item.modified)
        sqlite3_bind_int(addEntry, 6, item.partial ? 1 : 0)
        sqlite3_bind_text(addEntry, 7, item.title, -1, transient)
        sqlite3_bind_text(addEntry, 8, item.version, -1, transient)
        sqlite3_bind_text(addEntry, 9, item.identifier, -1, transient)
        sqlite3_bind_int(addEntry, 10, item.stamp.id.device)
        sqlite3_bind_int64(addEntry, 11, Int64(bitPattern: item.stamp.id.inode))
        sqlite3_bind_int64(addEntry, 12, item.stamp.changed)
        sqlite3_bind_int(addEntry, 13, item.stamp.restricted ? 1 : 0)
        guard sqlite3_step(addEntry) == SQLITE_DONE else { throw Failure.storage }
    }

    func scan(roots: [String], progress: (CatalogProgress) -> Void) throws -> CatalogProgress {
        var status = CatalogProgress()
        var batch = [CatalogEntry]()
        var failed = false
        var last = ProcessInfo.processInfo.systemUptime
        func flush() {
            do {
                try lock.withLock {
                    guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
                    for item in batch { try insert(item) }
                    guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
                }
                batch.removeAll(keepingCapacity: true)
            } catch { failed = true }
        }

        DiskWalker.walk(roots: roots, cancelled: { failed || Task.isCancelled }, visit: { path, size, info, partial in
            let directory = info.st_mode & S_IFMT == S_IFDIR
            guard let kind = FileKind.classify(path: path, isDirectory: directory) else { return }
            var item = CatalogEntry(path: path, kind: kind, bytes: size,
                                    modified: Int64(info.st_mtimespec.tv_sec), partial: partial, stamp: DiskStamp(info))
            if kind == .app {
                let meta = AppMetadata(path: path)
                item.title = meta.name
                item.version = meta.version
                item.identifier = meta.identifier
                status.applications += 1
            }
            if kind == .installer { status.installers += 1 }
            batch.append(item)
            status.total += 1
            if batch.count >= 4096 || status.total == 128 {
                flush()
                let now = ProcessInfo.processInfo.systemUptime
                if now - last >= 0.35 || status.total == 128 {
                    last = now
                    progress(status)
                }
            }
        }, issue: { path in
            status.skipped += 1
            if status.examples.count < 2000 { status.examples.append(path) }
        })
        if !failed { flush() }
        if failed { throw Failure.storage }
        return status
    }

    // Update only our temporary index. Removing a bundle also invalidates its
    // children. A trailing slash keeps similarly named siblings intact.
    func discard(_ paths: [String], directories: [String]) throws -> CatalogProgress {
        try lock.withLock {
            func run(_ sql: String) throws {
                guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
            }
            func bindPaths(_ values: [String], _ sql: String) throws {
                var insert: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &insert, nil) == SQLITE_OK else { throw Failure.storage }
                defer { sqlite3_finalize(insert) }
                for value in values {
                    sqlite3_reset(insert)
                    sqlite3_bind_text(insert, 1, value, -1, transient)
                    guard sqlite3_step(insert) == SQLITE_DONE else { throw Failure.storage }
                }
            }
            try run("""
                BEGIN;
                CREATE TEMP TABLE moved(path TEXT PRIMARY KEY) WITHOUT ROWID;
                CREATE TEMP TABLE children(folder INTEGER PRIMARY KEY);
                """)
            try bindPaths(paths, "INSERT OR IGNORE INTO moved VALUES(?)")
            try bindPaths(directories.map { $0 + "/" },
                          "INSERT OR IGNORE INTO children SELECT rowid FROM folders WHERE instr(path, ?) = 1")
            try run("""
                DELETE FROM files WHERE folder IN children
                   OR ((SELECT path FROM folders WHERE rowid = folder) || name) IN moved;
                DROP TABLE children;
                DROP TABLE moved;
                COMMIT;
                """)
            var statement: OpaquePointer?
            let sql = "SELECT count(*), coalesce(sum(kind = 1), 0), coalesce(sum(kind = 2), 0) FROM files"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.storage }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Failure.storage }
            return CatalogProgress(total: Int(sqlite3_column_int64(statement, 0)),
                                   applications: Int(sqlite3_column_int64(statement, 1)),
                                   installers: Int(sqlite3_column_int64(statement, 2)))
        }
    }

    func knownApplicationIDs() throws -> Set<String> {
        try lock.withLock {
            var statement: OpaquePointer?
            let sql = "SELECT identifier FROM files WHERE kind > 0 AND kind = 1 AND identifier IS NOT NULL"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.storage }
            defer { sqlite3_finalize(statement) }
            var ids = Set<String>()
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return ids }
                guard step == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw Failure.storage }
                ids.insert(String(cString: value).lowercased())
            }
        }
    }

    func uniqueApplication(_ identifier: String) -> Bool {
        lock.withLock {
            var statement: OpaquePointer?
            let sql = "SELECT count(*) FROM files WHERE kind > 0 AND kind = 1 AND identifier = ? COLLATE NOCASE"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, identifier, -1, transient)
            return sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1
        }
    }

    // Fetch one extra item to know whether another page exists. No top-N cutoff.
    func page(_ query: CatalogQuery) throws -> [CatalogEntry] {
        try lock.withLock {
            try Task.checkCancellation()
            var clauses = [String]()
            var bindings = [String]()
            if let kind = query.kind {
                if kind != .file { clauses.append("kind > 0") }
                clauses.append("kind = \(kind.rawValue)")
            }
            if query.hideEmbedded {
                clauses.append("(SELECT path FROM folders WHERE rowid = folder) NOT LIKE '%.app/%'")
            }
            if !query.folder.isEmpty {
                clauses.append("folder IN (SELECT rowid FROM folders WHERE instr(path, ?) = 1)")
                bindings.append(query.folder.hasSuffix("/") ? query.folder : query.folder + "/")
            }
            let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let term = text.hasPrefix("~/") ? (text as NSString).expandingTildeInPath : text
                let escaped = term.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
                bindings.append("%" + escaped + "%")
                let match = "LIKE ?\(bindings.count) ESCAPE '\\'"
                if term.contains("/") {
                    clauses.append("((SELECT path FROM folders WHERE rowid = folder) || name) \(match)")
                } else {
                    clauses.append("(name \(match) OR title \(match) OR identifier \(match) OR folder IN (SELECT rowid FROM folders WHERE path \(match)))")
                }
            }
            let predicate = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let sql = """
            SELECT (SELECT path FROM folders WHERE rowid = folder) || name,
                   kind, bytes, modified, partial, title, version, identifier, device, inode, changed, restricted
            FROM files \(predicate)
            ORDER BY \(query.sort.column), rowid
            LIMIT \(CatalogQuery.pageSize + 1) OFFSET \(max(0, query.page) * CatalogQuery.pageSize)
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.storage }
            sqlite3_progress_handler(db, 4096, { _ in Task.isCancelled ? 1 : 0 }, nil)
            defer {
                sqlite3_finalize(statement)
                sqlite3_progress_handler(db, 0, nil, nil)
            }
            for (i, value) in bindings.enumerated() {
                sqlite3_bind_text(statement, Int32(i+1), value, -1, transient)
            }
            func string(_ i: Int32) -> String? {
                sqlite3_column_text(statement, i).map { String(cString: $0) }
            }
            var items = [CatalogEntry]()
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return items }
                try Task.checkCancellation()
                guard result == SQLITE_ROW, let path = string(0),
                      let kind = FileKind(rawValue: Int(sqlite3_column_int(statement, 1))) else { throw Failure.storage }
                let id = FileID(device: sqlite3_column_int(statement, 8),
                                inode: UInt64(bitPattern: sqlite3_column_int64(statement, 9)))
                let stamp = DiskStamp(id: id, changed: sqlite3_column_int64(statement, 10),
                                      restricted: sqlite3_column_int(statement, 11) != 0)
                items.append(CatalogEntry(path: path, kind: kind, bytes: sqlite3_column_int64(statement, 2),
                                          modified: sqlite3_column_int64(statement, 3),
                                          partial: sqlite3_column_int(statement, 4) != 0, stamp: stamp,
                                          title: string(5), version: string(6), identifier: string(7)))
            }
        }
    }
}
