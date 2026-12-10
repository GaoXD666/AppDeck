import SwiftUI
import AppKit
import ApplicationServices
import UniformTypeIdentifiers
import Carbon.HIToolbox
import CoreServices
import ServiceManagement
import IOKit
import IOKit.ps
import CoreLocation
import EventKit
import Lottie

/// 面板宽度。必须与 LauncherView 的 .frame(width:) 保持一致，
/// 否则刘海避让计算会算错面板边界。
private let panelWidth: CGFloat = 654   // 8×66 + 7×10 = 598 图标栅格 + 左右各 28pt 版心

/// 开机启动的唯一渠道：app 内开关增删这个 LaunchAgent 文件。
/// 系统登录项里不应再有 AppDeck——那是重复渠道，重启会双开（见 removeExternalLoginItem）
private let launchAgentPath = NSHomeDirectory() + "/Library/LaunchAgents/com.appdeck.launcher.plist"

/// 开机启动状态与切换（LaunchAgent 文件增删）——面板与设置窗口共用。
/// 切到开启时顺手清掉可能残留的系统登录项，保证 LaunchAgent 是唯一渠道
func loginItemEnabled() -> Bool {
    FileManager.default.fileExists(atPath: launchAgentPath)
}

func toggleLoginItem() {
    if loginItemEnabled() {
        try? FileManager.default.removeItem(atPath: launchAgentPath)
        return
    }
    let dir = (launchAgentPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>com.appdeck.launcher</string>
        <key>ProgramArguments</key>
        <array>
            <string>/Applications/AppDeck.app/Contents/MacOS/AppDeck</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
    </dict>
    </plist>
    """
    try? plist.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
    removeExternalLoginItem()
}

// MARK: - 模型

struct AppEntry: Identifiable, Hashable {
    /// 身份即路径：后台重扫后同路径条目身份不变，SwiftUI 走 diff 而不是整树重建
    var id: String { path }
    let name: String   // 显示名（本地化名，如「飞书」；Finder 里显示的就是它）
    let alias: String  // 磁盘文件名（如「Lark」），作为搜索兜底别名
    let path: String
    let pinyinFull: String
    let pinyinInitials: String

    /// 图标必须缓存：NSWorkspace.icon(forFile:) 每次都同步走 LaunchServices 读盘，
    /// 而 body 每重算一次就重新求值一遍——不缓存等于每帧都在打磁盘
    private static let iconCache = NSCache<NSString, NSImage>()

    var icon: NSImage {
        if let cached = Self.iconCache.object(forKey: path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        Self.iconCache.setObject(image, forKey: path as NSString)
        return image
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let q = query.lowercased()
        return name.lowercased().contains(q)
            || alias.lowercased().contains(q)
            || pinyinFull.contains(q)
            || pinyinInitials.contains(q)
    }
}

struct AppGroup: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var appPaths: [String] = []
    var icon: String? = nil // 自定义 emoji 图标；空则显示组内应用缩略图
}

/// 常用行条目：应用或文件夹快捷入口
struct PinnedItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var kind: String       // "app" | "folder"
    var path: String
    var name: String?      // 文件夹显示名（App 用系统图标自带名）
}

// MARK: - 拼音

func toPinyin(_ text: String) -> (full: String, initials: String) {
    let mutable = NSMutableString(string: text) as CFMutableString
    CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
    CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
    let latin = mutable as String
    let syllables = latin.split(separator: " ").map(String.init).filter { !$0.isEmpty }
    let full = syllables.joined().lowercased()
    let initials = syllables.compactMap { $0.first }.map { String($0) }.joined().lowercased()
    return (full, initials)
}

// MARK: - 字体主题（大小/粗细全局可调，布局自适应不崩）

final class FontTheme: ObservableObject {
    @Published var scale: CGFloat {
        didSet { UserDefaults.standard.set(Double(scale), forKey: "fontScale") }
    }
    @Published var weightName: String {
        didSet { UserDefaults.standard.set(weightName, forKey: "fontWeight") }
    }

    init() {
        let s = UserDefaults.standard.double(forKey: "fontScale")
        scale = s == 0 ? 1.0 : CGFloat(s)
        weightName = UserDefaults.standard.string(forKey: "fontWeight") ?? "medium"
    }

    /// 三档字重直接映射系统字重
    var weight: Font.Weight {
        switch weightName {
        case "regular":  return .regular
        case "medium":   return .medium
        case "semibold": return .semibold
        default:         return .medium
        }
    }

    var weightLabel: String {
        switch weightName {
        case "regular":  return "常规"
        case "medium":   return "中等"
        case "semibold": return "半粗"
        default:         return weightName
        }
    }

    /// 统一入口：所有文字都用这个构造字体，保证缩放一致。
    /// 全面板只用系统字体（SF Pro），与 macOS 其它应用同一套排版
    func font(_ size: CGFloat) -> Font {
        .system(size: size * scale, weight: weight)
    }

    static let scaleOptions: [(value: CGFloat, label: String)] = [
        (0.9, "小"), (1.0, "标准"), (1.15, "大"), (1.3, "特大")
    ]
    static let weightOptions: [(value: String, label: String)] = [
        ("regular", "常规"), ("medium", "中等"), ("semibold", "半粗")
    ]
}

// MARK: - 存储

class Store: ObservableObject {
    @Published var groups: [AppGroup] = []
    @Published var hiddenApps: Set<String> = []
    @Published var pinnedItems: [PinnedItem] = []   // 顶部常用行：应用 + 文件夹混排（手动置顶）
    @Published var customNames: [String: String] = [:]  // 用户自定义应用名（path → 显示名）

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AppDeck")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("layout.json")
    }

    init() { load(); Self.live = self }

    /// 供退出前兜底落盘（保存是防抖的，不 flush 会丢掉最后一次改动的尾巴）
    static weak var live: Store?

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode(SavedLayout.self, from: data) else { return }
        groups = saved.groups
        // 存量数据可能存在「一个应用在多个分组」：按分组顺序只保留第一份
        var seen = Set<String>()
        for i in groups.indices {
            groups[i].appPaths = groups[i].appPaths.filter { seen.insert($0).inserted }
        }
        hiddenApps = Set(saved.hiddenApps)
        customNames = saved.customNames ?? [:]
        // 迁移：旧文件只有 pinnedApps（纯应用），转成 items；新文件直接读 items
        if let items = saved.pinnedItems {
            pinnedItems = items
        } else {
            pinnedItems = (saved.pinnedApps ?? []).map {
                PinnedItem(kind: "app", path: $0)
            }
        }
    }

    /// 保存走防抖 + 后台写盘：拖拽排序时每跨过一个瓷贴就调一次，
    /// 同步 JSON 编码 + 写盘会把整条拖拽链路拖成幻灯片
    private var saveWork: DispatchWorkItem?
    private let saveQueue = DispatchQueue(label: "appdeck.store", qos: .utility)

    func save() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeNow() }
        saveWork = work
        saveQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func flush() {
        saveWork?.cancel()
        saveWork = nil
        writeNow()
    }

    private func writeNow() {
        let payload = SavedLayout(groups: groups, hiddenApps: Array(hiddenApps),
                                  pinnedApps: pinnedItems.filter { $0.kind == "app" }.map(\.path),
                                  pinnedItems: pinnedItems,
                                  customNames: customNames)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 自定义应用名：右键「重命名」写入，显示时优先于扫描名；留空恢复默认
    func setCustomName(path: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            customNames.removeValue(forKey: path)
        } else {
            customNames[path] = trimmed
        }
        save()
    }

    func displayName(for entry: AppEntry) -> String {
        customNames[entry.path] ?? entry.name
    }

    // MARK: 置顶

    func togglePin(appPath: String) {
        if let i = pinnedItems.firstIndex(where: { $0.kind == "app" && $0.path == appPath }) {
            pinnedItems.remove(at: i)
        } else {
            pinnedItems.append(PinnedItem(kind: "app", path: appPath))
        }
        save()
    }

    func pin(appPath: String) {
        guard !pinnedItems.contains(where: { $0.kind == "app" && $0.path == appPath }) else { return }
        pinnedItems.append(PinnedItem(kind: "app", path: appPath))
        save()
    }

    /// 添加文件夹快捷入口（Finder 拖入 / 设置菜单添加）
    func addFolderPin(path: String) {
        guard !pinnedItems.contains(where: { $0.kind == "folder" && $0.path == path }) else { return }
        let name = ((path as NSString).lastPathComponent)
        pinnedItems.append(PinnedItem(kind: "folder", path: path, name: name))
        save()
    }

    func removePinned(id: UUID) {
        pinnedItems.removeAll { $0.id == id }
        save()
    }

    func renamePinned(id: UUID, to name: String) {
        guard let i = pinnedItems.firstIndex(where: { $0.id == id }) else { return }
        pinnedItems[i].name = name
        save()
    }

    /// 拖动常用行排序：把 from 位置的置顶移到 to 位置之前
    func movePinned(from: Int, to: Int) {
        guard from != to,
              pinnedItems.indices.contains(from),
              pinnedItems.indices.contains(to) else { return }
        let p = pinnedItems.remove(at: from)
        pinnedItems.insert(p, at: to)
        save()
    }

    func createGroup(named name: String) {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        groups.append(AppGroup(name: name))
        save()
    }

    func renameGroup(id: UUID, to name: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = name
        save()
    }

    func deleteGroup(id: UUID) {
        groups.removeAll { $0.id == id }
        save()
    }

    /// 拖动分组排序：把 id 的分组移到 targetID 之前
    func moveGroup(id: UUID, before targetID: UUID) {
        guard id != targetID,
              groups.contains(where: { $0.id == id }),
              let targetIndex = groups.firstIndex(where: { $0.id == targetID }) else { return }
        let g = groups.first { $0.id == id }!
        groups.removeAll { $0.id == id }
        let insertIndex = groups.firstIndex(where: { $0.id == targetID }) ?? targetIndex
        groups.insert(g, at: insertIndex)
        save()
    }

    func setGroupIcon(id: UUID, icon: String?) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].icon = icon
        save()
    }

    /// 应用归组：一个应用只属于一个分组。先从其它分组里摘掉再挂到目标组——
    /// 从别的组拖过来就是「移动」，不会留下一份副本。
    func assign(appPath: String, to groupID: UUID) {
        guard let i = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let already = groups[i].appPaths.contains(appPath)
        for j in groups.indices where j != i {
            groups[j].appPaths.removeAll { $0 == appPath }
        }
        if !already { groups[i].appPaths.append(appPath) }
        save()
    }

    func remove(appPath: String, from groupID: UUID) {
        guard let i = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[i].appPaths.removeAll { $0 == appPath }
        save()
    }

    /// 应用当前所属的分组（独占归属，最多一个）
    func groupContaining(_ path: String) -> AppGroup? {
        groups.first { $0.appPaths.contains(path) }
    }

    func exportLayout(to url: URL) {
        let payload = SavedLayout(groups: groups, hiddenApps: Array(hiddenApps))
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url)
    }

    func importLayout(from url: URL) {
        guard let data = try? Data(contentsOf: url),
              let loaded = try? JSONDecoder().decode(SavedLayout.self, from: data) else { return }
        groups = loaded.groups
        hiddenApps = Set(loaded.hiddenApps)
        save()
    }

    struct SavedLayout: Codable {
        var groups: [AppGroup]
        var hiddenApps: [String]
        var pinnedApps: [String]? = nil    // 旧版：纯应用路径（保留兼容，读旧文件迁移用）
        var pinnedItems: [PinnedItem]? = nil  // 新版：应用+文件夹混排
        var customNames: [String: String]? = nil  // 用户自定义应用名（path → 显示名）
    }
}

// MARK: - 扫描

class AppScanner: ObservableObject {
    @Published var apps: [AppEntry] = []
    /// path → 条目：分组瓷贴缩略图、常用行都要按路径反查，原来每次都线性扫全表
    private(set) var byPath: [String: AppEntry] = [:]

    private func apply(_ list: [AppEntry]) {
        apps = list
        byPath = Dictionary(list.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// 解析 app 的本地化显示名：Finder 里显示「飞书」，磁盘文件名却是 Lark.app——
    /// 中文名通常藏在 zh_CN/zh-Hans 的 InfoPlist.strings（CFBundleDisplayName）里。
    /// 但 macOS 26 的系统应用（备忘录/无边记等）bundle 内没有 InfoPlist.strings，
    /// 中文名集中存放在系统里，只能通过 Spotlight 元数据（kMDItemDisplayName）拿到。
    /// 优先级：中文本地化名 > Spotlight 本地化显示名 > Info.plist 显示名 > CFBundleName > 文件名。
    static func resolveDisplayName(appPath: String, fileBase: String) -> String {
        let resDir = appPath + "/Contents/Resources"
        for loc in ["zh_CN", "zh-Hans"] {
            let sp = resDir + "/" + loc + ".lproj/InfoPlist.strings"
            if let d = NSDictionary(contentsOfFile: sp) as? [String: Any] {
                if let v = (d["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
                if let v = (d["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
            }
        }
        // Spotlight 兜底：跟系统语言一致，系统应用（备忘录/无边记/计算器…）全靠它
        if let v = spotlightDisplayName(appPath) { return v }
        if let info = NSDictionary(contentsOfFile: appPath + "/Contents/Info.plist") as? [String: Any] {
            if let v = (info["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
            if let v = (info["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
        }
        return fileBase
    }

    /// 从 Spotlight 元数据取本地化显示名（kMDItemDisplayName）。
    static func spotlightDisplayName(_ appPath: String) -> String? {
        guard let item = NSMetadataItem(url: URL(fileURLWithPath: appPath)) else { return nil }
        guard let v = item.value(forAttribute: kMDItemDisplayName as String) as? String,
              !v.isEmpty else { return nil }
        // 个别条目可能带 .app 后缀，统一剥掉
        let base = (v as NSString).deletingPathExtension
        return base.isEmpty ? nil : base
    }

    /// 上次扫描时间与代际号：节流重扫用前者，丢弃过期扫描结果用后者
    private var lastScanAt = Date.distantPast
    private var scanGeneration = 0

    func scan() {
        lastScanAt = Date()
        scanGeneration += 1
        let generation = scanGeneration
        // 扫描体（逐 app 读 InfoPlist.strings / Info.plist / Spotlight 元数据）是纯文件 IO，
        // 一百多个 app 要几十到几百毫秒——放后台跑，主线程只收最终结果，面板呼出不被卡住
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Self.scanStandardDirs()
            DispatchQueue.main.async {
                guard let self, generation == self.scanGeneration else { return } // 已被更新的扫描取代
                self.apply(found)
                // 全局补扫：用 mdfind（Spotlight 索引，秒回）找全盘所有 .app，
                // 覆盖自建 app（如用 codex 构建、不在任何标准目录里的）
                self.startGlobalScan()
            }
        }
    }

    /// 面板每次呼出调用：新装/重建的 app 自动出现，失效条目自动消失。
    /// 节流 5 秒，高频呼出（一天几十次）不会反复全盘 IO。
    func scanIfStale(minInterval: TimeInterval = 5) {
        guard Date().timeIntervalSince(lastScanAt) >= minInterval else { return }
        scan()
    }

    /// 标准目录扫描（纯函数，可在后台线程跑）。同名时越靠前的目录优先。
    private static func scanStandardDirs() -> [AppEntry] {
        let dirs = ["/Applications", "/System/Applications",
                    NSHomeDirectory() + "/Applications",
                    NSHomeDirectory() + "/Desktop",
                    NSHomeDirectory() + "/Downloads",
                    NSHomeDirectory() + "/Documents"]
        var found: [AppEntry] = []
        var seen = Set<String>()

        for dir in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let path = (dir as NSString).appendingPathComponent(item)
                let fileBase = (item as NSString).deletingPathExtension
                guard !seen.contains(fileBase) else { continue }
                seen.insert(fileBase)
                let name = resolveDisplayName(appPath: path, fileBase: fileBase)
                let py = toPinyin(name)
                found.append(AppEntry(name: name, alias: fileBase, path: path,
                                      pinyinFull: py.full, pinyinInitials: py.initials))
            }
        }
        return found.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private func startGlobalScan() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
            p.arguments = ["kMDItemContentTypeTree == 'com.apple.application-bundle'"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let paths = String(data: data, encoding: .utf8)?
                .split(separator: "\n").map(String.init) ?? []
            DispatchQueue.main.async { self?.mergeGlobalResults(paths) }
        }
    }

    private func mergeGlobalResults(_ paths: [String]) {
        let known = Set(apps.map(\.name))
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let extra = Self.collectGlobal(paths, known: known)
            guard !extra.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.apply((self.apps + extra).sorted { $0.name.localizedCompare($1.name) == .orderedAscending })
                print("[AppDeck] 全局补扫：+\(extra.count) 个（共 \(self.apps.count)）")
            }
        }
    }

    /// 过滤全盘 Spotlight 结果：逐条 fileExists + 读 InfoPlist.strings / Spotlight 元数据，
    /// 纯文件 IO，必须留在后台——原来跑在主线程，每次补扫都卡一下面板
    private static func collectGlobal(_ paths: [String], known: Set<String>) -> [AppEntry] {
        let fm = FileManager.default
        // 过滤噪音：库目录里的辅助程序、包管理器里的运行时、假 .app 目录
        let badMarkers = ["/Library/", "node_modules", "/Frameworks/", "/Helpers/",
                          "/.build/", "DerivedData", "/.Trash"]
        var seenNames = known
        var extra: [AppEntry] = []
        for path in paths {
            guard path.hasSuffix(".app") else { continue }
            guard !badMarkers.contains(where: { path.contains($0) }) else { continue }
            guard fm.fileExists(atPath: path + "/Contents/Info.plist") else { continue } // 真 bundle 才收
            let fileBase = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let name = AppScanner.resolveDisplayName(appPath: path, fileBase: fileBase)
            guard !seenNames.contains(name), !seenNames.contains(fileBase) else { continue }
            seenNames.insert(name)
            let py = toPinyin(name)
            extra.append(AppEntry(name: name, alias: fileBase, path: path, pinyinFull: py.full, pinyinInitials: py.initials))
        }
        return extra
    }
}

// MARK: - 图标视图

/// 可点击瓷贴的悬停反馈：光晕从内容背后晕开（无框无边），配合轻微放大。
/// 目的：让「点上去一定有反应」变成可预判的事——亮了才点，没亮说明在缝隙上。
struct TileHoverEffect: ViewModifier {
    @State private var hovered = false
    var corner: CGFloat = 8

    func body(content: Content) -> some View {
        content
            // 悬停 = 一块标准圆角底（macOS 列表/网格的通用反馈），不用光晕、不缩放
            .background(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.06 : 0))
            )
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

/// 流式布局：子视图一行放不下自动换行（常用行置顶数量不固定，HStack 会横向溢出，
/// 换行才是正解；面板高度由 GeometryReader 桥自动跟随）
struct FlowLayout: Layout {
    var spacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > 0, x + s.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth,
                      height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > 0, x + s.width > bounds.width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                      proposal: .unspecified)
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}

struct AppIconView: View {
    @EnvironmentObject var theme: FontTheme
    let entry: AppEntry
    var showBadge: Bool = false
    /// 自定义名：用户重命名后原样上屏（nil = 用扫描名）
    var displayName: String? = nil
    let onTap: () -> Void

    var body: some View {
        // 不用 Button：macOS 上 Button 的按压手势会吃掉拖拽手势，.onDrag 永远不触发
        // （托盘里的图标因此拖不动）。与分组瓷贴、常用行瓷贴同一套：contentShape + onTapGesture + onDrag
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Image(nsImage: entry.icon)
                    .resizable()
                    .frame(width: 46, height: 46)
                if showBadge {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 8, height: 8)
                        .offset(x: 3, y: -1)
                }
            }
            Text(displayName ?? entry.name)
                .font(theme.font(11))
                .lineLimit(1)
                // 先微缩再截断：长名尽量完整展示
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
                .foregroundStyle(.primary)
                // 定宽 60：三个区域的标签同宽，缩放与截断的时机完全一致
                .frame(width: 60)
                .multilineTextAlignment(.center)
        }
        // 定宽 66：与常用行/分组行瓷贴同宽，网格逐列对齐
        .frame(width: 66)
        .padding(.vertical, 6)
        .modifier(TileHoverEffect())
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onDrag { NSItemProvider(object: entry.path as NSString) } preview: {
            // 紧凑预览：只带应用图标，不带卡片和文字
            Image(nsImage: entry.icon)
                .resizable()
                .frame(width: 46, height: 46)
        }
    }
}

// MARK: - 分组瓷贴（文件夹样式，支持拖动排序）

/// 分组图标池：SF Symbol，右键点选即设，无需打字
let symbolPool = ["folder.fill", "star.fill", "globe", "wrench.and.screwdriver.fill",
                  "paintbrush.fill", "chart.bar.fill", "cart.fill", "briefcase.fill",
                  "brain.head.profile", "heart.fill", "flame.fill", "gamecontroller.fill",
                  "film.fill", "music.note", "camera.fill", "book.fill",
                  "lightbulb.fill", "cpu", "iphone", "desktopcomputer",
                  "airplane", "house.fill", "creditcard.fill", "gift.fill",
                  "checklist", "puzzlepiece.fill", "hammer.fill", "leaf.fill",
                  "drop.fill", "bolt.fill", "graduationcap.fill", "stethoscope",
                  "scissors", "terminal.fill", "shippingbox.fill"]

/// 系统文件夹图标：与 Finder 完全一致的那枚蓝色文件夹
private let systemFolderIcon = NSWorkspace.shared.icon(forFileType: "public.folder")

/// 文件夹入口的真实 Finder 图标（用户在 Finder 里改过颜色/图标会跟着变）；按路径缓存，布局反复测量时不重复读盘
private var folderIconCache: [String: NSImage] = [:]
private func folderIcon(for path: String) -> NSImage {
    if let cached = folderIconCache[path] { return cached }
    let icon = FileManager.default.fileExists(atPath: path)
        ? NSWorkspace.shared.icon(forFile: path)
        : systemFolderIcon
    folderIconCache[path] = icon
    return icon
}

struct GroupChip: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var theme: FontTheme
    let group: AppGroup
    @Binding var draggingGroupID: UUID? // 正在被拖动排序的分组；nil = 没有分组拖拽
    let miniApps: [AppEntry] // 组内应用，用于文件夹瓷贴的缩略图
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let onSetIcon: () -> Void
    let onDropApp: (String) -> Void // 应用拖入瓷贴时回调（由上层负责加组 + 提示 + 清搜索）
    var onHoverSelect: () -> Void = {} // 悬停即切换到该分组（上层负责拖拽期守卫）

    @State private var isTargeted = false

    /// 瓷贴正脸：本体与拖拽预览共用同一绘制，拖动时不会出现带文字标签的「分身」。
    /// 默认是系统文件夹图标 + 组内首个应用缩略图（Finder 的做法）；
    /// 用户在右键菜单里指定过 SF Symbol 就用符号——存量里的 emoji 不是合法符号名，
    /// 会自动回落到文件夹样式，无需迁移数据
    private var tileFace: some View {
        ZStack(alignment: .bottomTrailing) {
            if let icon = group.icon, !icon.isEmpty,
               NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 46, height: 46)
            } else {
                Image(nsImage: systemFolderIcon)
                    .resizable()
                    .frame(width: 46, height: 46)
                if let first = miniApps.first {
                    Image(nsImage: first.icon)
                        .resizable()
                        .frame(width: 20, height: 20)
                        .offset(x: 1, y: 1)
                }
            }
        }
        .frame(width: 46, height: 46)
    }

    var body: some View {
        VStack(spacing: 4) {
            tileFace
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isTargeted ? Color.primary.opacity(0.10)
                              : isSelected ? Color.primary.opacity(0.08)
                              : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
                )
                // 拖动中的本体淡化，跟随光标的只有一小块预览，视觉干净
                .opacity(draggingGroupID == group.id ? 0.3 : 1)

            Text(group.name)
                .font(theme.font(11))
                .lineLimit(1)
                // 定宽 60：瓷贴统一 66pt 宽，单行精确排 8 个（与常用行同节奏）
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(width: 60)
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        .modifier(TileHoverEffect())
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        // 悬停即显示该组应用，不用点击（AppKit 拖拽会话期间系统不派发 hover，
        // 且上层还有拖拽状态守卫，双保险避免拖拽排序时组跟着鼠标乱跳）
        .onHover { hovering in
            if hovering { onHoverSelect() }
        }
        // 拖动分组 = 排序（以 "group:" 前缀与应用拖拽区分）
        .onDrag {
            draggingGroupID = group.id
            return NSItemProvider(object: "group:\(group.id.uuidString)" as NSString)
        } preview: {
            tileFace // 自定义预览：只有 48pt 瓷贴本体，不带文字，杜绝大块「分身」拖影
        }
        .onDrop(of: [.text], delegate: ChipDropDelegate(
            group: group,
            draggingGroupID: $draggingGroupID,
            store: store,
            setIsTargeted: { isTargeted = $0 },
            onAddApp: onDropApp
        ))
            .contextMenu {
                Button("重命名") { onRename() }
                // 图标选择在面板内的豆腐块网格里完成（原生子菜单 35 个 emoji 会拉成长条，太丑）
                Button("选择图标…") { onSetIcon() }
                if group.icon != nil {
                    Button("清除图标") { store.setGroupIcon(id: group.id, icon: nil) }
                }
                Button("删除分组", role: .destructive) { onDelete() }
            }
    }
}

/// 分组瓷贴的投放代理，同时承担两件事：
/// 1. 分组拖拽经过时实时换位排序（dropEntered 即移动，iOS 手感）——
///    旧版闭包式 onDrop 在「拖拽源与投放目标是同类视图」时回调不可靠，是排序失灵的根因
/// 2. 应用拖进来时归到该分组（从别的组拖来 = 移动，不会留下副本）
struct ChipDropDelegate: DropDelegate {
    let group: AppGroup
    @Binding var draggingGroupID: UUID?
    let store: Store
    let setIsTargeted: (Bool) -> Void
    let onAddApp: (String) -> Void

    func dropEntered(info: DropInfo) {
        setIsTargeted(true)
        guard let dragged = draggingGroupID, dragged != group.id else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            store.moveGroup(id: dragged, before: group.id)
        }
    }

    func dropExited(info: DropInfo) { setIsTargeted(false) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        // 分组拖拽走 .move（排序语义）；应用拖入走 .copy
        DropProposal(operation: draggingGroupID != nil ? .move : .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { setIsTargeted(false) }
        // 分组排序已在 dropEntered 实时完成，松手只收尾
        if draggingGroupID != nil {
            draggingGroupID = nil
            return true
        }
        // 应用投放 → 归到该分组（由上层回调统一处理：改组 + 气泡提示 + 清空搜索）
        var accepted = false
        for provider in info.itemProviders(for: [.text]) {
            provider.loadObject(ofClass: NSString.self) { item, _ in
                guard let payload = item as? String, !payload.hasPrefix("group:") else { return }
                DispatchQueue.main.async {
                    onAddApp(payload)
                }
            }
            accepted = true
        }
        return accepted
    }
}

/// 常用行图标（44pt）的投放代理，与 ChipDropDelegate 同一套手感：
/// 1. 置顶项互相拖拽时实时换位排序（"pin:" 前缀 payload）
/// 2. 应用拖进来 = 置顶（搜索结果/分组里的图标拖上来即可）
/// 3. Finder 文件夹拖进来 = 添加文件夹快捷入口
struct PinDropDelegate: DropDelegate {
    let index: Int
    @Binding var draggingPin: Int?
    let store: Store
    let onAddApp: (String) -> Void
    var onAddFolder: (String) -> Void = { _ in }

    func dropEntered(info: DropInfo) {
        guard let from = draggingPin, from != index else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            store.movePinned(from: from, to: index)
            draggingPin = index
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: draggingPin != nil ? .move : .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { draggingPin = nil }
        if draggingPin != nil { return true }   // 排序已在 dropEntered 实时完成
        var accepted = false
        // Finder 文件夹拖入（fileURL 优先）
        for provider in info.itemProviders(for: [.fileURL]) {
            _ = provider.loadObject(ofClass: URL.self) { obj, _ in
                guard let url = obj as URL? else { return }
                DispatchQueue.main.async { onAddFolder(url.path) }
            }
            accepted = true
        }
        // 应用图标拖入（text payload：区分 group:/pin: 前缀）
        for provider in info.itemProviders(for: [.text]) {
            provider.loadObject(ofClass: NSString.self) { item, _ in
                guard let payload = item as? String,
                      !payload.hasPrefix("group:"), !payload.hasPrefix("pin:") else { return }
                DispatchQueue.main.async { onAddApp(payload) }
            }
            accepted = true
        }
        return accepted
    }
}

/// 常用行空白区域的投放：应用拖到行内非图标处 = 追加置顶；文件夹 = 添加入口
struct PinAppendDropDelegate: DropDelegate {
    let store: Store
    let onAddApp: (String) -> Void
    var onAddFolder: (String) -> Void = { _ in }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        var accepted = false
        for provider in info.itemProviders(for: [.fileURL]) {
            _ = provider.loadObject(ofClass: URL.self) { obj, _ in
                guard let url = obj as URL? else { return }
                DispatchQueue.main.async { onAddFolder(url.path) }
            }
            accepted = true
        }
        for provider in info.itemProviders(for: [.text]) {
            provider.loadObject(ofClass: NSString.self) { item, _ in
                guard let payload = item as? String,
                      !payload.hasPrefix("group:"), !payload.hasPrefix("pin:") else { return }
                DispatchQueue.main.async { onAddApp(payload) }
            }
            accepted = true
        }
        return accepted
    }
}

// MARK: - 面板卡片背景（macOS 26 液态玻璃，旧系统回退毛玻璃）

// MARK: - 动态天气图标（太阳/月亮/云絮/雨丝/雪花/闪电）

/// 天气码 → Meteocons 动画名（basmilius/meteocons，MIT 授权）
func weatherAnimationName(code: Int?, isNight: Bool) -> String? {
    guard let code else { return isNight ? "clear-night" : "clear-day" }
    switch code {
    case 0, 1:
        return isNight ? "clear-night" : "clear-day"
    case 2:
        return isNight ? "partly-cloudy-night" : "partly-cloudy-day"
    case 3:
        return isNight ? "overcast-night" : "overcast-day"
    case 45, 48:
        return isNight ? "fog-night" : "fog-day"
    case 51...67, 80...82:
        return "rain"                                   // 官方雨无日夜分版，通用款日夜皆宜
    case 95...99:
        return isNight ? "thunderstorms-night-rain" : "thunderstorms-day-rain"
    case 71...77, 85, 86:
        return "snow"
    default:
        return nil                                      // 烟霾等无素材天气：退回 SF Symbol
    }
}

/// 门面上的动态天气图标：与温度同行，不占版面，也不会垫在文字底下。
/// （旧版是右上角一块 76pt 的半透明场景，状态条铺满宽度后它正好压在温度和倒计时后面）
struct WeatherGlyph: View {
    var code: Int?
    var isNight: Bool
    var fallbackSymbol: String
    var size: CGFloat = 24

    var body: some View {
        Group {
            if let name = weatherAnimationName(code: code, isNight: isNight),
               let anim = LottieAnimation.named(name, bundle: .main, subdirectory: "WeatherLottie") {
                LottieView(animation: anim)
                    .looping()
                    .animationSpeed(0.9)
                    .id(name)          // 天气码变化（晴→雨等）时强制切换动画实例
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.72))
                    .symbolRenderingMode(.hierarchical)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 日出日落（驱动天气动画的昼夜切换）

enum SkyPalette {
    /// 从 UserDefaults 读今天的日出日落（分钟数）；Open-Meteo 尚未写入时用杭州常见值兜底
    static func sunTimes() -> (sunrise: Int, sunset: Int) {
        let d = UserDefaults.standard
        let sr = d.object(forKey: "wxSunrise") as? Int ?? 350    // ≈05:50
        let ss = d.object(forKey: "wxSunset") as? Int ?? 1105    // ≈18:25
        return (sr, ss)
    }
}

// MARK: - 天气天空背景（系统天气那种：整块面板就是一片会呼吸的天空）

/// 悬停时换成手型指针：告诉用户这段文字可点
private struct PointerOnHover: ViewModifier {
    func body(content: Content) -> some View {
        content.onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

private extension View {
    func pointerOnHover() -> some View { modifier(PointerOnHover()) }
}

private func skyRGB(_ hex: Int) -> Color {
    Color(red: Double((hex >> 16) & 0xFF) / 255,
          green: Double((hex >> 8) & 0xFF) / 255,
          blue: Double(hex & 0xFF) / 255)
}

private enum SkyKind { case clear, partly, overcast, fog, rain, snow, thunder }

/// 可平铺的分形噪声云纹理：生成一次，之后每帧只做贴图平移。
/// 写实感的来源是噪声本身（云有絮状边缘、有孔洞），不是几何图形堆出来的卡通云团。
enum CloudTexture {
    static let side = 256

    /// 亮云絮（白）与暗云团（黑）：两种都预乘 alpha，绘制时直接叠在天色上
    static let light: CGImage? = make(tint: 255)
    static let dark: CGImage? = make(tint: 0)

    /// 启动时在后台预热，避免首次呼出面板才现算
    static func warm() {
        DispatchQueue.global(qos: .userInitiated).async { _ = light; _ = dark }
    }

    /// 整数哈希 → 0...1：闪电等按「周期序号」取随机量用
    static func hash(_ x: Int, _ y: Int, _ seed: Int) -> Double {
        var h = (x &* 374761393) &+ (y &* 668265263) &+ (seed &* 362437)
        h = (h ^ (h >> 13)) &* 1274126177
        h = h ^ (h >> 16)
        return Double(h & 0xFFFFFF) / Double(0xFFFFFF)
    }

    /// 周期为 period 的值噪声：纹理按 period 平铺，横向接缝处连续
    private static func valueNoise(_ x: Double, _ y: Double, period: Int, seed: Int) -> Double {
        let xi = Int(x), yi = Int(y)
        let fx = x - Double(xi), fy = y - Double(yi)
        let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
        let x0 = xi % period, x1 = (xi + 1) % period
        let y0 = yi % period, y1 = (yi + 1) % period
        let a = hash(x0, y0, seed), b = hash(x1, y0, seed)
        let c = hash(x0, y1, seed), d = hash(x1, y1, seed)
        let top = a + (b - a) * sx
        return top + (c + (d - c) * sx - top) * sy
    }

    private static func make(tint: UInt8) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let u = Double(x) / Double(side), v = Double(y) / Double(side)
                var f = 0.0, amp = 0.5, freq = 4.0
                for o in 0..<5 {
                    f += amp * valueNoise(u * freq, v * freq, period: Int(freq), seed: 7 + o)
                    freq *= 2
                    amp *= 0.5
                }
                // 平滑阈值：低处全透明（露出天色），高处成团，边缘留一段柔和过渡
                let t = min(max((f - 0.36) / 0.36, 0), 1)
                let alpha = t * t * (3 - 2 * t)
                let i = (y * side + x) * 4
                let a = UInt8(alpha * 255)
                bytes[i] = UInt8(Double(tint) * alpha)     // 预乘
                bytes[i + 1] = bytes[i]
                bytes[i + 2] = bytes[i]
                bytes[i + 3] = a
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: side * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// 面板背景：整块动态天空。参考系统天气 App——天色随天气/昼夜变化，
/// 云层缓慢横移且分层视差，阴雨天再叠一层雨丝。面板内容固定用深色外观（白字压在暗天上）。
struct WeatherBackdrop: View {
    var code: Int?
    var isNight: Bool
    /// 面板收起时停掉动画，省电
    var animating: Bool = true
    /// 面板本次呼出的时刻：雷暴天据此在打开瞬间劈第一道
    var since: TimeInterval = 0

    private var kind: SkyKind {
        switch code ?? -1 {
        case 0, 1: return .clear
        case 2: return .partly
        case 3: return .overcast
        case 45, 48: return .fog
        case 51...67, 80...82: return .rain
        case 71...77, 85, 86: return .snow
        case 95...99: return .thunder
        default: return .partly        // 还没有天气数据：给一片普通的多云天
        }
    }

    private var sky: [Color] {
        switch kind {
        case .clear:    return isNight ? [skyRGB(0x0A0F24), skyRGB(0x1B2A4A)] : [skyRGB(0x2A6BC2), skyRGB(0x7FB4EA)]
        case .partly:   return isNight ? [skyRGB(0x121931), skyRGB(0x293451)] : [skyRGB(0x3B7AC9), skyRGB(0x9AC3E7)]
        case .overcast: return isNight ? [skyRGB(0x161B26), skyRGB(0x2B323F)] : [skyRGB(0x5F6B7B), skyRGB(0x9AA6B3)]
        case .fog:      return isNight ? [skyRGB(0x1A1F27), skyRGB(0x323943)] : [skyRGB(0x707A85), skyRGB(0xA9B2BB)]
        case .rain:     return isNight ? [skyRGB(0x0F131B), skyRGB(0x232934)] : [skyRGB(0x454F5D), skyRGB(0x74808E)]
        case .snow:     return isNight ? [skyRGB(0x1C232F), skyRGB(0x38414E)] : [skyRGB(0x7E8A97), skyRGB(0xB8C2CB)]
        case .thunder:  return isNight ? [skyRGB(0x191D25), skyRGB(0x383F4B)] : [skyRGB(0x2E343F), skyRGB(0x555E6B)]
        }
    }

    /// 云量：晴 0.12 → 阴雨 1.0
    private var cover: Double {
        switch kind {
        case .clear: return 0.12
        case .partly: return 0.5
        case .overcast: return 0.95
        case .fog: return 0.8
        case .snow: return 0.9
        case .rain, .thunder: return 1.0
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(colors: sky, startPoint: .top, endPoint: .bottom)
                if animating {
                    // 封顶 60fps：ProMotion 屏上 .animation 默认跟 120Hz 走，
                    // 云层移速很慢，多出来的一倍重绘换不到任何观感
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { tl in
                        layers(size: geo.size, t: tl.date.timeIntervalSinceReferenceDate)
                    }
                } else {
                    layers(size: geo.size, t: 0)
                }
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func layers(size: CGSize, t: Double) -> some View {
        // 天体：晴天白天的太阳柔光 / 夜里的月晕与星点
        if kind == .clear || kind == .partly {
            CelestialGlow(size: size, t: t, isNight: isNight,
                          strength: kind == .clear ? 1 : 0.55)
        }
        // 云：三层视差——远层暗而慢，近层亮而快。
        // 白天的云是亮的（暗云压得轻、亮云提得重），夜里才反过来；否则阴天白天会暗得像夜里
        CloudLayer(size: size, t: t, speed: 5, scale: 2.6,
                   image: CloudTexture.dark, opacity: (isNight ? 0.34 : 0.15) * cover)
        CloudLayer(size: size, t: t, speed: 9, scale: 1.9,
                   image: CloudTexture.light, opacity: (isNight ? 0.20 : 0.30) * cover)
        CloudLayer(size: size, t: t, speed: 16, scale: 1.3,
                   image: CloudTexture.light, opacity: (isNight ? 0.12 : 0.18) * cover)
        if kind == .rain || kind == .thunder {
            Precipitation(size: size, t: t, isSnow: false)
        } else if kind == .snow {
            Precipitation(size: size, t: t, isSnow: true)
        }
        if kind == .thunder {
            Lightning(size: size, t: t, since: since)
        }
    }
}

/// 一层云：把可平铺的噪声纹理铺满整块面板，按时间横向平移
private struct CloudLayer: View {
    let size: CGSize
    let t: Double
    let speed: Double
    let scale: CGFloat
    let image: CGImage?
    let opacity: Double

    var body: some View {
        if let image, opacity > 0.01 {
            Canvas { ctx, _ in
                // 透明度写进绘制上下文，而不是挂 .opacity() 修饰器——
                // 后者会给每层云单独开一个离屏合成层，三层就是三次全屏混合
                ctx.opacity = opacity
                let tile = CGFloat(CloudTexture.side) * scale
                let img = Image(decorative: image, scale: 1, orientation: .up)
                let offset = CGFloat(t * speed).truncatingRemainder(dividingBy: Double(tile))
                var y: CGFloat = 0
                while y < size.height {
                    var x = -offset
                    while x < size.width {
                        ctx.draw(img, in: CGRect(x: x, y: y, width: tile, height: tile))
                        x += tile
                    }
                    y += tile
                }
            }
        }
    }
}

/// 太阳柔光 / 月晕 + 星点（星点缓慢闪烁）
private struct CelestialGlow: View {
    let size: CGSize
    let t: Double
    let isNight: Bool
    let strength: Double

    private func rnd(_ i: Int, _ k: Double) -> Double {
        let v = sin(Double(i) * 12.9898 + k * 78.233) * 43758.5453
        return v - v.rounded(.down)
    }

    var body: some View {
        Canvas { ctx, _ in
            let center = CGPoint(x: size.width * 0.76, y: size.height * 0.14)
            let r = size.width * 0.62
            let tint = isNight ? Color.white : Color(red: 1, green: 0.95, blue: 0.80)
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
                     with: .radialGradient(
                        Gradient(colors: [tint.opacity((isNight ? 0.16 : 0.40) * strength), tint.opacity(0)]),
                        center: center, startRadius: 0, endRadius: r))
            guard isNight else { return }
            for i in 0..<46 {
                let x = rnd(i, 1) * size.width
                let y = rnd(i, 2) * size.height * 0.62
                let twinkle = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * (0.5 + rnd(i, 3)) + Double(i)))
                let d = 1.2 + rnd(i, 4) * 1.2
                ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)),
                         with: .color(.white.opacity(0.6 * twinkle)))
            }
        }
    }
}

/// 闪电：每 8 秒一个周期，约七成概率闪一次，落在周期内的随机时刻。
/// 亮度包络是「主闪 + 一次衰减的副闪」，整片天空被照亮一瞬，同时画一道带辉光的折线。
private struct Lightning: View {
    let size: CGSize
    let t: Double
    /// 面板本次呼出的时刻
    let since: Double

    var body: some View {
        Canvas { ctx, _ in
            let local = t - since
            guard local >= 0 else { return }
            let period = 5.0
            let cycle = Int((local / period).rounded(.down))
            // 第 0 个周期是「开场雷」：面板一弹出就劈，不掷骰子；之后每周期九成概率
            let opening = cycle == 0
            guard opening || CloudTexture.hash(cycle, 1, 91) < 0.9 else { return }
            let start = opening
                ? 0.10
                : Double(cycle) * period + 0.3 + CloudTexture.hash(cycle, 2, 91) * (period - 1.4)
            let dt = local - start
            guard dt >= 0, dt < 0.6 else { return }

            let main = exp(-dt / 0.06)
            let after = dt > 0.16 ? 0.6 * exp(-(dt - 0.16) / 0.09) : 0
            let k = min(max(main + after, 0), 1)

            // 天空整体提亮：云被照亮一瞬
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .color(.white.opacity(0.20 * k)))

            // 折线闪电：起点在顶部，向下带随机横向抖动
            var head = CGPoint(x: size.width * (0.18 + 0.64 * CloudTexture.hash(cycle, 3, 91)), y: -6)
            var bolt = Path()
            bolt.move(to: head)
            let segments = 7
            let step = size.height * 0.46 / CGFloat(segments)
            for i in 0..<segments {
                head = CGPoint(x: head.x + CGFloat(CloudTexture.hash(cycle, 10 + i, 91) - 0.5) * 58,
                               y: head.y + step)
                bolt.addLine(to: head)
            }
            // 落点处的辉光
            let glowR = size.width * 0.5
            ctx.fill(Path(ellipseIn: CGRect(x: head.x - glowR, y: head.y - glowR,
                                            width: glowR * 2, height: glowR * 2)),
                     with: .radialGradient(
                        Gradient(colors: [.white.opacity(0.30 * k), .white.opacity(0)]),
                        center: head, startRadius: 0, endRadius: glowR))
            // 三层描边：外晕 → 中层 → 亮芯
            ctx.stroke(bolt, with: .color(.white.opacity(0.22 * k)), lineWidth: 16)
            ctx.stroke(bolt, with: .color(.white.opacity(0.45 * k)), lineWidth: 6)
            ctx.stroke(bolt, with: .color(.white.opacity(0.95 * k)), lineWidth: 1.6)
        }
        .allowsHitTesting(false)
    }
}

/// 降水：雨是斜向短线，雪是缓慢飘落的小圆点
private struct Precipitation: View {
    let size: CGSize
    let t: Double
    let isSnow: Bool

    private func rnd(_ i: Int, _ k: Double) -> Double {
        let v = sin(Double(i) * 12.9898 + k * 78.233) * 43758.5453
        return v - v.rounded(.down)
    }

    var body: some View {
        Canvas { ctx, _ in
            let span = size.height + 120
            // 全部粒子攒成一条 Path 一次绘制：逐粒子 fill/stroke 要走 70–90 次绘制提交
            var path = Path()
            for i in 0..<(isSnow ? 70 : 90) {
                let speed = isSnow ? 40 + rnd(i, 1) * 40 : 620 + rnd(i, 1) * 380
                let y = (rnd(i, 2) * span + t * speed).truncatingRemainder(dividingBy: span) - 60
                let x = rnd(i, 3) * (size.width + 80) - 40
                if isSnow {
                    let r = 1.2 + rnd(i, 4) * 1.6
                    let sway = sin(t * 0.8 + Double(i)) * 10
                    path.addEllipse(in: CGRect(x: x + sway - r, y: y - r, width: 2 * r, height: 2 * r))
                } else {
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x - 5, y: y + 20))
                }
            }
            if isSnow {
                ctx.fill(path, with: .color(.white.opacity(0.55)))
            } else {
                ctx.stroke(path, with: .color(.white.opacity(0.28)), lineWidth: 1)
            }
        }
    }
}

// MARK: - 主界面

// MARK: - 系统定位（天气用）

/// 跟系统天气 App 同源的定位逻辑：CoreLocation 拿真实坐标，
/// 天气查询精确到所在位置，不再靠 IP 猜城市（IP 定位常偏）。
/// 坐标取到一次后缓存；权限被拒则静默回退 IP 定位。
final class LocationGate: NSObject, CLLocationManagerDelegate {
    static let shared = LocationGate()
    private let lm = CLLocationManager()
    private var requested = false
    private var geocodeRetries = 0

    override private init() {
        super.init()
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func request() {
        guard !requested else { return }
        requested = true
        switch lm.authorizationStatus {
        case .notDetermined:
            lm.requestWhenInUseAuthorization()
            lm.requestLocation()
        case .authorizedWhenInUse, .authorizedAlways:
            // 每次启动都刷新坐标与地名：之前只拿到过市级地名（如"杭州市"）也能自愈到区县
            lm.requestLocation()
        default:
            break   // 被拒：保持 IP 兜底
        }
    }

    /// 坐标缺失时的重试入口：授权弹窗系统只会弹一次，重复调用无副作用
    func retryIfNeeded() {
        guard UserDefaults.standard.object(forKey: "wxLat") == nil else { return }
        switch lm.authorizationStatus {
        case .notDetermined:
            requested = false
            request()
        case .authorizedWhenInUse, .authorizedAlways:
            lm.requestLocation()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let d = UserDefaults.standard
        d.set(loc.coordinate.latitude, forKey: "wxLat")
        d.set(loc.coordinate.longitude, forKey: "wxLon")
        reverseGeocode(loc)
    }

    /// 逆地理编码：区县名优先（如「上城区」）；只拿到市级就 3 秒后重试（最多 2 次）。
    /// 天气数据本就按经纬度查询（Open-Meteo），这里决定的是状态条上的地名标签精度
    private func reverseGeocode(_ loc: CLLocation) {
        let geocoder = CLGeocoder()   // 每次用新实例，避免并发请求互相取消
        geocoder.reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "zh_CN")) { [weak self] marks, _ in
            guard let m = marks?.first else { return }
            let district = m.subLocality ?? m.areasOfInterest?.first
            if let district, !district.isEmpty {
                UserDefaults.standard.set(district, forKey: "wxPlace")
            } else if let city = m.locality, !city.isEmpty {
                UserDefaults.standard.set(city, forKey: "wxPlace")
                if let self, self.geocodeRetries < 2 {
                    self.geocodeRetries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        self?.reverseGeocode(loc)
                    }
                }
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 静默失败：保持无坐标，天气走 IP 兜底
    }
}
// MARK: - 提醒事项待办（EventKit，系统自带零配置）

/// 读系统「提醒事项」的未完成项；点一下直接标记完成（写回系统，手机端同步消失）
final class RemindersStore: ObservableObject {
    /// 诊断入口：AppDelegate 侧读取当前待办状态用（App 内仅一个实例）
    static weak var latest: RemindersStore?

    init() { Self.latest = self }
    @Published var items: [EKReminder] = []
    @Published var denied = false        // 权限被拒 → 面板显示「去系统设置」提示条
    @Published var authorized = false    // 未授权 → 面板显示「点击授权」提示条
    @Published var completingIDs: Set<String> = []   // 正在播放"完成"动画的待办
    private let store = EKEventStore()

    func requestAndLoad() {
        if authorized { load(); return }
        // 已被拒过的不再反复弹（系统也会静默拒绝），交给提示条引导去设置
        if denied { return }
        Self.log("点击授权；当前 EKStatus=\(EKEventStore.authorizationStatus(for: .reminder).rawValue)")
        // 后台配件 App 不激活的话，macOS 会压掉 TCC 授权弹窗——必须先把自己激活。
        // 且激活是异步的：立刻请求会赶在「变前台」之前被判定为后台应用而静默拒绝，
        // 所以激活后等一小段时间再发起请求。
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.doRequest()
        }
    }

    /// 诊断日志：授权链路反复出问题，关键节点落文件便于排查
    static func log(_ text: String) {
        let line = "[\(Date().description)] \(text)\n"
        guard let data = line.data(using: .utf8) else { return }
        logQueue.async {
            if let fh = FileHandle(forWritingAtPath: "/tmp/appdeck.log") {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: "/tmp/appdeck.log"))
            }
        }
    }

    private func doRequest() {
        let finish: (Bool) -> Void = { [weak self] granted in
            DispatchQueue.main.async {
                Self.log("授权回调：granted=\(granted)，EKStatus=\(EKEventStore.authorizationStatus(for: .reminder).rawValue)")
                self?.authorized = granted
                self?.denied = !granted
                if granted { self?.load() }
            }
        }
        if #available(macOS 14.0, *) {
            Self.log("发起 requestFullAccessToReminders（激活状态 isActive=\(NSApp.isActive)）")
            store.requestFullAccessToReminders { granted, error in
                if let error { Self.log("授权错误：\(error)") }
                finish(granted)
            }
        } else {
            store.requestAccess(to: .reminder) { granted, _ in finish(granted) }
        }
    }

    /// 启动自恢复：系统里授权早已授予过的（之前点过一次），本次启动直接置授权态并加载，
    /// 不再显示「点击授权」提示条（提示条出现/消失会改变面板高度，能自动就自动）
    func restoreIfNeeded() {
        guard !authorized, !denied else { return }
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if #available(macOS 14.0, *) {
            if status == .fullAccess {
                authorized = true
                load()
            }
        } else if status == .authorized {
            authorized = true
            load()
        }
    }

    /// 打开系统设置 → 隐私 → 提醒事项（被拒后引导用户手动打开开关）
    func openPrivacySettings() {
        // macOS 13+ 新版系统设置的扩展锚点；旧的 com.apple.preference.privacy 在新系统只落到主页面
        if let url = URL(string: "x-apple.systempreferences:com.apple.Reminders-Privacy.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 取所有列表的未完成提醒，按到期时间排序（无到期放后面），最多 8 条
    func load() {
        guard authorized else { return }
        let predicate = store.predicateForReminders(in: nil)
        store.fetchReminders(matching: predicate) { [weak self] reminders in
            DispatchQueue.main.async {
                self?.items = (reminders ?? [])
                    .filter { !$0.isCompleted }
                    .sorted { ($0.dueDateComponents?.date ?? .distantFuture) < ($1.dueDateComponents?.date ?? .distantFuture) }
                    .prefix(8)
                    .map { $0 }
            }
        }
    }

    /// 面板内点击完成：圆圈打勾 + 音效 → 停留 → 整行淡出（EventKit 立即保存）
    func complete(_ reminder: EKReminder) {
        let key = reminder.calendarItemIdentifier
        guard !completingIDs.contains(key) else { return }   // 动画期间防重复点击
        Self.log("[待办] 点击完成「\(reminder.title)」")
        reminder.isCompleted = true
        let sound = NSSound(named: "Pop")                    // 系统自带短音，简洁不夸张
        sound?.volume = 0.65
        sound?.play()
        // EventKit 保存放后台：主线程同步写会卡住打勾动画的第一帧
        let ekStore = store
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try ekStore.save(reminder, commit: true)
                Self.log("[待办] EventKit 保存成功「\(reminder.title)」")
            } catch {
                // 保存失败不再静默：记日志 + 把条目放回列表（否则看着完成了、下次呼出又回来）
                Self.log("[待办] EventKit 保存失败：\(error)")
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.3)) {
                        if !self.items.contains(where: { $0.calendarItemIdentifier == key }) {
                            self.items.append(reminder)
                            self.items.sort { ($0.dueDateComponents?.date ?? .distantFuture) < ($1.dueDateComponents?.date ?? .distantFuture) }
                        }
                        self.completingIDs.remove(key)
                    }
                }
            }
        }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) {
            completingIDs.insert(key)
        }
        // 勾打完稍作停留，再整行淡出（合计约 0.75s，不拖沓）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.completingIDs.contains(key) else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                self.items.removeAll { $0.calendarItemIdentifier == key }
                self.completingIDs.remove(key)
            }
        }
    }
}

// MARK: - 顶部信息条（CPU / GPU / 内存 / 磁盘 / 风扇 / 天气）

/// 面板顶部的系统状态采集器。目的：把 iStat、天气这类菜单栏常驻项砍掉，
/// 腾出菜单栏空间——信息只在呼出面板时看，平时不占任何地方。
final class SystemStats: ObservableObject {
    @Published var cpuPercent: Int?      // nil = 尚未采到首个样本（CPU 占用要两次采样做差）
    @Published var gpuPercent: Int?
    @Published var ramText: String = "--"
    @Published var ramFraction: Double?     // 已用占比 0...1，驱动状态条进度条
    @Published var diskText: String = "--"
    @Published var diskFraction: Double?
    @Published var fanRPM: Int?          // macOS 26 对三方 app 关闭了 SMC 直读，读不到就隐藏该项
    @Published var weather: WeatherNow?  // 形如「上城区 ⛅️ 多云 28°」；nil = 尚未取到
    @Published var placeName: String = ""

    struct WeatherNow: Codable, Equatable {
        var emoji: String
        var cond: String   // 中文天气描述（「多云」「小雨」…）
        var tempC: Int
        var wind: Double?  // m/s；≥8 显示 💨
        var code: Int?     // WMO 天气码，驱动面板背景配色

        /// SF Symbol 名：门面用系统符号而不是 emoji，与 macOS 天气类应用同一套视觉
        func symbol(isNight: Bool) -> String {
            switch code ?? -1 {
            case 0, 1:            return isNight ? "moon.stars.fill" : "sun.max.fill"
            case 2:               return isNight ? "cloud.moon.fill" : "cloud.sun.fill"
            case 3:               return "cloud.fill"
            case 45, 48:          return "cloud.fog.fill"
            case 51...67, 80...82: return "cloud.rain.fill"
            case 71...77, 85, 86: return "cloud.snow.fill"
            case 95...99:         return "cloud.bolt.rain.fill"
            default:              return isNight ? "moon.stars.fill" : "sun.max.fill"
            }
        }
    }

    private var timer: Timer?
    private var lastBusy: UInt64 = 0
    private var lastTotal: UInt64 = 0
    private let weatherInterval: TimeInterval = 1800  // 天气 30 分钟一刷
    private var lastWeatherAt: TimeInterval = 0
    // SMC 连接懒建立；首次握手失败后不再重试（读不到风扇就永远隐藏该项）
    private var smcConn: io_connect_t = 0
    private var smcDead = false

    /// 采样串行队列：IOKit / SMC / statfs 全是同步系统调用，
    /// 放主线程会跟面板呼出动画、滚动抢同一批帧
    private let sampleQueue = DispatchQueue(label: "appdeck.stats", qos: .utility)

    func start() {
        guard timer == nil else { return }
        LocationGate.shared.request()   // 天气坐标：系统定位优先，IP 兜底
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        refreshWeather(force: false)
        sampleQueue.async { [weak self] in
            self?.refreshHardware()
        }
    }

    /// 值没变就不写 @Published：objectWillChange 是对象级的，
    /// 一次无意义的赋值会把订阅它的整棵视图树标记为脏
    private func publish<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<SystemStats, T>, _ value: T) {
        DispatchQueue.main.async {
            if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
        }
    }

    // MARK: 硬件

    private func refreshHardware() {
        // 地名由 LocationGate 异步反解后写缓存，这里每拍同步一次即可出现
        publish(\.placeName, UserDefaults.standard.string(forKey: "wxPlace") ?? "")
        refreshCPU()
        refreshGPU()
        refreshRAM()
        refreshDisk()
        refreshFan()
    }

    /// mach 层 CPU tick 采样，两次做差算占用率，无任何第三方依赖
    private func refreshCPU() {
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info()
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &size)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let busy = UInt64(info.cpu_ticks.0) + UInt64(info.cpu_ticks.1) + UInt64(info.cpu_ticks.3)
        let total = busy + UInt64(info.cpu_ticks.2)
        defer { lastBusy = busy; lastTotal = total }
        guard lastTotal > 0, total > lastTotal else { return }
        let dTotal = total - lastTotal
        guard dTotal > 0 else { return }
        publish(\.cpuPercent, Int((Double(busy - lastBusy) / Double(dTotal) * 100).rounded()))
    }

    /// GPU 利用率：IOGPU 注册表 PerformanceStatistics["Device Utilization %"]，无需权限
    private func refreshGPU() {
        var it = io_iterator_t(0)
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOGPU"), &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }
        var best = 0
        var entry: io_object_t = 0
        repeat {
            entry = IOIteratorNext(it)
            if entry != 0 {
                var props: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let d = props?.takeRetainedValue() as? [String: Any],
                   let ps = d["PerformanceStatistics"] as? [String: Any],
                   let v = ps["Device Utilization %"] as? Int {
                    best = max(best, v)
                }
                IOObjectRelease(entry)
            }
        } while entry != 0
        publish(\.gpuPercent, best)
    }

    private func refreshRAM() {
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        var vm = vm_statistics64()
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let ps = UInt64(vm_page_size)
        let total = ProcessInfo.processInfo.physicalMemory
        let used = (UInt64(vm.active_count) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * ps
        publish(\.ramText, "\(gigabytes(used))/\(gigabytes(total))")
        publish(\.ramFraction, total > 0 ? min(Double(used) / Double(total), 1) : nil)
    }

    private func refreshDisk() {
        let root = URL(fileURLWithPath: "/")
        guard let vals = try? root.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let total = vals.volumeTotalCapacity else { return }
        let free = vals.volumeAvailableCapacityForImportantUsage ?? 0
        let used = max(total - Int(free), 0)
        publish(\.diskText, "\(gigabytes(UInt64(used)))/\(gigabytes(UInt64(total)))")
        publish(\.diskFraction, total > 0 ? min(Double(used) / Double(total), 1) : nil)
    }

    /// 风扇转速：SMC 直读（FNum / F0Ac）。macOS 26 对三方 app 关闭了该通道，读不到就隐藏。
    private func refreshFan() {
        guard !smcDead else { return }
        if smcConn == 0 {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
            guard service != 0 else { smcDead = true; return }
            let kr = IOServiceOpen(service, mach_task_self_, 0, &smcConn)
            IOObjectRelease(service)
            guard kr == KERN_SUCCESS, smcConn != 0 else { smcDead = true; return }
        }
        guard let fnum = smcRead("FNum"), let fans = fnum.bytes.first, fans > 0 else { smcDead = true; return }
        guard let v = smcRead("F0Ac") else { smcDead = true; return }
        let rpm = Int(v.floatValue.rounded())
        publish(\.fanRPM, rpm > 0 ? rpm : nil)
    }

    // MARK: SMC 最小实现（80 字节手工缓冲，严格按 C ABI 布局）

    private struct SMCResult {
        var type: String
        var bytes: [UInt8]
        var floatValue: Float { Float(bitPattern: (UInt32(bytes.count > 3 ? bytes[0] : 0) << 24) | (UInt32(bytes.count > 3 ? bytes[1] : 0) << 16) | (UInt32(bytes.count > 3 ? bytes[2] : 0) << 8) | UInt32(bytes.count > 3 ? bytes[3] : 0)) }
    }

    /// C ABI 偏移：key 0 / dataSize 28 / dataType 32 / dataAttributes 36 / result 40 / status 41 / data8 42 / data32 44 / bytes 48
    private func smcCall(_ sel: UInt32, _ inBuf: [UInt8]) -> [UInt8]? {
        var inp = inBuf
        var out = [UInt8](repeating: 0, count: 80)
        var outSize = 80
        let kr = withUnsafeMutableBytes(of: &inp) { ip in
            withUnsafeMutableBytes(of: &out) { op in
                IOConnectCallStructMethod(smcConn, sel, ip.baseAddress, 80, op.baseAddress, &outSize)
            }
        }
        return kr == KERN_SUCCESS ? out : nil
    }

    private func smcRead(_ key: String) -> SMCResult? {
        let b = Array(key.utf8)
        guard b.count == 4 else { return nil }
        var inp = [UInt8](repeating: 0, count: 80)
        inp[0] = b[0]; inp[1] = b[1]; inp[2] = b[2]; inp[3] = b[3]
        guard let out = smcCall(9, inp) else { return nil }   // kSMCGetKeyInfo
        let dataSize = Int(out[28]) | (Int(out[29]) << 8) | (Int(out[30]) << 16) | (Int(out[31]) << 24)
        guard dataSize > 0, dataSize <= 32 else { return nil }
        inp[28] = out[28]; inp[29] = out[29]; inp[30] = out[30]; inp[31] = out[31]
        guard let out2 = smcCall(5, inp) else { return nil }  // kSMCReadKey
        let typeName = String(bytes: [out[35], out[34], out[33], out[32]], encoding: .ascii) ?? "?"
        return SMCResult(type: typeName, bytes: Array(out2[48..<48+dataSize]))
    }

    private func gigabytes(_ bytes: UInt64) -> String {
        let g = Double(bytes) / 1024 / 1024 / 1024
        return g >= 10 ? String(format: "%.0fG", g) : String(format: "%.1fG", g)
    }

    // MARK: 天气：Open-Meteo（免 key）+ 系统定位坐标；无坐标时 IP 兜底 wttr.in

    /// WMO 天气码 → (emoji, 中文描述)
    private static func wmo(_ code: Int) -> (String, String) {
        switch code {
        case 0:       return ("☀️", "晴")
        case 1:       return ("🌤️", "大部晴")
        case 2:       return ("⛅️", "多云")
        case 3:       return ("☁️", "阴")
        case 45, 48:  return ("🌫️", "雾")
        case 51...57: return ("🌦️", "毛毛雨")
        case 61...67: return ("🌧️", "雨")
        case 66, 67:  return ("🌧️", "冻雨")
        case 71...77: return ("❄️", "雪")
        case 80...82: return ("🌦️", "阵雨")
        case 85, 86:  return ("🌨️", "阵雪")
        case 95...99: return ("⛈️", "雷雨")
        default:      return ("🌡️", "--")
        }
    }

    /// 解析 Open-Meteo 响应 → (emoji, 描述, 温度, 风速, 天气码, daily 字典)
    /// 失败返回 nil（上层据此走直连重试/缓存兜底）
    static func parseOpenMeteo(_ data: Data) -> (String, String, Int, Double?, Int, [String: Any]?)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cur = obj["current"] as? [String: Any],
              let temp = cur["temperature_2m"] as? Double,
              let code = cur["weather_code"] as? Int else { return nil }
        let wind = cur["wind_speed_10m"] as? Double
        let (emoji, cond) = wmo(code)
        return (emoji, cond, Int(temp.rounded()), wind, code, obj["daily"] as? [String: Any])
    }

    private func publishWeather(_ emoji: String, _ cond: String, _ tempC: Int, wind: Double? = nil, code: Int? = nil) {
        let place = UserDefaults.standard.string(forKey: "wxPlace") ?? ""
        if placeName != place { placeName = place }
        let w = WeatherNow(emoji: emoji, cond: cond, tempC: tempC, wind: wind, code: code)
        if weather != w { weather = w }
        if let data = try? JSONEncoder().encode(w) {
            UserDefaults.standard.set(data, forKey: "weatherCacheV2")
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "weatherCacheV2Time")
        }
        // 地名缺失 → 免费逆地理编码兜底（CLGeocoder 可能静默失败），5 分钟节流
        let d = UserDefaults.standard
        if d.string(forKey: "wxPlace")?.isEmpty != false,
           let lat = d.object(forKey: "wxLat") as? Double,
           let lon = d.object(forKey: "wxLon") as? Double,
           Date().timeIntervalSince1970 - d.double(forKey: "wxPlaceAttempt") > 300 {
            d.set(Date().timeIntervalSince1970, forKey: "wxPlaceAttempt")
            let geocodeURL = "https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=\(lat)&longitude=\(lon)&localityLanguage=zh"
            if let url = URL(string: geocodeURL) {
                URLSession.shared.dataTask(with: URLRequest(url: url)) { data, _, _ in
                    guard let data,
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                    // city 是简体（如「杭州市」）；locality 会返回繁体，弃用
                    let name = (obj["city"] as? String) ?? ""
                    guard !name.isEmpty else { return }
                    DispatchQueue.main.async {
                        UserDefaults.standard.set(name, forKey: "wxPlace")
                        if self.placeName != name { self.placeName = name }
                    }
                }.resume()
            }
        }
    }

    /// 诊断：APPDECK_FAKE_WX=<WMO 天气码> 强制指定天气（配 APPDECK_FAKE_NIGHT=1 强制夜间），
    /// 用来把各类天空各渲染一遍出效果图，不走网络也不写缓存
    private func applyFakeWeather() -> Bool {
        guard let raw = ProcessInfo.processInfo.environment["APPDECK_FAKE_WX"],
              let code = Int(raw) else { return false }
        let (emoji, cond) = Self.wmo(code)
        placeName = "滨江区"
        weather = WeatherNow(emoji: emoji, cond: cond, tempC: 11, wind: nil, code: code)
        return true
    }

    private func refreshWeather(force: Bool) {
        if applyFakeWeather() { return }
        let now = Date().timeIntervalSince1970
        guard force || now - lastWeatherAt >= weatherInterval else { return }
        lastWeatherAt = now
        // 启动瞬间先用缓存顶上，避免空白
        if weather == nil,
           let data = UserDefaults.standard.data(forKey: "weatherCacheV2"),
           let cached = try? JSONDecoder().decode(WeatherNow.self, from: data),
           Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "weatherCacheV2Time") < weatherInterval * 8 {
            weather = cached
        }

        let d = UserDefaults.standard
        if let lat = d.object(forKey: "wxLat") as? Double,
           let lon = d.object(forKey: "wxLon") as? Double {
            // 有系统定位坐标 → Open-Meteo 精确查询（与系统天气 App 同源级别）
            let s = "https://api.open-meteo.com/v1/forecast?latitude=\(String(format: "%.3f", lat))&longitude=\(String(format: "%.3f", lon))&current=temperature_2m,weather_code,wind_speed_10m&daily=sunrise,sunset&timezone=auto&forecast_days=1"
            guard let url = URL(string: s) else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 5

            // 请求失败后的兜底：先把过期缓存顶上（旧天气好过没天气），再落日志
            // （RemindersStore.log 是共用的 /tmp/appdeck.log 诊断通道）
            func staleFallback(_ reason: String) {
                RemindersStore.log("[天气] \(reason)")
                if weather == nil,
                   let data = UserDefaults.standard.data(forKey: "weatherCacheV2"),
                   let cached = try? JSONDecoder().decode(WeatherNow.self, from: data) {
                    DispatchQueue.main.async { self.weather = cached }
                }
            }

            // URLSession 默认走系统代理（Clash 等会把部分域名路由到死节点，
            // 表现为 curl 直连正常、App 内请求一直失败）：
            // 第一遍正常请求，失败后绕过系统代理直连重试一次
            func attempt(_ direct: Bool) {
                let session: URLSession
                if direct {
                    let cfg = URLSessionConfiguration.default
                    cfg.connectionProxyDictionary = [:]   // 绕过系统代理，直连
                    session = URLSession(configuration: cfg)
                } else {
                    session = URLSession.shared
                }
                session.dataTask(with: req) { [weak self] data, _, _ in
                    let parsed = data.flatMap { Self.parseOpenMeteo($0) }
                    if let (emoji, cond, temp, wind, code, daily) = parsed {
                        if let daily {
                            let times = [("wxSunrise", "sunrise"), ("wxSunset", "sunset")]
                            for (key, field) in times {
                                if let arr = daily[field] as? [String], let iso = arr.first,
                                   let tRange = iso.range(of: "T") {
                                    let hm = String(iso[tRange.upperBound...]).prefix(5)
                                    let parts = hm.split(separator: ":").compactMap { Int($0) }
                                    if parts.count == 2 {
                                        DispatchQueue.main.async {
                                            UserDefaults.standard.set(parts[0] * 60 + parts[1], forKey: key)
                                        }
                                    }
                                }
                            }
                        }
                        DispatchQueue.main.async {
                            self?.publishWeather(emoji, cond, temp, wind: wind, code: code)
                        }
                    } else if !direct {
                        staleFallback("天气请求失败（可能被系统代理劫持），改直连重试")
                        attempt(true)
                    } else {
                        staleFallback("天气直连也失败，先用缓存顶上")
                    }
                }.resume()
            }
            attempt(false)
        } else {
            // 没坐标：继续催定位（授权弹窗只弹一次），同时 IP 兜底 wttr.in
            LocationGate.shared.retryIfNeeded()
            var req = URLRequest(url: URL(string: "https://wttr.in/?format=%25c+%25t&m")!)
            req.timeoutInterval = 5
            req.setValue("curl/8.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                guard let self, let data,
                      let s = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      s.contains("°") else { return }
                let parts = s.split(separator: " ").map(String.init)
                let emoji = parts.first ?? "🌡️"
                let temp = parts.last.flatMap { Int($0.replacingOccurrences(of: "+", with: "").replacingOccurrences(of: "°C", with: "")) } ?? 0
                DispatchQueue.main.async {
                    self.publishWeather(emoji, "", temp)
                }
            }.resume()
        }
    }
}

// MARK: - 常用应用（手动置顶）

/// 面板顶部的一行状态条：CPU · GPU · 内存 · 磁盘 ·（风扇）· 天气
/// 每项占固定宽度：数值从 1 位数变 2 位数时不会把右边的内容左右推动（防抖）
// MARK: - 倒计时（中国节日 + 自定义生日/纪念日）

/// 中国节日与自定义纪念日的倒计时计算。
/// 农历节日用 Foundation 自带中国历逐日扫描求解（一次扫描建全表、按天缓存），
/// 清明用世纪公式（21 世纪 C=4.81），除夕 = 下个春节前一天，无任何第三方依赖。
enum CountdownService {
    struct Event {
        let emoji: String
        let name: String
        let days: Int          // 距今天数（0 = 今天）
        /// 状态条文案部件：前缀（今天/距离）+ 名称（强调色）+ 还剩 + 天数（强调色）
        var stripPrefix: String { days == 0 ? "今天" : "距离" }
        var stripTail: String { "\(days)天" }
        /// 菜单里的完整文案
        var menuText: String {
            days == 0 ? "\(emoji) 今天是\(name)" : "\(emoji) 距离\(name)还剩\(days)天"
        }
    }

    struct Festival {
        let name: String
        let emoji: String
        let kind: Kind
        enum Kind { case solar(m: Int, d: Int); case lunar(m: Int, d: Int); case qingming; case chuxi }
    }

    static let festivals: [Festival] = [
        .init(name: "元旦", emoji: "🎉", kind: .solar(m: 1, d: 1)),
        .init(name: "春节", emoji: "🧨", kind: .lunar(m: 1, d: 1)),
        .init(name: "元宵节", emoji: "🏮", kind: .lunar(m: 1, d: 15)),
        .init(name: "清明节", emoji: "🌿", kind: .qingming),
        .init(name: "劳动节", emoji: "🛠️", kind: .solar(m: 5, d: 1)),
        .init(name: "端午节", emoji: "🐉", kind: .lunar(m: 5, d: 5)),
        .init(name: "儿童节", emoji: "🎈", kind: .solar(m: 6, d: 1)),
        .init(name: "七夕", emoji: "💞", kind: .lunar(m: 7, d: 7)),
        .init(name: "中秋节", emoji: "🥮", kind: .lunar(m: 8, d: 15)),
        .init(name: "重阳节", emoji: "⛰️", kind: .lunar(m: 9, d: 9)),
        .init(name: "国庆节", emoji: "🇨🇳", kind: .solar(m: 10, d: 1)),
        .init(name: "腊八节", emoji: "🥣", kind: .lunar(m: 12, d: 8)),
        .init(name: "除夕", emoji: "🎊", kind: .chuxi),
    ]

    // MARK: 自定义生日 / 纪念日（齿轮菜单添加，UserDefaults 持久化）

    struct Custom: Codable, Identifiable, Equatable {
        var id = UUID()
        var name: String
        var month: Int
        var day: Int
        var isLunar: Bool
    }

    static var customs: [Custom] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "customCountdowns"),
                  let list = try? JSONDecoder().decode([Custom].self, from: data) else { return [] }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "customCountdowns")
            }
            nearestCache = nil
        }
    }

    static func customEmoji(_ name: String) -> String {
        if name.contains("生日") { return "🎂" }
        if name.contains("纪念") || name.contains("结婚") { return "💕" }
        return "📅"
    }

    /// 解析用户输入的日期："8/15"（公历）、"农历8/15"（农历）
    static func parseDateInput(_ text: String) -> (month: Int, day: Int, isLunar: Bool)? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var lunar = false
        if t.hasPrefix("农历") {
            lunar = true
            t = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        let parts = t.split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." || $0 == "月" || $0 == "日" || $0 == "号" })
            .compactMap { Int($0) }
        guard parts.count == 2, let m = parts.first, let d = parts.last else { return nil }
        if lunar {
            guard (1...12).contains(m), (1...30).contains(d) else { return nil }
        } else {
            guard (1...12).contains(m), (1...31).contains(d) else { return nil }
        }
        return (m, d, lunar)
    }

    // MARK: 计算

    private static func daysUntil(_ date: Date, now: Date) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day],
                                  from: cal.startOfDay(for: now),
                                  to: cal.startOfDay(for: date)).day ?? 0
    }

    private static func nextSolar(m: Int, d: Int, now: Date) -> Date? {
        let cal = Calendar.current
        let year = cal.component(.year, from: now)
        for y in year...(year + 1) {
            if let date = cal.date(from: DateComponents(year: y, month: m, day: d)),
               cal.startOfDay(for: date) >= cal.startOfDay(for: now) {
                return date
            }
        }
        return nil
    }

    /// 清明：21 世纪通用公式——4月的日 = int(尾数y×0.2422 + 4.81) − int(尾数y/4)
    private static func qingmingDate(year: Int) -> Date? {
        let y = year % 100
        let day = Int(0.2422 * Double(y) + 4.81) - Int(Double(y) / 4.0)
        return Calendar.current.date(from: DateComponents(year: year, month: 4, day: day))
    }

    /// （农历月×100 + 日）→ 未来 450 天内最近的出现日期（跳过闰月，按天缓存）
    private static var lunarCache: (day: Date, table: [Int: Date])?
    private static func lunarTable(now: Date) -> [Int: Date] {
        let today = Calendar.current.startOfDay(for: now)
        if let c = lunarCache, c.day == today { return c.table }
        var chinese = Calendar(identifier: .chinese)
        chinese.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        var lookup: [Int: Date] = [:]
        var date = today
        for _ in 0..<450 {
            let comps = chinese.dateComponents([.month, .day], from: date)
            if comps.isLeapMonth != true, let m = comps.month, let d = comps.day {
                let key = m * 100 + d
                if lookup[key] == nil { lookup[key] = date }
            }
            guard let next = Calendar.current.date(byAdding: .day, value: 1, to: date) else { break }
            date = next
        }
        lunarCache = (today, lookup)
        return lookup
    }

    /// 全部倒计时事件（节日 + 自定义），按最近优先排序
    static func events(now: Date = Date()) -> [Event] {
        var out: [Event] = []
        let cal = Calendar.current
        let table = lunarTable(now: now)
        for f in festivals {
            let date: Date?
            switch f.kind {
            case .solar(let m, let d):
                date = nextSolar(m: m, d: d, now: now)
            case .lunar(let m, let d):
                date = table[m * 100 + d]
            case .qingming:
                let year = cal.component(.year, from: now)
                if let this = qingmingDate(year: year),
                   cal.startOfDay(for: this) >= cal.startOfDay(for: now) {
                    date = this
                } else {
                    date = qingmingDate(year: year + 1)
                }
            case .chuxi:
                date = table[101].map { cal.date(byAdding: .day, value: -1, to: $0) } ?? nil
            }
            guard let date else { continue }
            out.append(Event(emoji: f.emoji, name: f.name, days: daysUntil(date, now: now)))
        }
        for c in customs {
            let date = c.isLunar ? table[c.month * 100 + c.day] : nextSolar(m: c.month, d: c.day, now: now)
            guard let date else { continue }
            out.append(Event(emoji: customEmoji(c.name), name: c.name, days: daysUntil(date, now: now)))
        }
        return out.sorted { $0.days < $1.days }
    }

    /// 最近的一个（状态条展示用）
    /// 状态条跟着 SystemStats 每 3 秒重算一次，而算一次要解 UserDefaults JSON +
    /// 排 13 个节日；结果按天缓存，用户改自定义纪念日时清空
    private static var nearestCache: (day: Date, event: Event?)?

    static func nearest(now: Date = Date()) -> Event? {
        let today = Calendar.current.startOfDay(for: now)
        if let c = nearestCache, c.day == today { return c.event }
        let event = events(now: now).first
        nearestCache = (today, event)
        return event
    }
}


struct StatusStripView: View {
    @ObservedObject var stats: SystemStats
    let theme: FontTheme

    private var dot: some View {
        Text("·")
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 6)
    }

    /// 细进度条：占比超 80% 转暖色，不看数字也知道快满了
    private func bar(_ fraction: Double?) -> some View {
        let f = min(max(fraction ?? 0, 0), 1)
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.13))
            Capsule()
                .fill(f >= 0.8 ? Color.orange.opacity(0.85) : Color.primary.opacity(0.45))
                .frame(width: 22 * f)
        }
        .frame(width: 22, height: 2)
    }

    private func metric(_ label: String, _ value: String, _ fraction: Double?) -> some View {
        HStack(spacing: 4) {
            Text(label)
            bar(fraction)
            Text(value).monospacedDigit()
        }
    }

    /// 系统状态条：指标靠左、倒计时靠右。空间不够时倒计时先降级成短文案，再不够整条让位，
    /// 指标自己（尤其「磁盘 377G/460G」）不被截断
    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                metric("CPU", stats.cpuPercent.map { "\($0)%" } ?? "--",
                       stats.cpuPercent.map { Double($0) / 100 })
                dot
                metric("GPU", stats.gpuPercent.map { "\($0)%" } ?? "--",
                       stats.gpuPercent.map { Double($0) / 100 })
                dot
                metric("内存", stats.ramText, stats.ramFraction)
                dot
                metric("磁盘", stats.diskText, stats.diskFraction)
                if let rpm = stats.fanRPM {
                    dot
                    Text("风扇 \(rpm)").monospacedDigit()
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 6)

            if let ev = CountdownService.nearest() {
                ViewThatFits(in: .horizontal) {
                    Text(ev.stripPrefix + ev.name + (ev.days > 0 ? "还剩" + ev.stripTail : ""))
                    Text(ev.days > 0 ? ev.name + " " + ev.stripTail : "今天" + ev.name)
                    EmptyView()
                }
            }
        }
        .font(theme.font(10.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// 网格高度诊断（APPDECK_DEBUG_GRID=1 时启用，落 /tmp/appdeck-grid.log）
enum GridDebug {
    static var enabled: Bool { ProcessInfo.processInfo.environment["APPDECK_DEBUG_GRID"] == "1" }
    static func log(_ text: String) {
        guard enabled else { return }
        let line = "[\(Date().description)] \(text)\n"
        DispatchQueue.global(qos: .utility).async {
            if let fh = FileHandle(forWritingAtPath: "/tmp/appdeck-grid.log") {
                fh.seekToEndOfFile()
                fh.write(line.data(using: .utf8)!)
                try? fh.close()
            } else {
                try? line.data(using: .utf8)?.write(to: URL(fileURLWithPath: "/tmp/appdeck-grid.log"))
            }
        }
    }
}

        // 组内应用的托盘：macOS 标准卡片——quaternary 填充 + 10pt 圆角，不自绘描边。
        // 不加水平内衬：卡片与栅格同宽（598），图标列与上方两块逐列对齐；
        // 栅格单元自身左右各有 10pt 余量，卡片边缘不会贴着图标
private struct TraySurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary)
            )
    }
}

/// 两端渐隐的发丝线：横（区块分隔）竖（目录轨）
private struct FadeHairline: View {
    var vertical = false
    var strength = 0.18
    var body: some View {
        Rectangle()
            .fill(LinearGradient(colors: [.clear, Color.primary.opacity(strength), .clear],
                                 startPoint: vertical ? .top : .leading,
                                 endPoint: vertical ? .bottom : .trailing))
            .frame(width: vertical ? 0.5 : nil, height: vertical ? nil : 0.5)
    }
}

/// 系统原生搜索框：外观、放大镜、清除按钮、焦点环全部由 AppKit 提供
struct NativeSearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    @Binding var wantsFocus: Bool
    /// 焦点进出回调：外层据此切换自绘描边（系统焦点环已关）
    var onFocusChange: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.controlSize = .large
        // 系统焦点环是强调色（暗色天空上最亮的一条线，还比内容宽一圈），关掉自己画
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.fieldChanged(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        // 只在还没进入编辑态时抢焦点，否则每次重算都会把焦点从用户点的地方拽回来
        guard wantsFocus, field.currentEditor() == nil else { return }
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        private var parent: NativeSearchField
        init(_ parent: NativeSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        /// 点清除按钮走 target/action，不走 controlTextDidChange
        @objc func fieldChanged(_ sender: NSSearchField) {
            parent.text = sender.stringValue
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            parent.wantsFocus = true
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            parent.wantsFocus = false
            parent.onFocusChange(false)
        }
    }
}

/// 门面上的地名 + 天气：单独成视图。SystemStats 每 3 秒变一次，
/// 若在 LauncherView.body 里直接读它的属性，整棵主视图会跟着每 3 秒重算一遍
struct MastheadWeather: View {
    @ObservedObject var stats: SystemStats
    let isNight: Bool
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if !stats.placeName.isEmpty {
                Text("·").foregroundStyle(.tertiary)
            }

            Button(action: onOpen) {
                HStack(spacing: 6) {
                    if !stats.placeName.isEmpty {
                        Text(stats.placeName).foregroundStyle(.secondary)
                    }
                    if let w = stats.weather {
                        WeatherGlyph(code: w.code,
                                     isNight: isNight,
                                     fallbackSymbol: w.symbol(isNight: isNight),
                                     size: 22)
                        Text("\(w.tempC)°").monospacedDigit()
                        if !w.cond.isEmpty { Text(w.cond).foregroundStyle(.secondary) }
                    } else {
                        Text("--").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("打开天气")
            .pointerOnHover()
        }
    }
}

/// 天空背景：同样单独成视图，天气码变化不牵连主视图
struct SkyBackdrop: View {
    @ObservedObject var stats: SystemStats
    let isNight: Bool
    let animating: Bool
    let since: TimeInterval

    var body: some View {
        WeatherBackdrop(code: stats.weather?.code, isNight: isNight,
                        animating: animating, since: since)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

struct LauncherView: View {
    /// 每分钟时钟（驱动天空配色/昼夜动画切换随真实时间走）。
    /// 关键：必须做成静态单例——此前在 body 里内联 Timer.publish，
    /// 而 SystemStats 每 3 秒刷新会触发 body 重算，SwiftUI 每次重算都
    /// 取消旧订阅改订新建的定时器，60 秒永远走不满 → 时钟卡死在启动时刻
    /// （表现为：早上启动的 AppDeck，晚上 10 点天空/动画仍是白天太阳）。
    private static let clockTicker = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    @StateObject private var store = Store()
    @StateObject private var scanner = AppScanner()
    @StateObject private var theme = FontTheme()
    @StateObject private var stats = SystemStats()
    @StateObject private var reminders = RemindersStore()

    @State private var query = ""
    @State private var selectedGroupID: UUID?
    @State private var hotKeyCombo: HotKeyCombo? = HotKeyManager.shared.current
    @AppStorage("panelMode") private var panelMode: String = PanelMode.sideAvoid.rawValue
    @AppStorage("panelDisplay") private var panelDisplay = ""
    @State private var toast: String?
    @State private var iconPickerGroupID: UUID?
    @State private var draggingGroupID: UUID?
    @State private var draggingPin: Int?
    @AppStorage("showReminders") private var showReminders = true
    /// 点击打开的应用是否汇聚到面板所在屏（设置 → 通用）
    @AppStorage("launchToPanelScreen") private var launchToPanelScreen = true
    /// 每分钟跳动的时钟：驱动动态天空背景随时间换色
    @State private var clock = Date()
    /// 顶部信息条开关
    @AppStorage("showStatusStrip") private var showStrip = true
    /// 面板不透明度滑轨（设置里手动调节，实时生效）
    @AppStorage("glassOpacity") private var glassOpacity: Double = 0.35
    @State private var searchFocused = false

    // 应用区：固定两行一页的分页网格（手机桌面同款页点语言）。
    // 托盘高度恒定——不随分组/搜索内容变化，从根上消灭高度桥反馈环
    @State private var currentPage = 0

    private let appsPerPage = 16          // 8 列 × 2 行
    /// 单页视口高度：固定两行。悬停即切换分组的设计下，托盘高度必须恒定——
    /// 否则鼠标扫过单行/多行组时面板底边上下浮动（自适应方案实测被否）。
    /// 高度含最大字体档（1.3 倍）余量
    private let pageViewportHeight: CGFloat = 166
    /// 分页器身份：切分组/改搜索词时重建滚动视图（回到第一页）
    private var pagerIdentity: String { "\(selectedGroupID?.uuidString ?? "")|\(query)" }

    /// 应用按 16 个一页切分
    private var pages: [[AppEntry]] {
        stride(from: 0, to: visibleApps.count, by: appsPerPage).map {
            Array(visibleApps[$0..<min($0 + appsPerPage, visibleApps.count)])
        }
    }

    // 8 列固定 66pt + 10 间距：常用行 / 分组行 / 应用托盘三块区域共用同一节奏
    private let columns = Array(repeating: GridItem(.fixed(66), spacing: 10), count: 8)
    /// 栅格版心宽度：8×66 + 7×10 = 598
    private let gridWidth: CGFloat = 598

    private var isSearching: Bool { !query.isEmpty }

    /// 夜间判定：跟天空配色同一套日出日落（日出前 40 分钟 / 日落后 30 分钟算夜）
    private var isNightNow: Bool {
        if Self.fakeNight { return true }
        let cal = Calendar.current
        let dc = cal.dateComponents([.hour, .minute], from: clock)
        let nowMin = (dc.hour ?? 12) * 60 + (dc.minute ?? 0)
        let sun = SkyPalette.sunTimes()
        return nowMin < sun.sunrise - 40 || nowMin > sun.sunset + 30
    }

    /// 环境变量查一次就够：processInfo.environment 每次访问都会重建整张字典
    private static let fakeNight = ProcessInfo.processInfo.environment["APPDECK_FAKE_NIGHT"] == "1"

    /// 打开系统自带应用（日历 / 天气）：点完就收起面板，和点图标启动应用同款反馈
    private func openSystemApp(_ bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            showToast("没找到这个系统应用")
            return
        }
        NotificationCenter.default.post(name: Notification.Name("AppDeckHidePanel"), object: nil)
        NSWorkspace.shared.open(url)
    }

    /// 顶部常用行：手动置顶的应用 + 文件夹（按置顶顺序混排）
    private var pinnedItemsView: [(item: PinnedItem, entry: AppEntry?)] {
        store.pinnedItems.map { item in
            (item, item.kind == "app" ? scanner.byPath[item.path] : nil)
        }
    }

    /// 正在运行的应用路径集合（用于常用行墨点 + 点击切换）。
    /// 缓存成状态：SystemStats 每 3 秒刷新会触发整个 body 重算，
    /// 若写成计算属性就是每 3 秒全量遍历一次 runningApplications
    /// 面板收起时停掉天空动画（TimelineView 每帧重绘，隐藏时白烧电）
    @State private var skyAnimating = false
    /// 面板本次呼出的时刻：雷暴天拿它对齐「一打开就劈一道」
    @State private var skySince: TimeInterval = 0
    @State private var runningPaths: Set<String> = []
    private func refreshRunningPaths() {
        runningPaths = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
    }

    /// 常用行点击入口：与图标区走同一条 launch 链路。
    /// 此前这里对已运行应用用裸 activate——v58/v59 实测会被 macOS 14+ 协作式激活
    /// 静默拒绝（AppDeck 是 accessory 应用），表现为「点了没反应」；
    /// launch() 的 reopen + AX 直提兜底对已运行应用同样生效，故统一收敛到这里。
    private func activateOrLaunch(_ entry: AppEntry) {
        launch(entry)
    }

    /// 拖拽排序的安全网：performDrop 只在正常落点复位 draggingPin，
    /// 拖拽被取消（松手在目标外/Esc）时没人复位 → 瓷贴永远停留在 30% 透明度（「变淡」假象）。
    /// 挂全局+本地 mouse-up 监听，松手即强制复位。
    @State private var dragEndWatchers: [Any] = []
    private func watchDragEnd() {
        guard dragEndWatchers.isEmpty else { return }
        let end: (NSEvent) -> Void = { _ in
            draggingPin = nil
            for w in dragEndWatchers { NSEvent.removeMonitor(w) }
            dragEndWatchers = []
        }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp], handler: end) {
            dragEndWatchers.append(g)
        }
        let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp]) { ev in
            end(ev)
            return ev
        }
        if let l { dragEndWatchers.append(l) }
    }

    /// 只显示分组内容；搜索时显示全部应用（拖到分组上归类）
    private var visibleApps: [AppEntry] {
        let base = scanner.apps.filter { !store.hiddenApps.contains($0.path) }
        if isSearching { return base.filter { $0.matches(query) } }
        guard let gid = selectedGroupID,
              let g = store.groups.first(where: { $0.id == gid }) else { return [] }
        let inGroup = Set(g.appPaths)
        return base.filter { inGroup.contains($0.path) }
    }

    private func inSelectedGroup(_ entry: AppEntry) -> Bool {
        guard let gid = selectedGroupID,
              let g = store.groups.first(where: { $0.id == gid }) else { return false }
        return g.appPaths.contains(entry.path)
    }

    private func showToast(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if toast == text { toast = nil }
        }
    }

    /// 拖拽投放到常用行的统一入口：置顶 + 气泡 + 自动清空搜索（与加分组同一手感）
    private func pinFromDrop(_ path: String) {
        guard !store.pinnedItems.contains(where: { $0.kind == "app" && $0.path == path }) else { return }
        store.pin(appPath: path)
        showToast("已置顶到常用行")
        query = ""
    }

    /// Finder 文件夹拖入 → 添加文件夹快捷入口
    private func addFolderFromDrop(_ path: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return }
        guard !store.pinnedItems.contains(where: { $0.kind == "folder" && $0.path == path }) else { return }
        store.addFolderPin(path: path)
        showToast("已添加文件夹入口")
    }

    /// 设置菜单入口：两步添加生日 / 纪念日（名称 + 日期，支持农历）
    private func addCountdown() {
        guard let name = inputAlert(title: "纪念日名称",
                                    message: "例如：老婆生日、妈妈生日、结婚纪念日",
                                    defaultValue: "")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
        guard let dateText = inputAlert(title: "日期（每年循环）",
                                        message: "公历填 8/15；农历生日填 农历8/15",
                                        defaultValue: "")?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        guard let (m, d, lunar) = CountdownService.parseDateInput(dateText) else {
            showToast("日期没看懂：应为 8/15 或 农历8/15")
            return
        }
        var customs = CountdownService.customs
        customs.append(.init(name: name, month: m, day: d, isLunar: lunar))
        CountdownService.customs = customs
        showToast("已添加「\(name)」，状态条会显示最近的倒计时")
    }

    /// 设置菜单入口：选择文件夹添加到常用行
    private func addFolderEntry() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.message = "选择要加到常用行的文件夹"
        if panel.runModal() == .OK, let url = panel.url {
            addFolderFromDrop(url.path)
        }
    }

    /// 常用行里的 App 瓷贴（图标 + 名字，运行中带墨点，点击切换/启动，可拖拽排序）
    private func appTile(entry: AppEntry, index: Int) -> some View {
        VStack(spacing: 3) {
            Image(nsImage: entry.icon)
                .resizable()
                .frame(width: 46, height: 46)
            Text(store.displayName(for: entry))
                .font(theme.font(11))
                .lineLimit(1)
                // 先微缩再截断：略长的名字整体微缩到放得下，只有真放不下才截断
                .minimumScaleFactor(0.8)
                .truncationMode(.middle)
                .foregroundStyle(.primary)
                // 定宽 60：三个区域的标签同宽，缩放与截断的时机完全一致
                .frame(width: 60)
                .multilineTextAlignment(.center)
            // 运行中标记：名字下的墨点
            Circle()
                .fill(Color.primary.opacity(runningPaths.contains(entry.path) ? 0.65 : 0))
                .frame(width: 3.5, height: 3.5)
        }
        .frame(width: 66)
        .padding(.vertical, 4)
        .modifier(TileHoverEffect())
        .opacity(draggingPin == index ? 0.3 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            activateOrLaunch(entry)
        }
        .help(entry.name)
        .onDrag {
            draggingPin = index
            return NSItemProvider(object: "pin:\(index)" as NSString)
        } preview: {
            Image(nsImage: entry.icon).resizable().frame(width: 46, height: 46)
        }
        .onDrop(of: [.text, .fileURL], delegate: PinDropDelegate(
            index: index,
            draggingPin: $draggingPin,
            store: store,
            onAddApp: pinFromDrop,
            onAddFolder: addFolderFromDrop
        ))
        .contextMenu {
            Button("从常用行移除") { store.togglePin(appPath: entry.path) }
        }
    }

    /// 常用行里的文件夹瓷贴（彩色文件夹图标 + 名字，点击 Finder 打开）
    private func folderTile(item: PinnedItem, index: Int) -> some View {
        VStack(spacing: 3) {
            // 用该文件夹在 Finder 里的真实图标：用户在 Finder 里改过颜色/图标，这里跟着变
            Image(nsImage: folderIcon(for: item.path))
                .resizable()
                .frame(width: 46, height: 46)
            Text(item.name ?? ((item.path as NSString).lastPathComponent))
                .font(theme.font(11))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.middle)
                .foregroundStyle(.primary)
                .frame(width: 60)
                .multilineTextAlignment(.center)
            // 与应用瓷贴同构的占位点：保证两行瓷贴高度一致
            Circle().fill(Color.clear).frame(width: 3.5, height: 3.5)
        }
        .frame(width: 66)
        .padding(.vertical, 4)
        .modifier(TileHoverEffect())
        .opacity(draggingPin == index ? 0.3 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            openFolderOnPanelScreen(item.path)
        }
        .help(item.path)
        .onDrag {
            draggingPin = index
            return NSItemProvider(object: "pin:\(index)" as NSString)
        } preview: {
            Image(nsImage: folderIcon(for: item.path))
                .resizable().frame(width: 46, height: 46)
        }
        .onDrop(of: [.text, .fileURL], delegate: PinDropDelegate(
            index: index,
            draggingPin: $draggingPin,
            store: store,
            onAddApp: pinFromDrop,
            onAddFolder: addFolderFromDrop
        ))
        .contextMenu {
            Button("在 Finder 中打开") { openFolderOnPanelScreen(item.path) }
            Divider()
            Button("重命名") {
                let v = inputAlert(title: "重命名文件夹入口",
                                   message: "显示在文件夹图标下方",
                                   defaultValue: item.name ?? ((item.path as NSString).lastPathComponent))
                if let v, !v.isEmpty { store.renamePinned(id: item.id, to: v) }
            }
            Divider()
            Button("移除入口", role: .destructive) { store.removePinned(id: item.id) }
        }
    }

    /// 待办到期时间短文案：今天/明天只显时刻，其他显「M/d HH:mm」
    private func dueText(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "今天 " + Self.timeFormatter.string(from: date)
        }
        if cal.isDateInTomorrow(date) {
            return "明天 " + Self.timeFormatter.string(from: date)
        }
        return Self.dayTimeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    /// 组内应用，用于分组瓷贴的缩略图
    private func miniApps(for group: AppGroup) -> [AppEntry] {
        Array(group.appPaths.compactMap { scanner.byPath[$0] }.prefix(4))
    }

    /// 搜索栏：直接用系统 NSSearchField——放大镜、清除按钮、焦点环全是系统原样，
    /// 比任何自绘胶囊都更像 macOS
    @State private var searchActive = false

    private var searchBar: some View {
        NativeSearchField(text: $query,
                          placeholder: "搜索应用（拼音首字母），拖到分组上归类",
                          wantsFocus: $searchFocused,
                          onFocusChange: { searchActive = $0 })
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(searchActive ? 0.10 : 0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(searchActive ? 0.38 : 0.14), lineWidth: 1)
            )
    }

    /// 应用区托盘：固定两行一页的分页网格 + 页点指示条。
    /// 托盘高度恒定——不随分组/搜索内容变化，从根上消灭高度桥反馈环。
    /// 网格与上方两块逐列对齐（同为 gridWidth）。
    private func appTray() -> some View {
        Group {
            if visibleApps.isEmpty {
                emptyStateView
                    .frame(maxWidth: .infinity)
                    .frame(height: pageViewportHeight + 10)   // 与分页态同高（网格 + 页点行）
            } else if #available(macOS 15.0, *) {
                // 固定两行视口 + 页点：托盘高度恒定——悬停在单行/双行分组之间切换时
                // 面板高度纹丝不动，不会再"突然高出一截"
                appPager()
            } else {
                // 旧系统回退：自由滚动，无页点
                ScrollView(.vertical, showsIndicators: false) {
                    pageGrid(visibleApps)
                }
                .frame(height: pageViewportHeight)
            }
        }
        // 组内应用的托盘：内容主角承在浅盘里（TraySurface 自带内衬）
        .modifier(TraySurface())
    }

    /// 分页器：整页吸附滚动 + 页点行（一页一点，当前页为长条；悬停即翻页）
    @available(macOS 15.0, *)
    private func appPager() -> some View {
        ScrollViewReader { proxy in
            VStack(spacing: 6) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ForEach(Array(pages.enumerated()), id: \.offset) { pi, chunk in
                            // 垂直居中：单行分组不再把空白全甩在下面，缺的那一行看起来是留白而非残缺
                            pageGrid(chunk)
                                .frame(height: pageViewportHeight, alignment: .center)
                                .id(pi)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)   // 滚动整页吸附，不出现停在一半的状态
                .frame(height: pageViewportHeight)
                // 切分组/改搜索词 → 回到第一页。原先用 .id() 强制重建整棵托盘树，
                // 悬停切组时每扫过一个瓷贴就要把全部图标重排一遍
                .onChange(of: pagerIdentity) { _ in
                    currentPage = 0
                    proxy.scrollTo(0, anchor: .top)
                }
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    geo.contentOffset.y + geo.contentInsets.top
                } action: { _, new in
                    let page = Int((new / pageViewportHeight).rounded())
                    if page != currentPage {
                        GridDebug.log("page -> \(page)")
                        currentPage = page
                    }
                }
                // 页点行：悬停即翻页（与分组悬停同一套语言），点击跳页
                HStack(spacing: 5) {
                    if pages.count > 1 {
                        ForEach(Array(pages.enumerated()), id: \.offset) { pi, _ in
                            Capsule()
                                .fill(Color.secondary.opacity(pi == currentPage ? 0.55 : 0.22))
                                .frame(width: pi == currentPage ? 16 : 5, height: 5)
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    guard hovering, pi != currentPage else { return }
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        currentPage = pi
                                        proxy.scrollTo(pi, anchor: .top)
                                    }
                                }
                                .onTapGesture {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        currentPage = pi
                                        proxy.scrollTo(pi, anchor: .top)
                                    }
                                }
                                .help("第 \(pi + 1) 页")
                        }
                    }
                }
                .frame(height: 12)
                .frame(maxWidth: .infinity)
            }
        }
    }

    /// 空态文案（还没有分组 / 搜索无结果 / 分组为空）
    private var emptyStateView: some View {
        VStack(spacing: 6) {
            if store.groups.isEmpty {
                Text("还没有分组")
                    .font(theme.font(14))
                    .foregroundColor(.primary)
                Text("点上方 ＋ 新建分组，再把应用拖上来")
                    .font(theme.font(11))
                    .foregroundColor(.secondary)
            } else if isSearching {
                Text("没有匹配的应用")
                    .font(theme.font(13))
                    .foregroundColor(.secondary)
            } else {
                Text("这个分组还是空的")
                    .font(theme.font(13))
                    .foregroundColor(.secondary)
                Text("在上方搜索应用，拖到分组上即可归类")
                    .font(theme.font(11))
                    .foregroundColor(.secondary)
            }
        }
    }

    /// 单页网格（8 列固定 66pt，与常用/分组逐列对齐）
    private func pageGrid(_ apps: [AppEntry]) -> some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(apps) { entry in
                AppIconView(
                    entry: entry,
                    // 圆点只在搜索时提示「已在当前分组」，平时不再常驻
                    showBadge: isSearching && inSelectedGroup(entry),
                    displayName: store.displayName(for: entry)
                ) {
                    // 点击一律是打开；改分组只走拖拽
                    launch(entry)
                }
                .contextMenu { contextMenu(for: entry) }
            }
        }
        .padding(.vertical, 4)
        .frame(width: gridWidth, alignment: .top)
    }

    /// 单个分组瓷贴（从 body 拆出：整段闭包在超大 body 里会让类型检查器超时）
    private func groupChip(for group: AppGroup) -> some View {
        GroupChip(
            group: group,
            draggingGroupID: $draggingGroupID,
            miniApps: miniApps(for: group),
            isSelected: selectedGroupID == group.id,
            onSelect: { selectedGroupID = group.id },
            onRename: { promptRename(group) },
            onDelete: {
                store.deleteGroup(id: group.id)
                if selectedGroupID == group.id { selectedGroupID = store.groups.first?.id }
            },
            onSetIcon: { iconPickerGroupID = group.id },
            onDropApp: { path in
                // 拖到分组上 = 归到这一组（从别的组拖来就是移动）
                let from = store.groupContaining(path)
                store.assign(appPath: path, to: group.id)
                if let from, from.id != group.id {
                    showToast("已从「\(from.name)」移到「\(group.name)」")
                } else if from == nil {
                    showToast("已加入「\(group.name)」")
                }
                // 落到哪组就看哪组：结果直接在托盘里可见
                selectedGroupID = group.id
                query = ""
            },
            // 悬停即选中该组（替代必须点击）；拖拽分组/置顶排序期间不切换，
            // 防止内容区跟着鼠标扫过乱跳
            onHoverSelect: {
                // 拖拽期间（鼠标键按下）不切换：否则拖着应用扫过分组时托盘内容会被换掉
                guard draggingGroupID == nil, draggingPin == nil,
                      NSEvent.pressedMouseButtons == 0,
                      selectedGroupID != group.id else { return }
                selectedGroupID = group.id
            }
        )
    }

    private func promptGroupIcon(_ group: AppGroup) {
        let value = inputAlert(title: "分组图标",
                               message: "输入一个 SF Symbol 名称（如 star.fill）；留空则显示文件夹样式",
                               defaultValue: group.icon ?? "")
        let name = value?.trimmingCharacters(in: .whitespaces) ?? ""
        // 不是合法符号名就当没设——存量里的 emoji 也会在这里被自动丢弃
        let valid = name.isEmpty ? nil : (NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil ? name : nil)
        store.setGroupIcon(id: group.id, icon: valid)
    }

    /// 呼出分层入场：各区块依次上浮 6pt 渐显，叠在窗口层缩放之上的第二层质感。
    /// offset 是纯渲染变换不参与布局，不会扰动面板高度桥的 fittingSize 测量
    @State private var contentIn = false

    @ViewBuilder
    private func staged(_ order: Double, _ view: some View) -> some View {
        view
            .opacity(contentIn ? 1 : 0)
            .offset(y: contentIn ? 0 : 6)
            .animation(.easeOut(duration: 0.26).delay(order * 0.035), value: contentIn)
    }

    // MARK: - 门面（静奢版 v9）：宋体大钟 + 汉字纪日 + 天气

    private var masthead: some View {
        HStack(alignment: .firstTextBaseline) {
            HStack(spacing: 0) {
                Text(clockText.prefix(2))
                Text(":").foregroundStyle(.tertiary)
                Text(clockText.suffix(2))
            }
            .font(.system(size: 30, weight: .light))
            .monospacedDigit()
            Spacer(minLength: 0)
            // 右侧信息压成一行，和大钟共用同一条基线：两边各一行，天然对齐。
            // 日期点开系统日历，天气那块点开系统天气
            HStack(spacing: 6) {
                Button { openSystemApp("com.apple.iCal") } label: {
                    Text(dateText)
                }
                .buttonStyle(.plain)
                .help("打开日历")
                .pointerOnHover()

                MastheadWeather(stats: stats, isNight: isNightNow) {
                    openSystemApp("com.apple.weather")
                }
            }
            .font(theme.font(12))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
    }

    private var clockText: String { Self.clockFormatter.string(from: clock) }

    /// 格式化器做成静态单例：DateFormatter 构造不便宜，而 body 每次重算都会走到
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// 系统日期格式（「12月8日 周二」）：跟系统语言走，不自造纪日语言
    private var dateText: String { clock.formatted(Self.dateStyle) }

    private static let dateStyle = Date.FormatStyle().month().day().weekday(.abbreviated)

    /// 区块小标题：横排、次要色、右侧带数量——macOS 分组列表的通用写法
    private func sectionHeader(_ title: String, _ count: Int? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(theme.font(11).weight(.semibold))
                .foregroundStyle(.secondary)
            if let count {
                Text("\(count)")
                    .font(theme.font(11))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 门面下方的分组板块拆件（body 太大编译器会超时）

    /// 分组瓷贴行：所有分组 + 新建入口（0.5pt 实线细环，虚线退役）
    private var groupChipsRow: some View {
        FlowLayout(spacing: 10) {
            ForEach(store.groups) { group in
                groupChip(for: group)
            }

            Button(action: promptNewGroup) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.tertiary)
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.plain)
            // 与瓷贴同为 66pt 单元格，跟随换行；顶距补齐与瓷贴对齐
            .frame(width: 66)
            .padding(.top, 2)
        }
        .frame(width: gridWidth)
    }

    /// 搜索提示：告诉用户当前点击会把应用加进哪个组
    @ViewBuilder
    private var searchHint: some View {
        if isSearching {
            Text(selectedGroupID.flatMap { id in
                    store.groups.first(where: { $0.id == id })?.name
                }
                .map { "把应用拖到上方分组即可归类（当前「\($0)」）" }
                ?? "把应用拖到上方分组即可归类")
                .font(theme.font(10.5))
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            staged(0, masthead)

            // 系统备注行（可关）：从仪表盘降为一行耳语
            if showStrip {
                staged(1, StatusStripView(stats: stats, theme: theme)
                    .padding(.top, 8))
            }
            Divider().padding(.top, 12)

            staged(2, searchBar.padding(.vertical, 10))

            // 常用行：右键任意应用 → 置顶；Finder 的文件夹拖进来 = 添加入口；拖图标换位排序
            if !pinnedItemsView.isEmpty {
                staged(3, VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("常用", pinnedItemsView.count)
                    // 流式布局：一行放不下自动换行，置顶再多也不会横向溢出
                    FlowLayout(spacing: 10) {
                        ForEach(Array(pinnedItemsView.enumerated()), id: \.element.item.id) { i, pair in
                            Group {
                                if pair.item.kind == "folder" {
                                    folderTile(item: pair.item, index: i)
                                } else if let app = pair.entry {
                                    appTile(entry: app, index: i)
                                } else {
                                    EmptyView()
                                }
                            }
                        }
                    }
                    .frame(width: gridWidth)
                }
                .padding(.top, 14)
                // 拖到行内空白处 = 追加（应用置顶 / 文件夹添加入口）
                .onDrop(of: [.text, .fileURL], delegate: PinAppendDropDelegate(store: store,
                                                                                onAddApp: pinFromDrop,
                                                                                onAddFolder: addFolderFromDrop)))
            }

            // 分组板块：瓷贴行是页签，组内应用沉在托盘里
            staged(4, VStack(alignment: .leading, spacing: 10) {
                sectionHeader("分组", store.groups.count)
                // 固定 8 列：瓷贴统一 66pt 宽，分组多了自动换行，所有分组一眼可见
                groupChipsRow

                searchHint

                appTray()
            }
            .padding(.top, 16))

            Divider().padding(.top, 16)

            // 待办列表：贴底显示，每行完整标题看得清，点击即完成
            VStack(spacing: 12) {
            if showReminders {
                if reminders.denied {
                    Button {
                        reminders.openPrivacySettings()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 10))
                            Text("待办：提醒事项权限已被拒绝，点击打开系统设置手动开启")
                                .font(theme.font(10.5))
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 4)
                } else if !reminders.authorized {
                    Button {
                        reminders.requestAndLoad()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checklist")
                                .font(.system(size: 10))
                            Text("待办：点击授权提醒事项，显示你的待办")
                                .font(theme.font(10.5))
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 4)
                } else if !reminders.items.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Text("待办")
                                .font(theme.font(11).weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("\(reminders.items.count)")
                                .font(theme.font(11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 0)
                            Button {
                                openAppOnPanelScreen(bundleID: "com.apple.reminders")
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "plus.circle")
                                        .font(.system(size: 10))
                                    Text("新建待办")
                                }
                                .font(theme.font(10.5))
                                .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("新建待办（跳转提醒事项 App）")
                        }
                        ForEach(reminders.items, id: \.calendarItemIdentifier) { r in
                            let key = r.calendarItemIdentifier
                            let completing = reminders.completingIDs.contains(key)
                            HStack(spacing: 7) {
                                // 完成按钮：圆圈点击 → 绿底白勾弹出，随后整行缓缓淡出
                                Button {
                                    reminders.complete(r)
                                } label: {
                                    ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.45), lineWidth: 0.75)
                .opacity(completing ? 0 : 1)
            Circle()
                .fill(Color.primary)
                .opacity(completing ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(Color(nsColor: .windowBackgroundColor))
                .scaleEffect(completing ? 1 : 0.3)
                .opacity(completing ? 1 : 0)
                                    }
                                    .frame(width: 13, height: 13)
                                    // 13pt 视觉圈太小难点中：padding 把 label 撑到 27pt，
                                    // contentShape 必须在 label 内部才真正扩大按钮命中区
                                    .padding(7)
                                    .contentShape(Rectangle())
                                    .animation(.spring(response: 0.25, dampingFraction: 0.6),
                                               value: completing)
                                }
                                .buttonStyle(.plain)
                                .disabled(completing)
                                .help("点击标记完成")
                                Text(r.title)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .strikethrough(completing, color: .secondary)
                                    .opacity(completing ? 0.6 : 1)
                                if let due = r.dueDateComponents?.date {
                                    Text(dueText(due))
                                        .font(theme.font(10.5))
                                        .foregroundStyle(.secondary)
                                        .opacity(completing ? 0.6 : 1)
                                }
                            }
                            .contentShape(Rectangle())
                            .transition(.opacity)   // 退场时整行淡出而非瞬间消失
                        }
                    }
                    .font(theme.font(12))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                    // 点击链路探针：若按钮没命中但本条有日志 → 点击到了区域、被按钮布局吃掉；
                    // 若本条也没有 → 点击根本没进 SwiftUI（AppKit 层被挡）
                    .onTapGesture { RemindersStore.log("[待办] 区域点击（未命中圆圈按钮）") }
                    .onChange(of: reminders.items.count) { _ in
                        // 待办列表出现/变化会改变内容高度，通知窗口层跟随调整
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            NotificationCenter.default.post(name: Notification.Name("AppDeckPanelResize"), object: nil)
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                // 说清是谁的 N 个：平时是当前分组，搜索时是命中结果
                Text(isSearching ? "搜索结果" : "本组")
                    .font(theme.font(11))
                    .foregroundStyle(.secondary)
                Text("\(visibleApps.count)")
                    .font(theme.font(11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("个应用")
                    .font(theme.font(11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    openSettingsWindow()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("设置")
            }
            .padding(.horizontal, 2)
            } // 待办 + 页脚（底部收束区）

            // 内容永远贴顶：窗口还没跟上内容高度的那一瞬间（待办行出现、字体调整），
            // 默认的垂直居中会把顶部（时钟/状态条）一起裁掉
            Spacer(minLength: 0)
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 28)
        .frame(width: panelWidth)
        .background(
            // 压暗层紧贴内容之下：图标/文字永远全不透明
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.black.opacity(glassOpacity * 0.5))
                .allowsHitTesting(false)
        )
        .background(
            SkyBackdrop(stats: stats, isNight: isNightNow,
                        animating: skyAnimating, since: skySince)
        )
        .onReceive(LauncherView.clockTicker) { clock = $0 }
        .onChange(of: showReminders) { on in
            if on { reminders.requestAndLoad() }
        }
        .onChange(of: draggingPin) { val in
            if val != nil { watchDragEnd() }
        }
        .onAppear {
            // 可读性保底落地：旧存量里过透的设置一次性抬到新默认（30% 起滑）
            if glassOpacity < 0.3 { glassOpacity = 0.35 }
            // 设计验收模式：自动打开设置窗口供快照渲染
            if ProcessInfo.processInfo.environment["APPDECK_SNAPSHOT_SETTINGS"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { openSettingsWindow() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("AppDeckPanelShown"))) { _ in
            // 先无动画归零（此刻窗口 alpha 还没起来，看不到跳变），下一拍再分层入场
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { contentIn = false }
            DispatchQueue.main.async { contentIn = true }
            skyAnimating = true
            skySince = Date().timeIntervalSinceReferenceDate
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("AppDeckPanelHidden"))) { _ in
            skyAnimating = false
            // 面板 orderOut 不会触发 SwiftUI onDisappear，采集器必须自己收——
            // 否则隐藏期间每 3 秒还在主线程跑 IOKit / statfs
            stats.stop()
        }
        .background(
            // 内容高度实测桥：任何布局变化（常用行换行、待办出现、字体调整、提示条…）
            // 都把实测高度报给窗口层跟随，窗口不再依赖零散信号自己猜高度
            GeometryReader { geo in
                Color.clear
                    .onChange(of: geo.size.height) { h in
                        NotificationCenter.default.post(name: Notification.Name("AppDeckPanelResize"), object: h)
                    }
                    .onAppear {
                        NotificationCenter.default.post(name: Notification.Name("AppDeckPanelResize"), object: geo.size.height)
                    }
            }
        )
        .overlay {
            // 图标选择器：面板内符号网格，替代原生右键长菜单
            if let gid = iconPickerGroupID,
               let g = store.groups.first(where: { $0.id == gid }) {
                ZStack {
                    Color.black.opacity(0.12)
                        .onTapGesture { iconPickerGroupID = nil }
                    VStack(spacing: 10) {
                        Text("「\(g.name)」的图标")
                            .font(theme.font(12).weight(.semibold))
                            .foregroundStyle(.primary)
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 7), count: 6),
                                  spacing: 7) {
                            ForEach(symbolPool, id: \.self) { name in
                                Button {
                                    store.setGroupIcon(id: gid, icon: name)
                                    iconPickerGroupID = nil
                                } label: {
                                    Image(systemName: name)
                                        .font(.system(size: 17))
                                        .foregroundStyle(.primary)
                                        .frame(width: 36, height: 36)
                                        .background(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Color.primary.opacity(0.07))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        HStack(spacing: 12) {
                            Button {
                                store.setGroupIcon(id: gid, icon: nil)
                                iconPickerGroupID = nil
                            } label: {
                                Text("恢复文件夹").font(theme.font(11)).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button {
                                promptGroupIcon(g)
                                iconPickerGroupID = nil
                            } label: {
                                Text("自定义输入…").font(theme.font(11)).foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 2)
                    }
                    .padding(14)
                    .frame(width: 310)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(.regularMaterial)
                            .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                    )
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: iconPickerGroupID)
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(theme.font(11))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 30)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: toast)
        .environmentObject(store)
        .environmentObject(theme)
        .onAppear {
            scanner.scan()
            refreshRunningPaths()
            if selectedGroupID == nil { selectedGroupID = store.groups.first?.id }
            // 诊断模式：自动选中应用最多的分组，配合 APPDECK_AUTOSHOW 观察网格高度
            if GridDebug.enabled, let g = store.groups.max(by: { $0.appPaths.count < $1.appPaths.count }) {
                selectedGroupID = g.id
                GridDebug.log("debug 选中分组「\(g.name)」共 \(g.appPaths.count) 个应用")
            }
            // 诊断模式 2：搜索单字母制造多页，验证页点
            if ProcessInfo.processInfo.environment["APPDECK_DEBUG_GRID"] == "2" {
                query = "i"
                GridDebug.log("debug 搜索 i")
            }
            searchFocused = true
            reminders.restoreIfNeeded()
        }
        // 面板每次唤出都自动聚焦搜索框（orderOut 不会触发 onAppear，走通知）
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("AppDeckPanelShown"))) { _ in
            searchFocused = true
            stats.start()
            // 每次呼出后台增量重扫（5 秒节流）：新装/重建的 app 及时出现，失效条目及时消失
            scanner.scanIfStale()
            // 运行中集合同理：面板收起期间启停的应用，下次呼出时对齐
            refreshRunningPaths()
            // 已授权时随面板呼出刷新待办；未授权则等用户主动点提示条授权
            if showReminders, reminders.authorized { reminders.load() }
        }
    }

    /// 按 bundle id 打开应用，并把它的最前窗口搬到面板所在屏（新建待办等入口）
    private func openAppOnPanelScreen(bundleID: String) {
        let target = launchToPanelScreen
            ? NSApp.windows.first { $0 is DeckPanel }?.screen
            : nil
        NotificationCenter.default.post(name: Notification.Name("AppDeckHidePanel"), object: nil)
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        NSWorkspace.shared.open(url)
        guard let target,
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else { return }
        Self.placeWhenRunning(bundleID,
                              pidProvider: { app.processIdentifier },
                              to: target,
                              frontmostOnly: true,
                              duration: 4)
    }

    /// 打开文件夹（或在 Finder 中显示）：新开的 Finder 窗口默认落到面板所在屏。
    /// 只搬最前那扇——用户散在别的屏的其他 Finder 窗口不动
    private func openFolderOnPanelScreen(_ path: String, reveal: Bool = false) {
        let target = launchToPanelScreen
            ? NSApp.windows.first { $0 is DeckPanel }?.screen
            : nil
        // 打开即收起面板（与启动应用同一交互）：面板是 .floating 层，
        // 不收起的话新窗口会被面板盖住，用户视角就是「打开了个寂寞」
        NotificationCenter.default.post(name: Notification.Name("AppDeckHidePanel"), object: nil)
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
        guard let target,
              let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) else {
            logLaunch("Finder 窗口搬移：未找到 Finder 进程，跳过")
            return
        }
        Self.placeWhenRunning("Finder",
                              pidProvider: { finder.processIdentifier },
                              to: target,
                              frontmostOnly: true,
                              duration: 4)
    }

    /// 打开独立的设置窗口：锚点是主面板自身的 frame（不依赖 keyWindow，
    /// 齿轮首击走 acceptsFirstMouse 时窗口激活滞后，keyWindow 可能是别的应用）
    private func openSettingsWindow() {
        SettingsWindowController.shared.toggle(
            theme: theme,
            hotKey: hotKeyCombo,
            onHotKey: { selectHotKey($0) },
            onCommand: { cmd in
                switch cmd {
                case "rescan":
                    scanner.scan()
                    showToast("正在重新扫描应用")
                case "folder": addFolderEntry()
                case "export": exportLayout()
                case "import": importLayout()
                case "addCountdown": addCountdown()
                default: break
                }
            },
            anchorFrame: NSApp.windows.first { $0 is DeckPanel }?.frame
        )
    }

    @ViewBuilder
    private func contextMenu(for entry: AppEntry) -> some View {
        Button("打开") { launch(entry) }
        Divider()
        Button("重命名…") {
            if let v = inputAlert(title: "自定义名称",
                                  message: "显示在图标下方；留空恢复默认名",
                                  defaultValue: store.customNames[entry.path] ?? "")?
                .trimmingCharacters(in: .whitespaces) {
                store.setCustomName(path: entry.path, name: v)
            }
        }
        Button(store.pinnedItems.contains(where: { $0.kind == "app" && $0.path == entry.path }) ? "从常用行移除" : "置顶到常用行") {
            store.togglePin(appPath: entry.path)
        }
        // 改分组只走拖拽；这里只留「移出当前分组」
        if let g = store.groupContaining(entry.path) {
            Divider()
            Button("从「\(g.name)」移出") { store.remove(appPath: entry.path, from: g.id) }
        }
        Divider()
        Button("在 Finder 中显示") {
            openFolderOnPanelScreen(entry.path, reveal: true)
        }
        Button("隐藏此应用") {
            store.hiddenApps.insert(entry.path)
            store.save()
        }
    }


    private func promptNewGroup() {
        guard let name = inputAlert(title: "新建分组",
                                   message: "给分组起个名字，比如「电商运营」",
                                   defaultValue: ""),
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.createGroup(named: name)
    }

    private func promptRename(_ group: AppGroup) {
        guard let name = inputAlert(title: "重命名分组",
                                   message: "输入新的分组名称",
                                   defaultValue: group.name),
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.renameGroup(id: group.id, to: name)
    }

    /// 系统原生输入弹窗。Popover 内用 SwiftUI sheet 可能不弹出，NSAlert 一定可用。


    /// 换快捷键：注册失败（被系统/别的应用占用）就回滚，不把用不了的组合存下来
    @discardableResult
    private func selectHotKey(_ combo: HotKeyCombo?) -> Bool {
        let ok = HotKeyManager.shared.register(combo)
        if ok {
            HotKeyManager.shared.save(combo)
            hotKeyCombo = combo
        } else {
            HotKeyManager.shared.register(hotKeyCombo)   // 恢复原组合
        }
        return ok
    }

    private func selectPanelMode(_ mode: PanelMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: "panelMode")
        panelMode = mode.rawValue
    }

    /// 弹出显示器："" = 跟随状态图标；否则固定到同名屏
    private func setPanelDisplay(_ name: String) {
        UserDefaults.standard.set(name, forKey: "panelDisplay")
        panelDisplay = name
        showToast(name.isEmpty ? "弹出位置：跟随状态图标" : "弹出位置：\(name)")
    }

    /// 屏幕选项：内置屏标注（内置），外接屏显示系统名
    private var displayChoices: [(key: String, label: String)] {
        var choices: [(String, String)] = [("", "跟随状态图标")]
        for s in NSScreen.screens {
            let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            let isBuiltin = id.map { CGDisplayIsBuiltin($0) != 0 } ?? false
            choices.append((s.localizedName, isBuiltin ? "\(s.localizedName)（内置）" : s.localizedName))
        }
        return choices
    }

    /// 字体调整后 SwiftUI 重新布局需要一小会，稍等再让窗口层跟随调整面板高度
    private func applyThemeChange() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NotificationCenter.default.post(name: Notification.Name("AppDeckPanelResize"), object: nil)
        }
    }

    private func exportLayout() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AppDeck-布局备份.json"
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            store.exportLayout(to: url)
        }
    }

    private func importLayout() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            store.importLayout(from: url)
        }
    }

    private func launch(_ entry: AppEntry) {
        // 同屏策略：点击的应用默认汇聚到面板当前所在屏（设置 → 通用可关）。
        // 必须在收起面板前取屏——orderOut 后仍能取，但趁早最稳
        let launchTargetScreen: NSScreen? = launchToPanelScreen
            ? NSApp.windows.first { $0 is DeckPanel }?.screen
            : nil
        // 点击即收起面板（Launchpad/Spotlight 同款反馈）。面板停在 .floating 层级且
        // hidesOnDeactivate=false，若不主动收起，会一直盖在刚启动应用的普通窗口上——
        // 秒开的应用（备忘录/计算器）也被挡住，感官上就是「点了没打开」。
        NotificationCenter.default.post(name: Notification.Name("AppDeckHidePanel"), object: nil)
        // 死路径先挡下：AI 自建 app 常在项目目录里重建/挪位（如带日期的输出目录），
        // 扫描缓存里的旧条目点击后 openApplication 会无声失败，用户视角就是「打不开」
        guard FileManager.default.fileExists(atPath: entry.path) else {
            logLaunch("[\(entry.name)] 路径已失效：\(entry.path) → 提示并重扫")
            showToast("「\(entry.name)」已不在原位置，正在重新扫描")
            scanner.scan()
            return
        }
        let url = URL(fileURLWithPath: entry.path)
        let std = url.standardizedFileURL
        let findRunning = {
            NSWorkspace.shared.runningApplications.first {
                $0.bundleURL?.standardizedFileURL == std
            }
        }
        // 已在运行（OpenCode / ZCode / WorkBuddy 这类常驻应用）：
        // macOS 14+ 协作式激活会静默拒绝无焦点 accessory 应用发起的 activate
        //（连 activateIgnoringOtherApps 都不放行，v58 实测），所以主路径改用
        // NSWorkspace.open(url) 的 reopen 语义——等同 Finder 双击，由 LaunchServices
        // 以系统身份拉前台，不受调用方焦点限制。强激活降级为兜底。
        // 已在运行（OpenCode / ZCode / WorkBuddy 这类常驻应用）：
        // macOS 14+ 协作式激活会静默拒绝无焦点 accessory 应用发起的 activate
        //（连 activateIgnoringOtherApps 都不放行，v58 实测），主路径用
        // NSWorkspace.open(url) 的 reopen 语义——等同 Finder 双击，由 LaunchServices
        // 以系统身份拉前台。繁忙应用连 reopen 都会吞（v70 实测），所以 AX 权限
        // 已授权时走快节奏：0.35s 没到前台就 AX 直提，0.9s / 1.6s 补两枪，
        // 全程 1 秒内到位，不再让用户干等 2.2 秒。
        if let running = findRunning() {
            let wasActive = running.isActive
            logLaunch("[\(entry.name)] 已在运行(isActive=\(wasActive)) → open(url) reopen")
            NSWorkspace.shared.open(url)
            if let t = launchTargetScreen, let r = findRunning() {
                Self.moveWindows(pid: r.processIdentifier, to: t)
                Self.placeWhenRunning(entry.name,
                                      pidProvider: { r.processIdentifier },
                                      to: t,
                                      duration: 4)
                logLaunch("[\(entry.name)] 已运行 → 汇聚到面板屏 \(t.localizedName)")
            }
            if !wasActive {
                for delay in [0.35, 0.9, 1.6] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        if let r = findRunning(), !r.isActive {
                            let ok = Self.raiseWindowsAX(pid: r.processIdentifier)
                            r.activate(options: [.activateIgnoringOtherApps])
                            logLaunch("[\(entry.name)] AX 直提 @\(delay)s 结果=\(ok)")
                        }
                    }
                }
            }
            return
        }
        // 未运行：正常启动（冷启动 Electron 要几秒才出窗口，AX 提早了也没窗口可提，
        // 节奏放缓：先给系统机会自己激活，1s / 2s 补强激活，3.2s 仍不行才 AX）
        logLaunch("[\(entry.name)] 未在运行 → 冷启动 openApplication")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
            if let error {
                logLaunch("[\(entry.name)] openApplication 失败：\(error.localizedDescription) → 回退 open(_ url:)")
                // 回退兜底的同时给一句可见反馈：失败只写 /tmp 日志的话，用户视角仍是「点了没反应」
                DispatchQueue.main.async {
                    showToast("「\(entry.name)」打开失败：\(error.localizedDescription)")
                }
                NSWorkspace.shared.open(url)
            } else {
                // 成功提交也要记一笔：否则「点了没反应」时无从判断系统到底接没接
                logLaunch("[\(entry.name)] 冷启动已交由系统 (pid \(app?.processIdentifier ?? 0))")
                // LS 短路检测：请求开的是主程序，系统还回来的实例却不是主程序路径——
                // 共享 bundle id 的常驻助手顶了注册（实测：剪映 TrayHelper 与主程序同为
                // com.lemon.lvpro，助手驻留时 LS 认为「已在运行」，主程序永远不启动）。
                // NSWorkspace.open(url) 同样会被短路，用 open CLI 兜底——它对这种
                // 残缺注册会重新 launch（已在 helper 驻留时实测拉起主程序）
                if let got = app, got.bundleURL?.standardizedFileURL != std {
                    logLaunch("[\(entry.name)] LS 短路：返回 \(got.bundleURL?.path ?? "nil") ≠ 目标 → open CLI 兜底")
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    p.arguments = [entry.path]
                    try? p.run()
                }
            }
        }
        // 落位守望（15s）：窗口一创建即瞬移到目标屏，对所有应用统一生效
        Self.placeWhenRunning(entry.name,
                              pidProvider: { findRunning()?.processIdentifier },
                              to: launchTargetScreen)
        // 激活补位（主线程）：落位由守望负责，这里只管把应用拉到前台
        for delay in [0.5, 1.5, 4.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if let r = findRunning(), !r.isActive {
                    _ = Self.raiseWindowsAX(pid: r.processIdentifier)
                    r.activate(options: [.activateIgnoringOtherApps])
                }
            }
        }
    }

    /// AX 直提窗口：通过辅助功能接口把目标应用的窗口提到最前。
    /// 不走应用事件循环——繁忙应用（主进程在跑任务）会吞掉 reopen/activate/AppleScript
    /// 等一切事件式激活请求，AX 不受影响。首次调用会引导用户授权辅助功能（一次性）。
    static func raiseWindowsAX(pid: pid_t) -> Bool {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            logLaunch("[AX] 尚无辅助功能权限 → 已弹出授权引导（系统设置 → 隐私与安全性 → 辅助功能）")
            return false
        }
        let app = AXUIElementCreateApplication(pid)
        var winsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef)
        guard err == .success, let wins = winsRef as? [AXUIElement], !wins.isEmpty else {
            logLaunch("[AX] 读取窗口列表失败 err=\(err.rawValue)")
            return false
        }
        for w in wins.prefix(3) {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        }
        if let first = wins.first {
            AXUIElementSetAttributeValue(first, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(first, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        return true
    }

    /// 把应用的窗口瞬移到目标屏（单次写入精确落位，无滑动过程）：
    /// 超出目标屏可视范围的窗口顺带缩放进可视区（尺寸适配）
    /// frontmostOnly：只搬最前/主窗口（Finder 开新窗等场景，不拽散在别屏的同类窗口）
    static func moveWindows(pid: pid_t, to target: NSScreen, frontmostOnly: Bool = false) {
        if !AXIsProcessTrusted() { return }
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else { return }
        let primaryH = primary.frame.height
        // NSScreen 帧 → AX 左上角（y 向下）；主屏高度是两套坐标系的换算桥
        func axOrigin(_ s: NSScreen) -> CGPoint {
            CGPoint(x: s.frame.origin.x, y: primaryH - s.frame.maxY)
        }
        let targetAX = axOrigin(target)
        let targetAXRect = CGRect(x: targetAX.x, y: targetAX.y,
                                  width: target.frame.width, height: target.frame.height)
        let app = AXUIElementCreateApplication(pid)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return }
        var targets: [AXUIElement] = wins
        if frontmostOnly {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
               let focused = focusedRef {
                targets = [focused as! AXUIElement]
            } else if let first = wins.first {
                targets = [first]
            }
        }
        for w in targets {
            var miniRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &miniRef) == .success,
               (miniRef as? Bool) == true { continue }
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posVal = posRef, let sizeVal = sizeRef else { continue }
            var pos = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(posVal as! AXValue, .cgPoint, &pos)
            AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
            let centerUp = CGPoint(x: pos.x + size.width / 2,
                                   y: primaryH - (pos.y + size.height / 2))
            guard let cur = NSScreen.screens.first(where: { $0.frame.contains(centerUp) }),
                  cur != target else { continue }
            let curAX = axOrigin(cur)
            // 终点：平移到目标屏；超出目标可视区的尺寸缩放进可视范围（留 24pt 边距）
            var endX = pos.x + (targetAX.x - curAX.x)
            var endY = pos.y + (targetAX.y - curAX.y)
            var endW = size.width
            var endH = size.height
            let margin: CGFloat = 24
            if endW > target.frame.width - margin { endW = target.frame.width - margin }
            if endH > target.frame.height - margin { endH = target.frame.height - margin }
            endX = min(max(endX, targetAXRect.minX), max(targetAXRect.minX, targetAXRect.maxX - endW))
            endY = min(max(endY, targetAXRect.minY), max(targetAXRect.minY, targetAXRect.maxY - endH))
            // 瞬移落位：坐标修正后一次写入即精确到达目标屏（无滑动过程）
            var np = CGPoint(x: endX, y: endY)
            if let v = AXValueCreate(.cgPoint, &np) {
                AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
            }
            if endW != size.width || endH != size.height {
                var sz = CGSize(width: endW, height: endH)
                if let v = AXValueCreate(.cgSize, &sz) {
                    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
                }
            }
        }
    }

    /// 窗口落位守望（全入口统一机制）：后台线程以 10ms 级 CGWindowList 快检
    /// 盯住目标应用的窗口——窗口一创建（连隐藏未绘制的都能探测到）就瞬移到
    /// 指定屏，绘制直接发生在目标屏上。对冷启动、已运行、系统应用一视同仁。
    /// 每个窗口只强制落位一次：落位后你手动拖去别的屏，守望不再拽回。
    /// 钉住本次启动的进程实例，进程退出守望即终止。总观察窗 duration 秒。
    static func placeWhenRunning(_ tag: String,
                                 pidProvider: @escaping () -> pid_t?,
                                 to target: NSScreen?,
                                 frontmostOnly: Bool = false,
                                 duration: TimeInterval = 15) {
        guard let target else { return }
        let start = Date()
        let q = DispatchQueue.global(qos: .userInitiated)
        var pinnedPid: pid_t?
        var seen = Set<CGWindowID>()
        func tick() {
            guard Date().timeIntervalSince(start) < duration else { return }
            q.async {
                defer {
                    let elapsed = Date().timeIntervalSince(start)
                    let interval = elapsed < 3 ? 0.01 : 0.15
                    q.asyncAfter(deadline: .now() + interval, execute: tick)
                }
                if let pinned = pinnedPid {
                    guard NSRunningApplication(processIdentifier: pinned) != nil else { return }  // 进程退出 → 守望终止
                    let off = Self.offScreenWindowIDs(pinned, target: target).subtracting(seen)
                    if !off.isEmpty {
                        seen.formUnion(off)
                        Self.moveWindows(pid: pinned, to: target, frontmostOnly: frontmostOnly)
                    }
                } else if let pid = pidProvider() {
                    pinnedPid = pid
                    tick()
                }
            }
        }
        tick()
    }

    /// CGWindowList 快检（后台线程，开销极小）：返回该进程「中心不在目标屏」的
    /// 普通窗口号集合。optionAll 连隐藏/未绘制的窗口都能探测到，因此能在
    /// 首次绘制之前完成落位。坐标同 AX（左上原点 y 向下），无需换算
    static func offScreenWindowIDs(_ pid: pid_t, target: NSScreen) -> Set<CGWindowID> {
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else { return [] }
        let primaryH = primary.frame.height
        let targetTop = primaryH - target.frame.maxY
        let targetRect = CGRect(x: target.frame.origin.x, y: targetTop,
                                width: target.frame.width, height: target.frame.height)
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var result = Set<CGWindowID>()
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let num = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let bw = b["Width"], let bh = b["Height"], let bx = b["X"], let by = b["Y"],
                  bw > 100, bh > 100 else { continue }
            let center = CGPoint(x: bx + bw / 2, y: by + bh / 2)
            if !targetRect.contains(center) { result.insert(num) }
        }
        return result
    }
}

/// 启动链路诊断日志：启动失败排查全靠它，落文件不影响任何 UI
/// 通用文本输入弹窗（面板与设置窗口共用）。placeholder 可选；
/// 返回 nil = 取消或留空
func inputAlert(title: String, message: String, defaultValue: String,
                placeholder: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: "确定")
    alert.addButton(withTitle: "取消")

    let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    input.stringValue = defaultValue
    if !placeholder.isEmpty { input.placeholderString = placeholder }
    alert.accessoryView = input
    alert.window.initialFirstResponder = input

    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let value = input.stringValue.trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? nil : value
}

private let logQueue = DispatchQueue(label: "appdeck.log", qos: .utility)

private func logLaunch(_ text: String) {
    let line = "[\(Date().description)] \(text)\n"
    // 写日志是 open/seek/write/close 四次系统调用，放在呼出/点击链路上会直接挤掉首帧
    logQueue.async {
        if let fh = FileHandle(forWritingAtPath: "/tmp/appdeck.log") {
            fh.seekToEndOfFile()
            fh.write(line.data(using: .utf8)!)
            try? fh.close()
        } else {
            try? line.data(using: .utf8)?.write(to: URL(fileURLWithPath: "/tmp/appdeck.log"))
        }
    }
}

// MARK: - 全局快捷键

/// 呼出/隐藏面板的快捷键：虚拟键码 + Carbon 修饰键掩码 + 显示名
struct HotKeyCombo: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    var label: String

    /// 没有任何修饰键：全局单键会在任何应用里都吃掉这个键（打字会受影响）
    var isBareKey: Bool { carbonModifiers == 0 }

    init(keyCode: UInt32, carbonModifiers: UInt32, label: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.label = label
    }

    /// 录制用：从按键事件构造
    init?(event: NSEvent) {
        var mods: UInt32 = 0
        let f = event.modifierFlags
        if f.contains(.control) { mods |= 0x1000 }
        if f.contains(.option)  { mods |= 0x0800 }
        if f.contains(.shift)   { mods |= 0x0200 }
        if f.contains(.command) { mods |= 0x0100 }
        self.keyCode = UInt32(event.keyCode)
        self.carbonModifiers = mods
        self.label = HotKeyCombo.label(keyCode: keyCode, modifiers: mods,
                                       characters: event.charactersIgnoringModifiers)
    }

    static func label(keyCode: UInt32, modifiers: UInt32, characters: String?) -> String {
        var s = ""
        if modifiers & 0x1000 != 0 { s += "⌃" }
        if modifiers & 0x0800 != 0 { s += "⌥" }
        if modifiers & 0x0200 != 0 { s += "⇧" }
        if modifiers & 0x0100 != 0 { s += "⌘" }
        let specials: [UInt32: String] = [
            49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 117: "Forward Delete",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        if let n = specials[keyCode] { return s + n }
        if let c = characters?.uppercased(), c.count == 1 { return s + c }
        return s + "键 \(keyCode)"
    }
}

/// 快捷键录制：点一下进入录制，按下任意键（可带修饰键）即生效；Esc 取消
struct HotKeyRecorder: View {
    @Binding var combo: HotKeyCombo?
    /// 返回是否注册成功（失败 = 被系统或别的应用占用）
    var onCommit: (HotKeyCombo?) -> Bool

    @State private var recording = false
    @State private var monitor: Any?
    @State private var warning: String?

    /// 录制期间 Esc 归录制器用（取消），不让全局 Esc 顺手把设置窗口关掉
    static var isRecording = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                Button { recording ? stop() : start() } label: {
                    Text(recording ? "按下快捷键…" : (combo?.label ?? "已关闭"))
                        .frame(minWidth: 96)
                }
                .buttonStyle(.bordered)
                Button("关闭") { commit(nil) }
                    .disabled(combo == nil && !recording)
            }
            if let warning {
                Text(warning)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        Self.isRecording = true
        warning = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            if ev.keyCode == 53 { stop(); return nil }      // Esc 取消录制
            guard let c = HotKeyCombo(event: ev) else { return nil }
            commit(c)
            return nil
        }
    }

    private func stop() {
        recording = false
        Self.isRecording = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }

    private func commit(_ c: HotKeyCombo?) {
        if onCommit(c) {
            combo = c
            warning = (c?.isBareKey == true)
                ? "没加修饰键：这个键在任何应用里都会被占用，建议加 ⌘ / ⌥ / ⌃"
                : nil
        } else {
            warning = "这个组合键已被系统或其他应用占用，换一个"
        }
        stop()
    }
}

final class HotKeyManager {
    static let shared = HotKeyManager()

    /// 热键触发回调，由 AppDelegate 注入
    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private let signature: OSType = 0x4144504B
    private let defaultsKey = "hotKeyCombo"

    private init() { installEventHandler() }

    /// Carbon 回调为 C 函数指针，无法捕获上下文，故经单例转发
    private func installEventHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            DispatchQueue.main.async { HotKeyManager.shared.onTrigger?() }
            return noErr
        }, 1, &spec, nil, &eventHandler)
    }

    /// 当前快捷键；nil = 关闭
    var current: HotKeyCombo? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let combo = try? JSONDecoder().decode(HotKeyCombo.self, from: data) else { return nil }
        return combo
    }

    func save(_ combo: HotKeyCombo?) {
        guard let combo, let data = try? JSONEncoder().encode(combo) else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            return
        }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    /// 返回是否注册成功。失败通常是该组合已被系统或其它应用占用
    @discardableResult
    func register(_ combo: HotKeyCombo?) -> Bool {
        unregister()
        guard let combo else { return true }

        let hotKeyID = EventHotKeyID(signature: signature, id: 1)
        let status = RegisterEventHotKey(combo.keyCode,
                                         combo.carbonModifiers,
                                         hotKeyID,
                                         GetApplicationEventTarget(),
                                         0,
                                         &hotKeyRef)
        return status == noErr
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }
}

// MARK: - 面板位置模式

enum PanelMode: String, CaseIterable, Identifiable {
    case notchExpand   // 从刘海正下方展开（灵动岛感）
    case sideAvoid     // 整体避让到刘海一侧

    var id: String { rawValue }

    var label: String {
        switch self {
        case .notchExpand: return "从刘海展开"
        case .sideAvoid:   return "避让到一侧"
        }
    }

    static var current: PanelMode {
        PanelMode(rawValue: UserDefaults.standard.string(forKey: "panelMode") ?? "") ?? .sideAvoid
    }
}

// MARK: - 菜单栏

/// 无边框面板：NSPopover 在刘海机上会把窗口顶到屏幕外（顶部高出屏幕 34pt），
/// 且 isShown / delegate / 重锚定行为均不可靠，故彻底弃用 NSPopover，
/// 改用完全自主定位的 NSPanel——顶边永远在菜单栏底边之下。
/// 设置窗口的标签页：三项都装满，不再有单功能空壳页
enum SettingsTab: String, CaseIterable, Identifiable {
    case general, appearance, countdown
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general:   return "通用"
        case .appearance: return "外观"
        case .countdown: return "倒计时"
        }
    }
    var icon: String {
        switch self {
        case .general:   return "gearshape"
        case .appearance: return "paintpalette"
        case .countdown: return "hourglass"
        }
    }
}

/// 独立的设置窗口：主面板保持可见，透明度/字体滑块可以实时预览。
/// 常驻单例，红绿灯关闭只 orderOut，下次打开复用并重建内容（拿最新绑定）。
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    var isVisible: Bool { window?.isVisible ?? false }

    /// Esc 等场景：直接收起设置窗口
    func close() { window?.orderOut(nil) }

    func toggle(theme: FontTheme,
                hotKey: HotKeyCombo?,
                onHotKey: @escaping (HotKeyCombo?) -> Bool,
                onCommand: @escaping (String) -> Void,
                anchorFrame: NSRect? = nil) {
        if let w = window, w.isVisible {
            w.orderOut(nil)
            return
        }
        let w = window ?? makeWindow()
        w.contentView = NSHostingView(rootView: SettingsRootView(
            theme: theme,
            initialHotKey: hotKey,
            onHotKey: onHotKey,
            onCommand: onCommand
        ))
        // 位置：一律以主面板为中心（内建屏验收过的覆盖式位置关系），
        // 并夹在所在屏可视区内。锚点用面板自身的 frame 而不是 keyWindow：
        // 齿轮首击走 acceptsFirstMouse 时窗口激活滞后，keyWindow 可能是别的应用
        if let anchor = anchorFrame,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) {
            let vf = screen.visibleFrame
            let x = min(max(anchor.midX - 240, vf.minX + 16), vf.maxX - 496)
            let y = min(max(anchor.midY - 280, vf.minY + 16), vf.maxY - 576)
            w.setFrameOrigin(NSPoint(x: x, y: y))
        } else if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            w.setFrameOrigin(NSPoint(x: vf.midX - 240, y: max(vf.minY + 16, vf.midY - 280)))
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        // 设计验收模式：APPDECK_SNAPSHOT_SETTINGS=1 → 渲染当前标签页为 PNG → 退出
        if ProcessInfo.processInfo.environment["APPDECK_SNAPSHOT_SETTINGS"] == "1" {
            let tabName = ProcessInfo.processInfo.environment["APPDECK_SETTINGS_TAB"] ?? "general"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                if let w = self.window, let cv = w.contentView,
                   let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) {
                    cv.cacheDisplay(in: cv.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: "/tmp/settings-\(tabName).png"))
                    }
                }
                exit(0)
            }
        }
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 560),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.title = "AppDeck 设置"
        // 与面板统一：面板是深色天空，设置窗口也固定深色，避免浅色窗口割裂
        w.appearance = NSAppearance(named: .darkAqua)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.level = .floating
        return w
    }
}

/// 设置窗口的 SwiftUI 内容：三个标签页，左标签右控件，连续量用滑块。
/// 持久化值全部走 UserDefaults（@AppStorage），与主面板天然同频
struct SettingsRootView: View {
    @ObservedObject var theme: FontTheme
    var initialHotKey: HotKeyCombo?
    var onHotKey: (HotKeyCombo?) -> Bool
    var onCommand: (String) -> Void

    @State private var hotKey: HotKeyCombo?

    init(theme: FontTheme,
         initialHotKey: HotKeyCombo?,
         onHotKey: @escaping (HotKeyCombo?) -> Bool,
         onCommand: @escaping (String) -> Void) {
        self.theme = theme
        self.initialHotKey = initialHotKey
        self.onHotKey = onHotKey
        self.onCommand = onCommand
        _hotKey = State(initialValue: initialHotKey)
    }

    @AppStorage("glassOpacity") private var glassOpacity: Double = 0.35
    @AppStorage("showStatusStrip") private var showStrip = true
    @AppStorage("showReminders") private var showReminders = true
    @AppStorage("launchToPanelScreen") private var launchToPanelScreen = true
    @AppStorage("panelMode") private var panelModeRaw = PanelMode.sideAvoid.rawValue
    @AppStorage("panelDisplay") private var panelDisplay = ""
    @State private var tab: SettingsTab = {
        if let raw = ProcessInfo.processInfo.environment["APPDECK_SETTINGS_TAB"],
           let t = SettingsTab(rawValue: raw) { return t }
        return .general
    }()
    @State private var loginItemOn = loginItemEnabled()
    @State private var customs = CountdownService.customs

    /// 与 LauncherView.applyThemeChange 同效果：字体变化后面板高度跟随
    private func applyThemeChange() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NotificationCenter.default.post(name: Notification.Name("AppDeckPanelResize"), object: nil)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            FadeHairline(strength: 0.18)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .general:    generalSettings
                    case .appearance: appearanceSettings
                    case .countdown:  countdownSettings
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 标签栏：三个标签等宽居中（不贴左也不贴右），选中态 = 全力文字 + 底部刻线，
    /// 未选中 = 次级墨色。左右各留 78pt，红绿灯不会压到标签
    private var tabBar: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 78)
            ForEach(SettingsTab.allCases) { t in
                let selected = tab == t
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { tab = t }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: t.icon)
                            .font(.system(size: 15, weight: selected ? .semibold : .regular))
                        Text(t.title)
                            .font(theme.font(10.5))
                            .fontWeight(selected ? .semibold : .regular)
                        // 选中刻线：居中短线，收起时归零
                        Rectangle()
                            .fill(Color.primary.opacity(selected ? 0.65 : 0))
                            .frame(width: selected ? 22 : 0, height: 1.5)
                            .animation(.easeOut(duration: 0.15), value: tab)
                    }
                    .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .frame(width: 104)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 78)
        }
        .padding(.top, 4)
    }

    private func settingsRow(_ label: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(theme.font(12))
            Spacer(minLength: 0)
            control()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .frame(minHeight: 30)
    }

    private func settingsButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
    }

    private func settingsValue(_ text: String) -> some View {
        Text(text)
            .font(theme.font(10.5))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(width: 46, alignment: .trailing)
    }

    private func sectionCaption(_ text: String) -> some View {
        Text(text)
            .font(theme.font(11).weight(.semibold))
            .foregroundStyle(.secondary)
    }

    // MARK: 通用
    private var generalSettings: some View {
        VStack(spacing: 14) {
            settingsRow("开机启动") {
                Toggle("", isOn: Binding(
                    get: { loginItemOn },
                    set: { _ in
                        toggleLoginItem()
                        loginItemOn = loginItemEnabled()
                    }
                )).labelsHidden().toggleStyle(.switch)
            }
            settingsRow("呼出 / 隐藏面板") {
                HotKeyRecorder(combo: $hotKey, onCommit: onHotKey)
            }
            settingsRow("显示待办条") {
                Toggle("", isOn: $showReminders).labelsHidden().toggleStyle(.switch)
            }
            settingsRow("应用打开到面板所在屏") {
                Toggle("", isOn: $launchToPanelScreen).labelsHidden().toggleStyle(.switch)
            }
            settingsRow("重新扫描应用") {
                settingsButton("扫描") { onCommand("rescan") }
            }
            settingsRow("文件夹入口") {
                settingsButton("添加…") { onCommand("folder") }
            }
            settingsRow("布局备份") {
                HStack(spacing: 8) {
                    settingsButton("导出…") { onCommand("export") }
                    settingsButton("导入…") { onCommand("import") }
                }
            }
            Text("待办来自系统「提醒事项」；点击列表前的小圆圈即可标记完成")
                .font(theme.font(9.5))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 8)
                .padding(.top, 2)
        }
    }

    // MARK: 外观
    private var appearanceSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionCaption("面板")
            settingsRow("面板位置") {
                Picker("", selection: $panelModeRaw) {
                    ForEach(PanelMode.allCases) { m in Text(m.label).tag(m.rawValue) }
                }
                .labelsHidden().frame(width: 180)
            }
            settingsRow("弹出显示器") {
                Picker("", selection: $panelDisplay) {
                    Text("跟随鼠标所在屏幕").tag("")
                    ForEach(NSScreen.screens, id: \.localizedName) { s in
                        Text(s.localizedName).tag(s.localizedName)
                    }
                }
                .labelsHidden().frame(width: 180)
            }
            VStack(alignment: .leading, spacing: 6) {
                settingsRow("背景压暗") {
                    settingsValue("\(Int(glassOpacity / 0.8 * 100))%")
                }
                Slider(value: $glassOpacity, in: 0.3...0.8)
                    .padding(.horizontal, 8)
                HStack {
                    Text("明亮")
                    Spacer()
                    Text("深沉")
                }
                .font(theme.font(9.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            }
            settingsRow("顶部信息条") {
                Toggle("", isOn: $showStrip).labelsHidden().toggleStyle(.switch)
            }
            sectionCaption("字体").padding(.top, 4)
            VStack(alignment: .leading, spacing: 6) {
                settingsRow("字体大小") {
                    settingsValue("\(Int(theme.scale * 100))%")
                }
                Slider(value: Binding(
                    get: { theme.scale },
                    set: {
                        theme.scale = $0
                        applyThemeChange()
                    }
                ), in: 0.9...1.3, step: 0.05)
                    .padding(.horizontal, 8)
                HStack {
                    Text("小")
                    Spacer()
                    Text("大")
                }
                .font(theme.font(9.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            }
            settingsRow("字体粗细") {
                Picker("", selection: Binding(
                    get: { theme.weightName },
                    set: {
                        theme.weightName = $0
                        applyThemeChange()
                    }
                )) {
                    ForEach(FontTheme.weightOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
                .frame(width: 230)
            }
        }
    }

    // MARK: 倒计时
    private var countdownSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsRow("添加生日 / 纪念日") {
                settingsButton("添加…") { onCommand("addCountdown") }
            }
            if !customs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(customs) { c in
                        countdownRow(c)
                    }
                    Text("点击条目可修改名称与日期")
                        .font(theme.font(9.5))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 4)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text("内置节日一览")
                    .font(theme.font(11).weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(CountdownService.events().enumerated()), id: \.offset) { _, e in
                    Text(e.menuText)
                        .font(theme.font(10.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 自定义倒计时行：整行可点（编辑名称与日期），悬停高亮，右侧铅笔/删除
    private func countdownRow(_ c: CountdownService.Custom) -> some View {
        let hover = hoveredCountdownID == c.id
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name)
                    .font(theme.font(11.5))
                Text(c.isLunar ? "农历 \(c.month)/\(c.day)" : "公历 \(c.month)/\(c.day)")
                    .font(theme.font(9.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Button {
                editCountdown(c)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 10))
                    .foregroundStyle(hover ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                CountdownService.customs = customs.filter { $0.id != c.id }
                customs = CountdownService.customs
            } label: {
                Image(systemName: "minus.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(hover ? AnyShapeStyle(Color.red) : AnyShapeStyle(.tertiary))
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hover ? 0.05 : 0))
        )
        .contentShape(Rectangle())
        .onTapGesture { editCountdown(c) }
        .onHover { hoveredCountdownID = $0 ? c.id : (hoveredCountdownID == c.id ? nil : hoveredCountdownID) }
    }

    @State private var hoveredCountdownID: UUID?

    /// 编辑自定义倒计时：两步弹窗改名称与日期（保留原位置）
    private func editCountdown(_ c: CountdownService.Custom) {
        let defaultDate = "\(c.isLunar ? "农历" : "")\(c.month)/\(c.day)"
        guard let name = inputAlert(title: "修改名称",
                                    message: "节日或人物称呼",
                                    defaultValue: c.name)?
            .trimmingCharacters(in: .whitespaces), !name.isEmpty else { return }
        guard let dateText = inputAlert(title: "修改日期 —— \(name)",
                                        message: "公历填 8/15；农历生日填 农历8/15",
                                        defaultValue: defaultDate)?
            .trimmingCharacters(in: .whitespaces) else { return }
        guard let (m, d, lunar) = CountdownService.parseDateInput(dateText) else {
            let a = NSAlert()
            a.messageText = "日期没看懂：应为 8/15 或 农历8/15"
            a.alertStyle = .warning
            a.addButton(withTitle: "知道了")
            a.runModal()
            return
        }
        var list = CountdownService.customs
        if let idx = list.firstIndex(where: { $0.id == c.id }) {
            list[idx] = CountdownService.Custom(id: c.id, name: name, month: m, day: d, isLunar: lunar)
            CountdownService.customs = list
            customs = list
        }
    }
}

final class DeckPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// 接管点击语义的宿主视图：面板隐藏后不会自动消失（hidesOnDeactivate=false，
/// 为了表情选择器等系统面板），用户切到别的 App 再点回面板时，App 已失焦——
/// 默认行为下第一次点击只用来「激活窗口」、不传给按钮（表现为点了待办圈圈没反应）。
/// acceptsFirstMouse=true 让首次点击直达按钮，与激活解耦。
final class DeckHostingView: NSHostingView<LauncherView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: DeckPanel!
    private var hostingView: DeckHostingView!
    private var eventMonitor: Any?
    private var keyMonitor: Any?

    /// 面板净尺寸（内容实测）。呼出动画以它为基准，而不读 panel.frame——
    /// 收起动画会把 frame 停在缩回的位置，拿它当基准会每次呼出缩水一圈
    private var panelSize = NSSize(width: 710, height: 360)

    /// 面板显示状态直接以窗口可见性为准，不再自维护
    private var isPanelVisible: Bool { panel != nil && panel.isVisible }

    func applicationDidFinishLaunching(_ notification: Notification) {
        CloudTexture.warm()
        // v43：bundle id 从 com.appdeck.launcher 变更为 launcher2（重置提醒事项授权状态，
        // 被拒过的记录绑定在旧 id 上），把旧域的全部设置整体搬过来
        if UserDefaults.standard.object(forKey: "migratedFromLauncher1") == nil {
            if let old = UserDefaults(suiteName: "com.appdeck.launcher") {
                for (key, value) in old.dictionaryRepresentation() {
                    UserDefaults.standard.set(value, forKey: key)
                }
            }
            UserDefaults.standard.set(true, forKey: "migratedFromLauncher1")
        }
        // 一次性迁移：v17 起补了 Info.plist，bundle id 从「无」变为 com.appdeck.launcher，
        // UserDefaults 域随之变化，把旧域（AppDeck.plist）里的设置搬过来
        if UserDefaults.standard.object(forKey: "hotKeyPreset") == nil {
            let old = UserDefaults(suiteName: "AppDeck")
            if let v = old?.string(forKey: "hotKeyPreset") {
                UserDefaults.standard.set(v, forKey: "hotKeyPreset")
            }
            if let v = old?.string(forKey: "panelMode") {
                UserDefaults.standard.set(v, forKey: "panelMode")
            }
        }
        // 一次性迁移：旧版存的是预设枚举名，换成可录制的组合。
        // 用独立标记而不是「hotKeyCombo 是否存在」判断——否则用户把快捷键关掉后，
        // 下次启动又会把旧预设迁回来
        if UserDefaults.standard.object(forKey: "migratedHotKeyCombo") == nil {
            UserDefaults.standard.set(true, forKey: "migratedHotKeyCombo")
            if let raw = UserDefaults.standard.string(forKey: "hotKeyPreset") {
                let map: [String: HotKeyCombo] = [
                    "commandSpace": .init(keyCode: 49, carbonModifiers: 0x0100, label: "⌘ Space"),
                    "optionSpace":  .init(keyCode: 49, carbonModifiers: 0x0800, label: "⌥ Space"),
                    "commandK":     .init(keyCode: 40, carbonModifiers: 0x0100, label: "⌘ K"),
                    "controlSpace": .init(keyCode: 49, carbonModifiers: 0x1000, label: "⌃ Space"),
                    "shiftSpace":   .init(keyCode: 49, carbonModifiers: 0x0200, label: "⇧ Space"),
                ]
                HotKeyManager.shared.save(map[raw])  // off / 未知 → nil（关闭）
            }
            UserDefaults.standard.removeObject(forKey: "hotKeyPreset")
        }
        // 自愈：开机启动开关开启时，系统登录项里的 AppDeck 属于重复渠道，移除之；
        // 开关关闭时不清理——那可能是用户在系统设置里手动配的替代渠道
        if FileManager.default.fileExists(atPath: launchAgentPath) {
            removeExternalLoginItem()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "square.grid.3x3.fill",
                                   accessibilityDescription: "AppDeck")
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        let hosting = DeckHostingView(rootView: LauncherView())
        hostingView = hosting
        var size = hosting.fittingSize
        size.width = max(size.width, panelWidth)
        size.height = max(size.height, 360)
        panelSize = size
        panel = DeckPanel(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.borderless],
                          backing: .buffered,
                          defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 天空背景是暗的：面板固定用深色外观，文字/控件（含 NSSearchField）统一走浅色
        panel.appearance = NSAppearance(named: .darkAqua)
        // 原生窗口阴影：靠内容层自己的圆角裁剪让阴影跟着圆角走（见下方 container 的 layer）
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        // .floating(3)：低于系统弹窗(modalPanel=8)，否则「新建分组」等弹窗会被面板压住
        panel.level = .floating
        // 表情选择器等系统面板会让 App 失焦；不要因此自动隐藏（面板外点击有全局监听兜底）
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none // 弹出/收起动画自己做（默认的太生硬）
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // 液态玻璃改在窗口层做：macOS 26 的 SwiftUI .glassEffect 会把内容重宿主进玻璃层，
        // 吞掉内部的 .onDrag/.onDrop（拖拽加入常用行/分组因此失灵，Apple 论坛已确认同类问题）。
        // AppKit 的 NSGlassEffectView 同理——一旦把 SwiftUI 内容挂进 glass.contentView，
        // 拖拽会话就再也起不来。所以玻璃只当背景层，内容作为兄弟视图叠在它上面。
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        // 窗口层不再垫 NSGlassEffectView：天空已经是不透明整块背景，玻璃完全被盖住，
        // 只会在四个圆角外漏出方形边角（它的圆角裁剪对自身材质采样不生效）
        container.addSubview(hosting)
        // 内容层裁成圆角：原生窗口阴影按内容形状生成，裁了圆角阴影才不会是直角矩形
        container.wantsLayer = true
        container.layer?.cornerRadius = 21
        container.layer?.masksToBounds = true
        panel.contentView = container

        // 点击面板外的任何地方 → 关闭
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if let self = self, self.isPanelVisible,
               !SettingsWindowController.shared.isVisible {
                self.hidePanel()
            }
        }
        // SwiftUI 侧点击图标启动后立即收起面板（launch() 发通知，这里执行淡出收起）
        NotificationCenter.default.addObserver(
            forName: Notification.Name("AppDeckHidePanel"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.hidePanel()
        }
        // Esc 关闭面板（系统弹窗模态期间不拦截，避免影响 NSAlert 的取消键）
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self, ev.keyCode == 53, NSApp.modalWindow == nil,
                  !HotKeyRecorder.isRecording else { return ev }   // 录制中的 Esc 归录制器
            // Esc：面板和设置窗口一起收（之前只收面板，设置窗口得手动叉掉）
            if SettingsWindowController.shared.isVisible { SettingsWindowController.shared.close() }
            if self.isPanelVisible { self.hidePanel() }
            return nil
        }

        HotKeyManager.shared.onTrigger = { [weak self] in
            self?.toggleFromHotKey()
        }
        // 字体调整后面板高度跟随内容，避免大字号被裁掉
        NotificationCenter.default.addObserver(
            forName: Notification.Name("AppDeckPanelResize"), object: nil, queue: .main
        ) { [weak self] note in
            self?.schedulePanelResize(explicitHeight: note.object as? CGFloat)
        }
        if let combo = HotKeyManager.shared.current, !HotKeyManager.shared.register(combo) {
            print("[AppDeck] 快捷键 \(combo.label) 注册失败，可能已被系统或其它应用占用")
        }

        // 诊断模式（默认关闭）：APPDECK_AUTOSHOW=1 启动时自动弹出面板并打印几何。
        // 仅用于开发自检（终端直接跑二进制 + 抓 stdout），正常使用不受影响。
        if ProcessInfo.processInfo.environment["APPDECK_AUTOSHOW"] == "1" {
            setvbuf(stdout, nil, _IONBF, 0) // 无缓冲，避免重定向时 print 丢失
            for (i, s) in NSScreen.screens.enumerated() {
                print("[AppDeck] screen#\(i) frame=\(s.frame) visible=\(s.visibleFrame) "
                      + "leftEar=\(s.auxiliaryTopLeftArea ?? .zero) rightEar=\(s.auxiliaryTopRightArea ?? .zero)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                NSApp.activate(ignoringOtherApps: true)
                self.showPanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    print("[AppDeck] panel=\(self.panel.frame) visible=\(self.panel.isVisible)")
                    // 诊断快照：面板自绘成 PNG（无需屏幕录制权限），验证渲染结果用
                    self.panel.makeKeyAndOrderFront(nil)
                    if let contentView = self.panel.contentView,
                       let rep = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) {
                        contentView.cacheDisplay(in: contentView.bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: "/tmp/appdeck-panel.png"))
                            print("[AppDeck] panel snapshot written")
                        }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25.0) { exit(0) }
            // 点击链路诊断：向待办圆圈列发合成点击（走真实窗口服务器链路），
            // 逐点先 hitTest 探针再看按钮是否收到，用于定位「看得见点不了」卡在哪一层
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                // 面板可能已被普通窗口埋没：先置顶再扫描，否则合成点击会点到覆盖窗口上
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
                usleep(300_000)
                let f = panel.frame
                let h = f.height
                let scrH = NSScreen.screens.first?.frame.height ?? 900
                let relX: CGFloat = 39   // 待办圆圈列中心（面板相对）
                let bounds = self.hostingView?.bounds
                let todoCount = RemindersStore.latest?.items.count ?? -1
                RemindersStore.log("[诊断] 面板=\(Int(f.width))x\(Int(h)) hosting.bounds=\(bounds.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil") 待办数=\(todoCount) 授权=\(RemindersStore.latest?.authorized ?? false)")
                // 枚举与面板底部区域重叠的其它窗口：透明悬浮窗（输入法/截图/HUD 类）
                // 叠在待办区会吃掉真实点击，而 hitTest 完全看不出——「看得见点不了」经典元凶
                if let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                    let panelBottomCG = CGRect(x: f.minX, y: scrH - f.maxY, width: f.width, height: min(230, h))
                    for w in list {
                        guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                              let bw = b["Width"], let bh = b["Height"] else { continue }
                        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: bw, height: bh)
                        let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
                        if r.intersects(panelBottomCG), bw < 3000, owner != "AppDeck" {
                            let name = w[kCGWindowName as String] as? String ?? "?"
                            let layer = w[kCGWindowLayer as String] as? Int ?? -1
                            let alpha = w[kCGWindowAlpha as String] as? Double ?? -1
                            RemindersStore.log("[诊断] 重叠窗: \(owner) '\(name)' layer=\(layer) alpha=\(alpha) bounds=(\(Int(r.minX)),\(Int(r.minY))) \(Int(r.width))x\(Int(r.height))")
                        }
                    }
                }
                RemindersStore.log("[诊断] 开始点击扫描 x=+\(Int(relX))")
                for relY in stride(from: h - 10, through: max(10, h - 230), by: -6) {
                    let winPt = NSPoint(x: relX, y: CGFloat(relY))
                    var hitDesc = "no-hosting"
                    if let hv = self.hostingView {
                        let hit = hv.hitTest(hv.convert(winPt, from: nil))
                        hitDesc = hit.map { String(describing: type(of: $0)) } ?? "nil"
                    }
                    let cgPt = CGPoint(x: f.minX + relX, y: scrH - (f.minY + CGFloat(relY)))
                    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                            mouseCursorPosition: cgPt, mouseButton: .left)?.post(tap: .cghidEventTap)
                    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                            mouseCursorPosition: cgPt, mouseButton: .left)?.post(tap: .cghidEventTap)
                    RemindersStore.log("[诊断] y=+\(Int(relY)) hitTest=\(hitDesc)")
                    usleep(160_000)
                }
                RemindersStore.log("[诊断] 点击扫描结束")
            }
        }
    }

    // MARK: 打开 / 关闭

    func applicationWillTerminate(_ notification: Notification) {
        Store.live?.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !isPanelVisible {
            showPanel()
        }
        return true
    }

    /// 快捷键/图标共用的呼出语义：面板永远到「鼠标所在屏」——
    /// 没开 → 打开；开着但在别的屏 → 搬过来；开着且就在鼠标屏 → 收起。
    /// 修复：面板遗留在另一块屏时，旧 toggle 会把它「收起」（用户视角＝没反应）
    private func smartToggle() {
        // 设置窗口是面板的附属：呼出/收起面板时它跟着一起收，
        // 否则收起面板后设置窗口还孤零零挂在桌面上
        if SettingsWindowController.shared.isVisible { SettingsWindowController.shared.close() }
        let mouseScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        if isPanelVisible, let ms = mouseScreen, let p = panel, p.screen != ms {
            // 面板遗留在别的屏：搬到你所在屏（showPanel 自带定位与显示）
            logLaunch("[hotkey] 面板遗留在 \(p.screen?.localizedName ?? "?") → 搬到 \(ms.localizedName)")
            showPanel()
            return
        }
        if isPanelVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        smartToggle()
    }

    private func toggleFromHotKey() {
        smartToggle()
        logLaunch("[hotkey] toggle @\(Date()) 鼠标屏=\(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.localizedName ?? "?") 面板可见=\(isPanelVisible)")
    }

    /// 固定弹出显示器：panelDisplay 存的是屏名；空 = 跟随状态按钮所在屏（旧行为）
    private func fixedDisplayScreen() -> NSScreen? {
        let saved = UserDefaults.standard.string(forKey: "panelDisplay") ?? ""
        guard !saved.isEmpty else { return nil }
        return NSScreen.screens.first { $0.localizedName == saved }
    }

    /// 面板高度桥：SwiftUI 实测内容高度 → 防抖后异步重设面板。
    /// 必须防抖 + 跳出布局事务：setFrame 若在 SwiftUI 布局事务内同步执行，
    /// 会重入布局引发 AppKit Update Constraints 风暴（面板高度指数膨胀直至崩溃）
    private var pendingResizeWorkItem: DispatchWorkItem?

    private func schedulePanelResize(explicitHeight: CGFloat?) {
        pendingResizeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.resizePanelForTheme(explicitHeight: explicitHeight)
        }
        pendingResizeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
    }

    /// 字体大小/粗细调整后，面板高度跟着内容走；顶边保持不动，水平位置按当前模式重算
    /// explicitHeight：SwiftUI 实测的内容高度（GeometryReader 桥），有值时优先于 fittingSize
    private func resizePanelForTheme(explicitHeight: CGFloat? = nil) {
        guard let panel, let hostingView else { return }
        let fit = hostingView.fittingSize
        let newWidth = max(fit.width, panelWidth)
        var newHeight = max(fit.height, 360)
        if let h = explicitHeight, h > 100 { newHeight = max(h, 360) }
        var frame = panel.frame
        // 容差 2.5pt：内容高度与面板高度间的亚点级测量噪声（每轮 ±1pt）不触发重设——
        // 否则桥路会以每轮 +1pt 的速度无限棘轮，把面板撑爆直至 AppKit 强制终止
        guard abs(frame.width - newWidth) > 2.5 || abs(frame.height - newHeight) > 2.5 else { return }
        let topY = frame.maxY      // 高度变化顶边不动：内容向下生长，视觉锚点稳定
        frame.size = NSSize(width: newWidth, height: newHeight)
        frame.origin.y = topY - newHeight
        // 生长后的底边不得越过 Dock（可视区下缘 + 8pt），顶边不得顶穿菜单栏——
        // 待办列表一多面板变高，此前按中心保持不动，底边会一路长进 Dock 里
        if let s = panel.screen ?? fixedDisplayScreen() ?? NSScreen.main {
            let vf = s.visibleFrame
            if frame.minY < vf.minY + 8 { frame.origin.y = vf.minY + 8 }
            if frame.maxY > vf.maxY - 4 { frame.origin.y = vf.maxY - 4 - newHeight }
        }
        panelSize = frame.size
        // 水平位置：固定屏模式重新居中；跟随模式保持原位（宽度不变所以无影响）
        if let s = fixedDisplayScreen() {
            frame.origin.x = s.visibleFrame.midX - newWidth / 2
        }
        panel.setFrame(frame, display: true)
    }

    /// 面板应有状态——防止快速连点时，收起动画的完成回调把刚弹出的面板误关
    private var wantsVisible = false

    private func hidePanel() {
        wantsVisible = false
        guard panel.isVisible else { return }
        // 收起：呼出的逆动作——缩小一点 + 向上飘回（来向是上方），easeIn 加速离场。
        // 比单纯淡出有「归位」感；0.16s 依旧快到不拖泥带水
        let container = panel.contentView
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            guard !self.wantsVisible else { return } // 已重新弹出，别关
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            container?.layer?.removeAnimation(forKey: "pop")
            NotificationCenter.default.post(name: Notification.Name("AppDeckPanelHidden"), object: nil)
        })
        // 缩放走内容层变换而不是改窗口 frame：改 frame 会让 SwiftUI 每帧重排整棵视图树
        let out = CABasicAnimation(keyPath: "transform")
        out.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        out.toValue = NSValue(caTransform3D: Self.popTransform(scale: 0.98, lift: 8))
        out.duration = 0.16
        out.timingFunction = CAMediaTimingFunction(name: .easeIn)
        container?.layer?.add(out, forKey: "pop")
    }

    /// 呼出/收起的起始姿态：以内容中心为锚点缩放 + 上移 lift
    private static func popTransform(scale: CGFloat, lift: CGFloat) -> CATransform3D {
        CATransform3DConcat(CATransform3DMakeTranslation(0, lift, 0),
                            CATransform3DMakeScale(scale, scale, 1))
    }

    /// 自主定位：位置完全由我们自己计算，不再经过 NSPopover。
    /// 顶边 = 状态按钮下缘 - 8pt，同时绝不超过「菜单栏底边」（visibleFrame.maxY），
    /// 从根源上杜绝「面板顶边高出屏幕、被菜单栏/刘海吞掉」的问题。
    private func showPanel() {
        wantsVisible = true
        guard let button = statusItem.button, let btnWindow = button.window else { return }

        // 目标屏：固定了显示器就弹到那块屏（多屏用户避免弹在外接屏上看不见）
        let fixedScreen = fixedDisplayScreen()
        // 跟随模式的目标屏：鼠标光标当前所在的屏——移动到目标屏直接按快捷键即可呼出，
        // 不需要先点一下激活该屏（此前跟状态图标的屏走，而它跟着「最近点击」变化，
        // 表现为鼠标过去了面板却弹在另一块屏，实测被否）
        let mouseLocation = NSEvent.mouseLocation
        let screen = fixedScreen
            ?? NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? btnWindow.screen
            ?? NSScreen.main
        let btnFrame = btnWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let width = panelSize.width
        let height = panelSize.height

        var x: CGFloat
        if let s = fixedScreen {
            // 固定屏：水平居中到该屏，与状态按钮位置无关
            x = s.visibleFrame.midX - width / 2
        } else {
            // 跟随模式：打开在状态图标所在的屏、水平居中于该屏——
            // 「贴图标正下方」在图标位于菜单栏右端时会把面板怼到屏幕边上（实测被否）
            if let s = screen {
                x = s.visibleFrame.midX - width / 2
            } else {
                x = btnFrame.midX - width / 2
            }
            // 「从刘海展开」模式：内建刘海屏上居中到刘海正下方（灵动岛感）
            if PanelMode.current == .notchExpand, let s = screen {
                let l = s.auxiliaryTopLeftArea ?? .zero
                let r = s.auxiliaryTopRightArea ?? .zero
                if l.width > 1 && r.width > 1 {
                    x = ((s.frame.minX + l.width) + (s.frame.maxX - r.width)) / 2 - width / 2
                }
            }
        }
        if let s = screen {
            x = min(max(x, s.frame.minX + 8), s.frame.maxX - width - 8)
        }

        // 垂直位置：顶边锚在菜单栏下方约 8% 可视高度（Spotlight 手感，不沉底），
        // 高内容时底边最多下探到 Dock 上缘 8pt——宁可贴近菜单栏也不被 Dock 吞掉
        var y: CGFloat = 8
        if let s = screen {
            let vf = s.visibleFrame
            y = max(vf.minY + 8, vf.maxY - vf.height * 0.08 - height)
        }
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 弹出：96.5% 尺寸 + 上方 10pt 轻落 + 渐显。纯 ease-out 无过冲——
        // 奢侈品的动效是「重而稳」：0.32s 落定，不弹。
        // 窗口直接落在最终尺寸，缩放由内容层变换完成：改窗口 frame 会让 SwiftUI
        // 每帧重新测量整棵视图树（0.32s ≈ 20 次全量布局），变换只是合成器的工作
        let container = panel.contentView
        panel.alphaValue = 0
        container?.layer?.transform = CATransform3DIdentity
        let timing = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.32
            ctx.timingFunction = timing
            panel.animator().alphaValue = 1
        })
        let pop = CABasicAnimation(keyPath: "transform")
        pop.fromValue = NSValue(caTransform3D: Self.popTransform(scale: 0.965, lift: 10))
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pop.duration = 0.32
        pop.timingFunction = timing
        container?.layer?.add(pop, forKey: "pop")
        // 通知异步派发：观察者里有重扫、刷新运行中集合、拉待办这些活，
        // 同步跑会把面板的首帧往后挤
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("AppDeckPanelShown"), object: nil)
        }
        if GridDebug.enabled { print("[AppDeck] showPanel btn=\(btnFrame) -> panel=\(panel.frame)") }
    }
}

// MARK: - 入口

/// 快捷键注册失败的统一弹窗。
/// 移除外部注册的经典登录项（Dock 右键「登录时打开」或系统设置里手动添加的那条）。
/// app 的开机启动开关只管 launchAgentPath 指向的 LaunchAgent；系统登录项是重复渠道——
/// LaunchAgent 直接执行二进制，不走 Launch Services 的「同 app 只开一次」去重，
/// 两条同时生效重启就会双开（菜单栏出现两个 AppDeck）。
/// LSSharedFileList 一族 API 自 10.11 起标了 deprecated，但仍是无需 TCC 授权就能
/// 增删登录项的通道，留作 SMAppService 管不到旧式注册时的兜底。
func removeExternalLoginItem() {
    try? SMAppService.mainApp.unregister()
    guard let list = LSSharedFileListCreate(nil, kLSSharedFileListSessionLoginItems.takeUnretainedValue(), nil)?.takeRetainedValue(),
          let snapshot = LSSharedFileListCopySnapshot(list, nil)?.takeRetainedValue()
              as? [LSSharedFileListItem] else { return }
    for item in snapshot {
        guard let resolved = LSSharedFileListItemCopyResolvedURL(
                  item,
                  UInt32(kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes),
                  nil)?.takeRetainedValue() else { continue }
        let url = resolved as URL
        // 不限于指向当前安装路径的条目：搬迁安装位置后残留的旧 AppDeck.app 登录项同样会双开
        if url.standardizedFileURL.lastPathComponent == "AppDeck.app" {
            LSSharedFileListItemRemove(list, item)
        }
    }
}

// 单实例保护：抢不到锁说明已有实例（登录项残留等场景双开时，后来者直接退出）。
// flock 是内核锁，进程崩溃内核自动释放，不会残留死锁；fd 故意不 close，锁持有到进程退出。
// 锁文件按 bundle id 区分：swift run 的裸二进制没有 bundle id，不参与互斥，
// 开发实例可以和 /Applications 正式包并存。
if let bundleId = Bundle.main.bundleIdentifier {
    let lockDir = NSHomeDirectory() + "/Library/Application Support/AppDeck"
    try? FileManager.default.createDirectory(atPath: lockDir, withIntermediateDirectories: true)
    let fd = open(lockDir + "/instance-" + bundleId + ".lock", O_CREAT | O_RDWR, 0o644)
    if fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0 {
        fputs("AppDeck 已有实例在运行，本次启动退出\n", stderr)
        exit(0)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
