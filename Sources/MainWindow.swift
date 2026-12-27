import SwiftUI

enum LensTheme {
    private static func pair(_ day: Int, _ night: Int) -> Color {
        let color = NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        return Color(nsColor: color)
    }

    static let accent = pair(0x007568, 0x5FDDC5)
    static let canvas = pair(0xF1F5F7, 0x161C23)
    static let panel = pair(0xFFFFFF, 0x222B35)
    static let muted = pair(0x536576, 0xA9BCCC)
    static let amber = pair(0xA14F07, 0xFFBC71)
    static let blue = pair(0x416CA4, 0x8FBDFA)
    static let sidebar = pair(0x113345, 0x102733)
    static let mint = Color(red: 0.47, green: 0.92, blue: 0.83)
}

enum SectionID: String, CaseIterable {
    case cleanup = "空间清理", residues = "卸载残留", files = "全部文件", apps = "应用程序", installers = "安装包"
    var isCatalog: Bool { self != .cleanup && self != .residues }
    var kind: FileKind? {
        switch self {
        case .apps: return .app
        case .installers: return .installer
        default: return nil
        }
    }
    var symbol: String {
        switch self {
        case .cleanup: return "sparkles"
        case .residues: return "square.stack.3d.up.slash"
        case .files: return "doc.on.doc"
        case .apps: return "square.grid.2x2"
        case .installers: return "shippingbox"
        }
    }
}

struct MainWindow: View {
    @ObservedObject var lifetime: CleanupLifetime
    @State private var section = SectionID.cleanup
    @State private var disk = Disk()
    @StateObject private var catalog = CatalogModel()
    @State private var residues = ResidueSession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(spacing: 0) {
            sidebar.disabled(lifetime.checking || lifetime.moving)
            ZStack {
                // Keep the selection and ongoing operations alive while browsing.
                Dashboard(lifetime: lifetime)
                    .disabled(section != .cleanup)
                    .allowsHitTesting(section == .cleanup)
                    .accessibilityHidden(section != .cleanup)
                    .opacity(section == .cleanup ? 1 : 0)
                if section == .residues {
                    ResidueBrowser(session: $residues, lifetime: lifetime, catalog: catalog)
                } else if section.isCatalog {
                    CatalogBrowser(section: section, model: catalog, lifetime: lifetime).id(section)
                }
            }
        }
        .background(LensTheme.canvas)
        .tint(LensTheme.accent)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { disk = Disk() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SpaceLensDiskDidRefresh"))) { _ in
            disk = Disk()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SpaceLensFilesMoved"))) { _ in
            catalog.outdated = true
            residues = ResidueSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SpaceLensCatalogChanged"))) { _ in
            if section != .residues { residues = ResidueSession() }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 44, height: 44)
                Text("空间透镜").font(.system(size: 18, weight: .semibold))
            }.padding(.leading, 4).padding(.top, 21).padding(.bottom, 32)
            navigation(.cleanup).padding(.bottom, 4)
            navigation(.residues)
            Divider().overlay(.white.opacity(0.16)).padding(.vertical, 20).padding(.horizontal, 10)
            Text("本机查找").font(.callout.weight(.medium)).foregroundStyle(.white.opacity(0.69))
                .padding(.leading, 12).padding(.bottom, 9)
            ForEach(SectionID.allCases.filter(\.isCatalog), id: \.self) { item in
                navigation(item).padding(.bottom, 4)
            }
            Spacer()
            if catalog.running && !section.isCatalog {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在查找文件").font(.callout)
                }
                .environment(\.colorScheme, .dark)
                .padding(.leading, 12).padding(.bottom, 18)
            }
            if disk.total > 0 {
                storage.padding(.horizontal, 10).padding(.bottom, 26)
            }
        }
        .padding(.horizontal, 12).frame(width: 185).frame(maxHeight: .infinity)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [LensTheme.sidebar, Color(red: 0.045, green: 0.115, blue: 0.18)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private func navigation(_ item: SectionID) -> some View {
        let active = item == section
        return Button {
            section = item
        } label: {
            HStack(spacing: 0) {
                Image(systemName: item.symbol).font(.system(size: 16, weight: .medium)).frame(width: 19).padding(.trailing, 9)
                Text(item.rawValue).font(.system(size: 14, weight: active ? .semibold : .regular)).fixedSize()
                Spacer(minLength: 4)
                if item.isCatalog, catalog.progress.total > 0 {
                    let count = catalog.progress.count(item.kind)
                    Text(count >= 10_000 ? String(format: "%.1f万", Double(count) / 10_000) : count.formatted())
                        .font(.caption.monospacedDigit()).minimumScaleFactor(0.78)
                        .help("已找到 \(count.formatted()) 项")
                }
            }
            .lineLimit(1).padding(.horizontal, 11).frame(height: 42)
            .foregroundStyle(active ? LensTheme.mint : .white.opacity(0.89))
            .background(active ? LensTheme.mint.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private var storage: some View {
        let ratio = min(1.0, max(0, 1 - Double(disk.available) / Double(disk.total)))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Image(systemName: "internaldrive")
                Text("启动盘").font(.callout.weight(.medium))
                Spacer(minLength: 2)
                Text("已用 " + ratio.formatted(.percent.precision(.fractionLength(0))))
                    .font(.callout.monospacedDigit()).foregroundStyle(.white.opacity(0.82))
            }.lineLimit(1).minimumScaleFactor(0.88)
            GeometryReader { proxy in
                Capsule().fill(.white.opacity(0.21))
                    .overlay(alignment: .leading) {
                        Capsule().fill(ratio >= 0.90 ? Color(red: 1, green: 0.74, blue: 0.43) : LensTheme.mint).frame(width: proxy.size.width * ratio)
                    }
            }.frame(height: 6).accessibilityLabel("已用 \(ratio.formatted(.percent))")
            VStack(alignment: .leading, spacing: 4) {
                Text(capacity(disk.available) + " 可用").font(.system(size: 14, weight: .medium))
                Text("共 " + capacity(disk.total)).font(.callout).foregroundStyle(.white.opacity(0.71))
            }
        }
    }
}
