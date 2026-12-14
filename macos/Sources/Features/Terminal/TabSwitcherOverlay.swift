import AppKit
import Combine
import SwiftUI

/// Tracks the native tab group of a window so a lightweight overlay can show every
/// tab and let the user jump between them with a single click. The overlay replaces
/// the native tab bar, which is hidden automatically once a window has multiple tabs.
final class TabSwitcherModel: ObservableObject {
    struct Item: Identifiable, Equatable {
        let id: ObjectIdentifier
        let title: String
        let isSelected: Bool
        weak var window: NSWindow?
        /// Italian city standing in for the multiplexer's session name (see `ItalianCities`).
        var cityName: String?

        /// The surface ID of the tab's terminal. The launch script names the tab's Zellij
        /// session file after it (`~/.config/ghostty/zellij-names/<id>`).
        var surfaceID: UUID?

        /// The Zellij session this tab is attached to, read from a "<session> | <pane>"
        /// window title. Nil when the title has no such prefix (for example a renamed tab).
        var sessionName: String? {
            guard let bar = title.range(of: " | ") else { return nil }
            let prefix = String(title[..<bar.lowerBound])
            guard !prefix.isEmpty, !prefix.contains(where: \.isWhitespace) else { return nil }
            return prefix
        }

        static func == (lhs: Item, rhs: Item) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.isSelected == rhs.isSelected
                && lhs.cityName == rhs.cityName && lhs.surfaceID == rhs.surfaceID
        }

        private static let maxTitleLength = 24

        /// The title as shown in the pill. Long titles are shortened here (rather than
        /// by a flexible SwiftUI frame) so the pill always hugs its text exactly.
        var displayTitle: String {
            if let cityName { return cityName }
            let cleaned = Self.stripMultiplexerPrefix(title)
            if cleaned.isEmpty { return "Terminal" }
            guard cleaned.count > Self.maxTitleLength else { return cleaned }
            return String(cleaned.prefix(Self.maxTitleLength - 1)) + "…"
        }

        /// Zellij titles windows "<session> | <pane>" (for example
        /// "g-EDDCAE2D | Session Manager"). The session name is noise in a pill, so
        /// drop everything up to and including the first " | " when the part before it
        /// is a single word (a session name), keeping the pane title.
        static func stripMultiplexerPrefix(_ title: String) -> String {
            guard let range = title.range(of: " | ") else { return title }
            let prefix = title[..<range.lowerBound]
            guard !prefix.isEmpty, !prefix.contains(where: \.isWhitespace) else { return title }
            return String(title[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
    }

    /// How far (in points) a pill must be dragged upward to detach its tab.
    static let detachDistance: CGFloat = 120

    @Published private(set) var items: [Item] = []

    /// Every tab in the window's group, including when there is only one. `items` is empty
    /// for a single tab (the pill strip hides itself); the sidebar wants the full list.
    @Published private(set) var allItems: [Item] = []

    /// Whether the native tab bar should be shown. The pills replace it, so it is hidden
    /// by default; "Show Tab Bar" in the View menu flips this (see `TerminalWindow.toggleTabBar`).
    static var showsNativeTabBar = false {
        didSet {
            guard oldValue != showsNativeTabBar else { return }
            NotificationCenter.default.post(name: .tabSwitcherNativeTabBarDidChange, object: nil)
        }
    }

    private weak var window: NSWindow?
    private let trigger = PassthroughSubject<Void, Never>()
    private var cancellables = Set<AnyCancellable>()
    private var titleObservers: [ObjectIdentifier: AnyCancellable] = [:]
    private weak var observedGroup: NSWindowTabGroup?
    private var tabBarObservation: NSKeyValueObservation?

    /// Start tracking the tab group that `window` belongs to.
    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        cancellables.removeAll()

        // AppKit takes a few event loop cycles to settle tab group membership
        // after tabs are added, closed, or moved, so we debounce refreshes.
        trigger
            .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                self?.refresh()
                // AppKit can create the tab bar a moment after the tab appears. This only
                // sets state, so it cannot loop.
                for delay in [0.15, 0.4] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.reconcileNativeTabBar()
                    }
                }
            }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        Publishers.MergeMany(
            center.publisher(for: NSWindow.didBecomeKeyNotification),
            center.publisher(for: NSWindow.didBecomeMainNotification),
            center.publisher(for: NSWindow.willCloseNotification),
            center.publisher(for: .tabSwitcherNativeTabBarDidChange)
        )
        .sink { [weak self] _ in self?.trigger.send() }
        .store(in: &cancellables)

        // Don't touch `window.tabGroup` synchronously here: this runs during
        // window creation where materializing the tab group is needlessly slow.
        trigger.send()
    }

    // MARK: Actions

    /// Select a tab and give it keyboard focus.
    func select(_ item: Item) {
        guard let tabWindow = item.window else { return }
        tabWindow.tabGroup?.selectedWindow = tabWindow
        tabWindow.makeKeyAndOrderFront(nil)
    }

    /// Prompt for a new name for the tab.
    func rename(_ item: Item) {
        guard let tabWindow = item.window else { return }
        select(item)

        // The prompt is a sheet, so wait until the tab is the key window.
        DispatchQueue.main.async {
            (tabWindow.windowController as? BaseTerminalController)?.promptTabTitle()
        }
    }

    /// Whether releasing a drag right now should tear the tab off into its own window:
    /// either the pill was dragged well above the strip or the pointer left the window.
    func shouldDetach(dragTranslation: CGSize) -> Bool {
        if dragTranslation.height < -Self.detachDistance { return true }
        guard let window else { return false }
        return !window.frame.contains(NSEvent.mouseLocation)
    }

    /// Move the tab into its own window, placed under `point` (screen coordinates).
    func detach(_ item: Item, at point: NSPoint) {
        guard let tabWindow = item.window,
              let group = tabWindow.tabGroup,
              group.windows.count > 1 else { return }

        tabWindow.moveTabToNewWindow(nil)

        // The new window starts exactly where the old group was, so move it to the
        // pointer, keeping it on screen.
        var frame = tabWindow.frame
        frame.origin = NSPoint(x: point.x - frame.width / 2, y: point.y - frame.height + 24)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        }
        tabWindow.setFrame(frame, display: true)
        tabWindow.makeKeyAndOrderFront(nil)
    }

    // MARK: Refresh

    private func refresh() {
        refreshAllItems()
        guard let window, let tabGroup = window.tabGroup, tabGroup.windows.count > 1 else {
            if !items.isEmpty { items = [] }
            tabBarObservation = nil
            observedGroup = nil
            return
        }

        observeTabBar(of: tabGroup)
        reconcileNativeTabBar()

        let selected = tabGroup.selectedWindow
        var usedCities = Set<String>()
        let newItems = tabGroup.windows.map { tabWindow -> Item in
            Item(id: ObjectIdentifier(tabWindow),
                 title: tabWindow.title,
                 isSelected: tabWindow === selected,
                 window: tabWindow,
                 cityName: ItalianCities.name(forTitle: tabWindow.title, avoiding: &usedCities),
                 surfaceID: (tabWindow.windowController as? BaseTerminalController)?.focusedSurface?.id)
        }

        // Keep titles live by observing each tab's window title.
        let ids = Set(newItems.map(\.id))
        titleObservers = titleObservers.filter { ids.contains($0.key) }
        for tabWindow in tabGroup.windows where titleObservers[ObjectIdentifier(tabWindow)] == nil {
            titleObservers[ObjectIdentifier(tabWindow)] = tabWindow
                .publisher(for: \.title, options: [.new])
                .sink { [weak self] _ in self?.trigger.send() }
        }

        if newItems != items { items = newItems }
    }

    private func refreshAllItems() {
        guard let window else { return }
        let windows = window.tabGroup?.windows ?? [window]
        let selected = window.tabGroup?.selectedWindow ?? window
        var usedCities = Set<String>()
        let list = windows.map { tabWindow -> Item in
            Item(id: ObjectIdentifier(tabWindow),
                 title: tabWindow.title,
                 isSelected: tabWindow === selected,
                 window: tabWindow,
                 cityName: ItalianCities.name(forTitle: tabWindow.title, avoiding: &usedCities),
                 surfaceID: (tabWindow.windowController as? BaseTerminalController)?.focusedSurface?.id)
        }
        if list != allItems { allItems = list }

        // Keep titles live (including single-tab windows) and drop observers of closed tabs.
        let ids = Set(windows.map { ObjectIdentifier($0) })
        titleObservers = titleObservers.filter { ids.contains($0.key) }
        for tabWindow in windows where titleObservers[ObjectIdentifier(tabWindow)] == nil {
            titleObservers[ObjectIdentifier(tabWindow)] = tabWindow
                .publisher(for: \.title, options: [.new])
                .sink { [weak self] _ in self?.trigger.send() }
        }
    }

    /// Watch for AppKit showing the native tab bar (it does so when a second tab is
    /// added) so we can hide it right away instead of waiting for the next refresh.
    private func observeTabBar(of group: NSWindowTabGroup) {
        guard observedGroup !== group else { return }
        observedGroup = group
        tabBarObservation = group.observe(\.isTabBarVisible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.reconcileNativeTabBar() }
        }
    }

    /// Make the native tab bar match `showsNativeTabBar`. AppKit shows it whenever a
    /// window gains a second tab, so this runs on every tab group change. It only sets
    /// state (it never toggles), so running it repeatedly is harmless.
    private func reconcileNativeTabBar() {
        guard let window, let group = window.tabGroup, group.windows.count > 1 else { return }
        Self.setNativeTabBar(hidden: !Self.showsNativeTabBar, in: window)
    }

    /// `NSWindow.toggleTabBar` and `isTabBarVisible` don't work for Ghostty's windows on
    /// current macOS, so hide the tab bar directly. It lives in a titlebar accessory;
    /// hiding the accessory (rather than just the bar) also gives its space back to the
    /// terminal.
    private static func setNativeTabBar(hidden: Bool, in window: NSWindow) {
        guard let root = window.contentView?.superview, let bar = tabBarView(in: root) else { return }

        if bar.isHidden != hidden { bar.isHidden = hidden }

        for controller in window.titlebarAccessoryViewControllers where tabBarView(in: controller.view) != nil {
            if controller.isHidden != hidden { controller.isHidden = hidden }
        }
    }

    private static func tabBarView(in view: NSView) -> NSView? {
        if String(describing: type(of: view)) == "NSTabBar" { return view }
        for subview in view.subviews {
            if let found = tabBarView(in: subview) { return found }
        }
        return nil
    }
}

/// A transparent strip pinned to the bottom-left of the terminal. Each tab shows an
/// icon that is green when the tab is selected and orange when it is not.
struct TabSwitcherOverlayView: View {
    /// Height of the strip: a pill (about 22 points) plus the padding around it. The
    /// container leaves this much room below the terminal, so keep it in sync with the
    /// padding in `body`.
    static let stripHeight: CGFloat = 30

    @ObservedObject var model: TabSwitcherModel

    var body: some View {
        if model.items.count > 1 {
            HStack(spacing: 6) {
                ForEach(model.items) { item in
                    TabSwitcherPill(model: model, item: item)
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 6)
            .padding(.leading, 10)
            .padding(.trailing, 8)
        }
    }
}

private struct TabSwitcherPill: View {
    let model: TabSwitcherModel
    let item: TabSwitcherModel.Item

    /// Observed so the pill re-reads its session name after a switch.
    @ObservedObject private var sidebar = SessionSidebarModel.shared

    @State private var showsSessions = false
    @State private var isHovering = false
    @State private var isDragging = false
    @State private var willDetach = false

    private var iconName: String {
        if willDetach { return "arrow.up.right.square" }
        return item.isSelected ? "terminal.fill" : "terminal"
    }

    /// The tab's name from its session record ("Monza"), which stays right even when the
    /// window title has no session prefix. Falls back to the window title.
    private var titleText: String {
        _ = sidebar.revision
        if let session = sidebar.currentSession(for: item.surfaceID) {
            return SessionSidebarModel.tabName(for: session)
        }
        return item.displayTitle
    }

    private var iconColor: Color {
        if willDetach { return .accentColor }
        return item.isSelected ? .green : .orange
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(iconColor)

            Text(titleText)
                .font(.system(size: 11, weight: item.isSelected ? .semibold : .regular))
                .foregroundStyle(Color.primary.opacity(item.isSelected ? 0.9 : 0.6))
                .lineLimit(1)
                .fixedSize()

            let sessionCount: Int = { _ = sidebar.revision; return sidebar.sessionCount(for: item.surfaceID) }()
            if sessionCount > 1 {
                SessionCountBadge(count: sessionCount, position: sidebar.sessionPosition(for: item.surfaceID))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(isHovering || isDragging ? 0.35 : 0.2)))
        .opacity(isDragging ? 0.65 : 1)
        .scaleEffect(isDragging ? 1.06 : 1)
        .contentShape(Capsule())
        .onHover { isHovering = $0 }
        // Select on the first click so switching never waits for a double-click timeout;
        // a second click in quick succession then opens the rename prompt.
        .onTapGesture {
            // A tab with several sessions shows them in a panel; a tab with just one is
            // simply selected.
            if sidebar.hasSeveralSessions(for: item.surfaceID) {
                showsSessions.toggle()
            } else {
                model.select(item)
            }
        }
        .popover(isPresented: $showsSessions, arrowEdge: .top) {
            TabSessionsPanel(item: item) {
                model.select(item)
                showsSessions = false
            }
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.rename(item) })
        .simultaneousGesture(
            DragGesture(minimumDistance: 6)
                .onChanged { value in
                    isDragging = true
                    willDetach = model.shouldDetach(dragTranslation: value.translation)
                }
                .onEnded { value in
                    let detach = model.shouldDetach(dragTranslation: value.translation)
                    isDragging = false
                    willDetach = false
                    if detach { model.detach(item, at: NSEvent.mouseLocation) }
                }
        )
        .contextMenu {
            Button("Rename Tab…") { model.rename(item) }
            if let session = sidebar.currentSession(for: item.surfaceID) {
                Button("Add Session") {
                    model.select(item)
                    sidebar.addSession(to: session, surface: item.surfaceID)
                }
            }
            Button("Move Tab to New Window") { model.detach(item, at: NSEvent.mouseLocation) }
        }
        .help("Click to switch (or show its sessions when it has several), double-click to rename, drag up or out to detach")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(item.isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

extension Notification.Name {
    /// Posted when `TabSwitcherModel.showsNativeTabBar` changes.
    static let tabSwitcherNativeTabBarDidChange = Notification.Name("TabSwitcherNativeTabBarDidChange")
}


/// Zellij names each tab's session "g-<8 hex digits>" and titles the window
/// "<session> | <pane>". The hex name is meaningless to read, so the pills show an
/// Italian city instead, derived from the hex digits so it is the same every time the
/// tab is restored. Two tabs in one window never share a city: the later one steps
/// forward to the next free name.
enum ItalianCities {
    static let names: [String] = [
        "Spoleto", "Perugia", "Assisi", "Orvieto", "Todi", "Gubbio", "Foligno", "Norcia",
        "Roma", "Milano", "Napoli", "Torino", "Palermo", "Genova", "Bologna", "Firenze",
        "Bari", "Catania", "Venezia", "Verona", "Messina", "Padova", "Trieste", "Brescia",
        "Parma", "Taranto", "Modena", "Reggio", "Prato", "Cagliari", "Livorno", "Ravenna",
        "Rimini", "Salerno", "Ferrara", "Sassari", "Latina", "Monza", "Siracusa", "Pescara",
        "Bergamo", "Trento", "Vicenza", "Terni", "Bolzano", "Novara", "Piacenza", "Ancona",
        "Andria", "Arezzo", "Udine", "Cesena", "Lecce", "Pesaro", "Alessandria", "Pisa",
        "Lucca", "Siena", "Como", "Cremona", "Mantova", "Pavia", "Varese", "Lecco",
        "Aosta", "Savona", "Imperia", "Sanremo", "Portofino", "Amalfi", "Sorrento",
        "Capri", "Positano", "Ravello", "Matera", "Potenza", "Cosenza", "Crotone", "Tropea",
        "Taormina", "Cefalu", "Marsala", "Trapani", "Agrigento", "Ragusa", "Noto", "Ortigia",
        "Alghero", "Olbia", "Nuoro", "Oristano", "Urbino", "Macerata", "Ascoli", "Fermo",
        "Teramo", "Chieti", "Sulmona", "Lanciano", "Viterbo", "Tivoli", "Frascati", "Anzio",
        "Gaeta", "Caserta", "Benevento", "Avellino", "Pompei", "Brindisi", "Otranto", "Gallipoli",
        "Ostuni", "Alberobello", "Trani", "Molfetta", "Foggia", "Vieste", "Campobasso", "Isernia",
        "Cortona", "Montepulciano", "Pienza", "Volterra", "Montalcino", "Grosseto", "Massa",
        "Carrara", "Pistoia", "Empoli", "Cuneo", "Asti", "Alba", "Biella", "Ivrea",
        "Belluno", "Treviso", "Rovigo", "Bassano", "Cortina", "Gorizia", "Pordenone", "Merano",
    ]

    /// "g-EDDCAE2D | Session Manager" -> the hex digits "EDDCAE2D", else nil.
    private static func sessionHex(in title: String) -> UInt32? {
        guard title.hasPrefix("g-"), let bar = title.range(of: " | ") else { return nil }
        let hex = title[title.index(title.startIndex, offsetBy: 2)..<bar.lowerBound]
        guard hex.count == 8 else { return nil }
        return UInt32(hex, radix: 16)
    }

    static func name(forTitle title: String, avoiding used: inout Set<String>) -> String? {
        // The session is already named after a city (see zellij-tab.sh): show it as is.
        if let bar = title.range(of: " | "),
           let city = names.first(where: { $0.lowercased() == title[..<bar.lowerBound].lowercased() }) {
            used.insert(city)
            return city
        }
        guard let hex = sessionHex(in: title) else { return nil }
        var index = Int(hex) % names.count
        for _ in 0..<names.count {
            let candidate = names[index]
            if !used.contains(candidate) {
                used.insert(candidate)
                return candidate
            }
            index = (index + 1) % names.count
        }
        return nil
    }
}
