import AppKit
import Combine
import SwiftUI

/// Shared state for the sessions sidebar.
///
/// Model: a Ghostty tab owns a *group* of Zellij sessions that share a base name. The
/// first is "monza", the next "monza-2", "monza-3", and so on. The tab shows one of them
/// at a time; the file `~/.config/ghostty/zellij-names/<surface uuid>` records which, so a
/// relaunch restores the same one. Sessions whose base matches no open tab are "detached".
final class SessionSidebarModel: NSObject, ObservableObject {
    static let shared = SessionSidebarModel()

    /// Width of the sidebar when shown.
    static let width: CGFloat = 196

    private static let defaultsKey = "SessionSidebarVisible"
    private static let zellij = "/opt/homebrew/bin/zellij"
    private static let namesDir = NSString(string: "~/.config/ghostty/zellij-names").expandingTildeInPath

    /// Whether the sidebar is shown. Remembered across launches; shown on first run.
    @Published var isVisible: Bool {
        didSet {
            UserDefaults.standard.set(isVisible, forKey: Self.defaultsKey)
            if isVisible { startPolling() } else { stopPolling() }
        }
    }

    /// Every running or resurrectable Zellij session, in Zellij's order.
    @Published private(set) var sessions: [String] = []

    /// Bumped whenever a tab's current session changes, so views re-read the name files.
    @Published private(set) var revision = 0

    /// Surface IDs of the tabs in each window, so sessions that belong to an open tab are
    /// never listed as detached.
    private var tabsByWindow: [ObjectIdentifier: [UUID]] = [:]
    private var timer: Timer?
    private let queue = DispatchQueue(label: "ghostty.session-sidebar", qos: .utility)

    override init() {
        let stored = UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool
        isVisible = stored ?? true
        super.init()
        if isVisible { startPolling() }
    }

    // MARK: Names

    /// "monza-2" -> "monza". A name without a numeric suffix is its own base.
    static func baseName(_ session: String) -> String {
        guard let range = session.range(of: "-[0-9]+$", options: .regularExpression) else { return session }
        return String(session[..<range.lowerBound])
    }

    /// "monza-2" -> "Monza": the tab name shown in pills and the sidebar.
    static func tabName(for session: String) -> String {
        let base = baseName(session)
        return String(base.prefix(1)).uppercased() + String(base.dropFirst())
    }

    /// "Session 1" for the base name itself, "Session N" for "base-N".
    static func label(for session: String) -> String {
        let base = baseName(session)
        if session == base { return "Session 1" }
        return "Session " + session.dropFirst(base.count + 1)
    }

    /// The session a tab is showing, from its name file.
    func currentSession(for surface: UUID?) -> String? {
        guard let surface else { return nil }
        let path = Self.namesDir + "/" + surface.uuidString
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func setCurrentSession(_ name: String, for surface: UUID?) {
        guard let surface else { return }
        try? FileManager.default.createDirectory(atPath: Self.namesDir, withIntermediateDirectories: true)
        try? (name + "\n").write(toFile: Self.namesDir + "/" + surface.uuidString,
                                 atomically: true, encoding: .utf8)
    }

    /// Sessions that no open tab owns.
    var detached: [String] {
        var bases = Set<String>()
        for surfaces in tabsByWindow.values {
            for surface in surfaces {
                if let current = currentSession(for: surface) { bases.insert(Self.baseName(current)) }
            }
        }
        return sessions.filter { !bases.contains(Self.baseName($0)) }
    }

    /// Whether the tab showing `surface` has more than one session in its group.
    func hasSeveralSessions(for surface: UUID?) -> Bool {
        guard let current = currentSession(for: surface) else { return false }
        return group(of: current).count > 1
    }

    /// How many sessions the tab showing `surface` has (0 when it has no session record).
    func sessionCount(for surface: UUID?) -> Int {
        guard let current = currentSession(for: surface) else { return 0 }
        return group(of: current).count
    }

    /// The number of the session `surface` is showing: 1 for "monza", 2 for "monza-2".
    func sessionPosition(for surface: UUID?) -> Int? {
        guard let current = currentSession(for: surface) else { return nil }
        let base = Self.baseName(current)
        if current == base { return 1 }
        return Int(current.dropFirst(base.count + 1))
    }

    /// The sessions in a tab's group, in order, always including the one it is showing.
    func group(of current: String) -> [String] {
        let base = Self.baseName(current)
        var members = sessions.filter { Self.baseName($0) == base }
        if !members.contains(current) { members.append(current) }
        return members
    }

    // MARK: Actions

    @objc func toggleFromMenu(_ sender: Any?) {
        isVisible.toggle()
    }

    /// Called by each window with the surfaces of its tabs.
    func updateTabs(_ surfaces: [UUID], from owner: AnyObject) {
        let key = ObjectIdentifier(owner)
        guard tabsByWindow[key] != surfaces else { return }
        tabsByWindow[key] = surfaces
        objectWillChange.send()
        refresh()
    }

    /// Forget a window's tabs when it goes away.
    func removeOwner(_ owner: AnyObject) {
        tabsByWindow[ObjectIdentifier(owner)] = nil
    }

    /// Point a tab at another session of its group. The tab's Zellij client switches over
    /// without opening a new tab, and the name file keeps relaunch in step.
    func switchSession(from current: String, to target: String, surface: UUID?) {
        guard current != target else { return }
        setCurrentSession(target, for: surface)
        revision += 1
        queue.async { [weak self] in
            _ = Self.run(["--session", current, "action", "switch-session", target])
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    /// Add a new session ("base-N") to a tab's group and switch to it.
    func addSession(to current: String, surface: UUID?) {
        let base = Self.baseName(current)
        let taken = Set(sessions)
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        switchSession(from: current, to: "\(base)-\(n)", surface: surface)
    }

    /// Delete a session (kills it if it is still running).
    func delete(_ name: String) {
        queue.async { [weak self] in
            _ = Self.run(["delete-session", "--force", name])
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    // MARK: Polling

    private func startPolling() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        guard isVisible else { return }
        queue.async { [weak self] in
            guard let output = Self.run(["list-sessions", "--short", "--no-formatting"]) else { return }
            let names = output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            DispatchQueue.main.async {
                guard let self, self.sessions != names else { return }
                self.sessions = names
            }
        }
    }

    // MARK: Zellij

    /// Run the zellij CLI, returning stdout, or nil if it could not be run.
    private static func run(_ arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: zellij) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zellij)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    // MARK: Menu

    /// Add "Toggle Sessions Sidebar" (Cmd+Option+P) to the View menu, once.
    private static var menuInstalled = false
    static func installMenuItemIfNeeded() {
        guard !menuInstalled, let main = NSApp.mainMenu else { return }
        guard let view = main.items.first(where: { $0.title == "View" })?.submenu else { return }
        menuInstalled = true

        let item = NSMenuItem(title: "Toggle Sessions Sidebar",
                              action: #selector(SessionSidebarModel.toggleFromMenu(_:)),
                              keyEquivalent: "p")
        item.keyEquivalentModifierMask = [.command, .option]
        item.target = SessionSidebarModel.shared
        view.addItem(.separator())
        view.addItem(item)
    }
}

/// The sidebar: each tab with its sessions nested below, then sessions no tab owns.
struct SessionSidebarView: View {
    @ObservedObject var tabs: TabSwitcherModel
    @ObservedObject var sidebar: SessionSidebarModel
    let onReopen: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("SESSIONS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button { sidebar.isVisible = false } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Hide sidebar (Cmd+Option+P)")
            }
            .padding(.horizontal, 12)
            // Clear the traffic lights in the transparent titlebar.
            .padding(.top, 36)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tabs.allItems) { item in
                        TabGroupView(tabs: tabs, sidebar: sidebar, item: item)
                    }

                    let detached = sidebar.detached
                    sectionTitle("Detached (\(detached.count))")
                        .padding(.top, 12)
                    if detached.isEmpty {
                        Text("None. Closing a tab keeps its sessions here until you delete them.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 12)
                            .padding(.top, 2)
                    }
                    ForEach(detached, id: \.self) { name in
                        DetachedRow(name: name,
                                    onReopen: { onReopen(name) },
                                    onDelete: { sidebar.delete(name) })
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(width: SessionSidebarModel.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.black.opacity(0.28))
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.bottom, 2)
    }
}

/// One tab: its name, then the sessions in its group ("Session 1", "Session 2", ...).
private struct TabGroupView: View {
    let tabs: TabSwitcherModel
    @ObservedObject var sidebar: SessionSidebarModel
    let item: TabSwitcherModel.Item

    @State private var isHovering = false

    private var currentName: String {
        // `revision` makes this re-read the name file after a switch.
        _ = sidebar.revision
        return sidebar.currentSession(for: item.surfaceID) ?? item.sessionName ?? ""
    }

    var body: some View {
        let current = currentName
        let base = SessionSidebarModel.baseName(current)
        let members = current.isEmpty ? [] : sidebar.group(of: current)
        let title = base.isEmpty ? item.displayTitle : SessionSidebarModel.tabName(for: current)

        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Image(systemName: item.isSelected ? "terminal.fill" : "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(item.isSelected ? Color.green : Color.orange)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(item.isSelected ? 0.95 : 0.75))
                    .lineLimit(1)
                if members.count > 1 {
                    SessionCountBadge(count: members.count)
                }
                Spacer(minLength: 0)
                if isHovering, !current.isEmpty {
                    Button { sidebar.addSession(to: current, surface: item.surfaceID) } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Add a session to this tab")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.white.opacity(isHovering ? 0.08 : (item.isSelected ? 0.05 : 0)))
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .onTapGesture { tabs.select(item) }

            ForEach(members, id: \.self) { member in
                SessionRow(name: member,
                           isCurrent: member == current,
                           isTabSelected: item.isSelected) {
                    tabs.select(item)
                    sidebar.switchSession(from: current, to: member, surface: item.surfaceID)
                }
            }
        }
    }
}

private struct SessionRow: View {
    let name: String
    let isCurrent: Bool
    let isTabSelected: Bool
    let onSelect: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(isCurrent ? (isTabSelected ? Color.green : Color.orange) : Color.secondary.opacity(0.35))
                .frame(width: 6, height: 6)
            Text(SessionSidebarModel.label(for: name))
                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                .foregroundStyle(Color.primary.opacity(isCurrent ? 0.9 : 0.6))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 28)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
        .background(Color.white.opacity(isHovering ? 0.08 : 0))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onSelect)
        .help(name)
    }
}

private struct DetachedRow: View {
    let name: String
    let onReopen: () -> Void
    let onDelete: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "moon.zzz")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(Color.primary.opacity(0.7))
                .lineLimit(1)
            Spacer(minLength: 0)
            if isHovering {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Delete this session")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.white.opacity(isHovering ? 0.08 : 0))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onReopen)
        .contextMenu {
            Button("Open in New Tab", action: onReopen)
            Button("Delete Session", role: .destructive, action: onDelete)
        }
        .help("Click to open in a new tab")
    }
}


/// The panel shown above a tab's pill: that tab's sessions, and a button to add one.
struct TabSessionsPanel: View {
    @ObservedObject var sidebar = SessionSidebarModel.shared
    let item: TabSwitcherModel.Item
    /// Called before a session is switched, so the tab is brought to the front first.
    let onPick: () -> Void

    var body: some View {
        // `revision` makes this re-read the name file after a switch.
        let _ = sidebar.revision
        let current = sidebar.currentSession(for: item.surfaceID) ?? item.sessionName ?? ""
        let members = current.isEmpty ? [] : sidebar.group(of: current)

        VStack(alignment: .leading, spacing: 2) {
            Text(current.isEmpty ? item.displayTitle : SessionSidebarModel.tabName(for: current))
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)

            if members.isEmpty {
                Text("No session yet.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }
            ForEach(members, id: \.self) { member in
                SessionRow(name: member, isCurrent: member == current, isTabSelected: true) {
                    onPick()
                    sidebar.switchSession(from: current, to: member, surface: item.surfaceID)
                }
            }

            if !current.isEmpty {
                Divider().padding(.vertical, 4)
                Button {
                    onPick()
                    sidebar.addSession(to: current, surface: item.surfaceID)
                } label: {
                    Label("Add session", systemImage: "plus")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            } else {
                Spacer().frame(height: 10)
            }
        }
        .frame(width: 180, alignment: .leading)
    }
}


/// Small pill with a number, shown next to a tab that holds several sessions.
struct SessionCountBadge: View {
    let count: Int
    /// Which session the tab is showing ("2" of `count`); nil shows just the total.
    var position: Int? = nil

    var body: some View {
        Text(position.map { "\($0)/\(count)" } ?? "\(count)")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Color.primary.opacity(0.85))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.white.opacity(0.18)))
            .help("\(count) sessions in this tab")
    }
}
