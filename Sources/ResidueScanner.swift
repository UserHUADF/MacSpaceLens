import AppKit
import Darwin

struct Residue: Identifiable {
    let identifier: String
    let item: RemovalItem
    var id: String { item.path }

    // Only the scanner can tie a snapshot to an eligible identifier and location.
    fileprivate init(identifier: String, item: RemovalItem) {
        self.identifier = identifier
        self.item = item
    }
}

struct ResidueScan {
    var entries = [Residue]()
    var skipped = 0

    var groups: [ResidueGroup] {
        Dictionary(grouping: entries, by: \.identifier).map { ResidueGroup(id: $0.key, entries: $0.value) }
            .sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}

struct ResidueGroup: Identifiable {
    let id: String
    let entries: [Residue]
    var bytes: Int64 { entries.reduce(0) { $0 + $1.item.bytes } }
    var quickPicks: [String] { entries.filter { !$0.item.role.optionalData }.map(\.id) }
}

struct ResidueScanner {
    let policy: RemovalPolicy
    let appRoots: [String]
    let running: () -> [String]
    let registered: (String) -> Bool
    var catalog: CatalogIndex?

    static let local = ResidueScanner(
        policy: .current, appRoots: ["/Applications", RemovalPolicy.current.home + "/Applications", "/System/Applications"],
        running: { NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier) },
        registered: { !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0).isEmpty }
    )

    private static let locations: [(folder: String, suffix: String, role: RemovalRole)] = [
        ("Caches", "", .cache), ("Logs", "", .logs), ("Preferences", ".plist", .preferences),
        ("Saved Application State", ".savedState", .state), ("Application Support", "", .support),
        ("WebKit", "", .website), ("HTTPStorages", "", .website)
    ]

    private static func eligible(_ id: String) -> Bool {
        let lower = id.lowercased()
        guard id.utf8.count <= 180, !lower.hasPrefix("group."), !lower.hasPrefix("apple."), !lower.hasSuffix(".app"),
              !lower.hasPrefix("com.apple."), !lower.hasPrefix("io.github.userhuadf.macspacelens"),
              ScanPrivacy.kind(id) == .visible,
              id.range(of: #"\A[A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}\z"#,
                       options: .regularExpression) != nil else { return false }
        return !lower.split(separator: ".").contains { part in
            ["helper", "agent", "daemon", "service", "updater", "shipit", "xpc", "extension", "widget"].contains {
                part.hasSuffix($0)
            }
        }
    }

    private func enoughEvidence(_ roles: [RemovalRole]) -> Bool {
        roles.contains(.cache) || roles.contains(.logs) || roles.contains(.state) ||
            (roles.contains(.preferences) && roles.count > 1)
    }

    // Do not start the full disk index. Only inspect app bundle metadata in standard
    // locations, plus running apps and Launch Services registrations elsewhere.
    func protectedIDs(_ identifiers: Set<String>) throws -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        var known = try catalog?.knownApplicationIDs() ?? []
        known.formUnion(running().map { $0.lowercased() })
        let meter = Scanner.Meter()
        var pending = appRoots
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            let root = URL(filePath: folder, directoryHint: .isDirectory)
            for name in meter.names(root) {
                let path = folder + "/" + name
                var info = stat()
                guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
                    if errno == ENOENT || errno == ELOOP { continue }
                    throw CocoaError(.fileReadNoPermission)
                }
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
                if FileKind.classify(path: path, isDirectory: true) == .app {
                    if let id = AppMetadata(path: path).identifier { known.insert(id.lowercased()) }
                } else if !name.hasPrefix(".") {
                    pending.append(path)
                }
            }
        }
        guard meter.skipped.isEmpty else { throw CocoaError(.fileReadNoPermission) }
        return Set(identifiers.filter { id in
            let key = id.lowercased()
            return known.contains(key) || known.contains { $0.hasPrefix(key + ".") || key.hasPrefix($0 + ".") } ||
                registered(id)
        })
    }

    func scan() throws -> ResidueScan {
        var result = ResidueScan()
        let meter = Scanner.Meter()
        var candidates = [String: [(path: String, role: RemovalRole, directory: Bool)]]()
        for (folder, suffix, role) in Self.locations {
            try Task.checkCancellation()
            let root = policy.home + "/Library/" + folder
            for name in meter.names(URL(filePath: root, directoryHint: .isDirectory)) {
                let ending = role == .logs && name.hasSuffix(".log") ? ".log" : suffix
                guard name.hasSuffix(ending) else { continue }
                let identifier = String(name.dropLast(ending.count))
                guard Self.eligible(identifier) else { continue }
                let directory = role != .preferences && ending != ".log"
                candidates[identifier, default: []].append((root + "/" + name, role, directory))
            }
        }
        result.skipped = meter.skipped.count
        let protected = try protectedIDs(Set(candidates.keys))
        for (id, matches) in candidates where !protected.contains(id) {
            try Task.checkCancellation()
            // A preference file, support folder or web store alone is weak evidence.
            guard enoughEvidence(matches.map(\.role)) else { continue }
            var entries = [Residue]()
            for (path, role, directory) in matches {
                guard let item = try? RemovalItem(path: path, role: role, expected: nil, opened: [], strict: true),
                      item.isDirectory == directory else {
                    result.skipped += 1
                    continue
                }
                entries.append(Residue(identifier: id, item: item))
            }
            if enoughEvidence(entries.map(\.item.role)) {
                result.entries += entries
            }
        }
        return result
    }
}
