import Foundation

enum Grade: String, CaseIterable {
    case clean = "建议清理"
    case review = "需要确认"
    case keep = "建议保留"

    var permission: String {
        switch self {
        case .clean: return "可清理 · 先退出相关应用"
        case .review: return "有条件清理 · 请逐项核实"
        case .keep: return "请勿直接删除"
        }
    }
}

struct Finding: Identifiable {
    let id: String
    let name: String
    let category: String
    let grade: Grade
    let bytes: Int64
    let paths: [URL]
    let reason: String
    let action: String
    let partial: Bool
    var files: [CacheFile] = []
    var targets: [SingleTarget] = []
    var eligibleBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var canClean: Bool { grade != .keep && !partial && !files.isEmpty }
}
