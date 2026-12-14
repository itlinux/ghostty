import AppKit
import Combine
import SwiftUI

/// Use this container to achieve a glass effect at the window level.
/// Modifying `NSThemeFrame` can sometimes be unpredictable.
class TerminalViewContainer: NSView {
    private let terminalView: NSView

    /// Transparent bottom-left tab switcher (only shown when the window has multiple tabs).
    private let tabSwitcherModel = TabSwitcherModel()
    private var tabSwitcherView: NSHostingView<TabSwitcherOverlayView>?
    private var tabSwitcherCancellable: AnyCancellable?

    /// The terminal's bottom edge. It is raised by the tab switcher's height while the
    /// switcher is showing so terminal output never ends up underneath the tab pills.
    private var terminalBottomConstraint: NSLayoutConstraint?

    /// Left sessions sidebar (this window's tabs plus detached Zellij sessions). Shown or
    /// hidden with Cmd+Option+S; the terminal and the tab pills shift right to make room.
    private var sidebarView: NSHostingView<SessionSidebarView>?
    private var terminalLeadingConstraint: NSLayoutConstraint?
    private var tabSwitcherLeadingConstraint: NSLayoutConstraint?
    private var sidebarCancellables = Set<AnyCancellable>()

    /// Background color applied with glass effect
    private(set) var glassEffectView: NSView?
    private var derivedConfig: DerivedConfig?

    var windowThemeFrameView: NSView? {
        window?.contentView?.superview
    }

    var windowCornerRadius: CGFloat? {
        guard let window, window.responds(to: Selector(("_cornerRadius"))) else {
            return nil
        }

        return window.value(forKey: "_cornerRadius") as? CGFloat
    }

    init<Root: View>(@ViewBuilder rootView: () -> Root) {
        self.terminalView = NSHostingView(rootView: rootView())
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The initial content size to use as a fallback before the SwiftUI
    /// view hierarchy has completed layout (i.e. before @FocusedValue
    /// propagates `lastFocusedSurface`). Once the hosting view reports
    /// a valid intrinsic size, this fallback is no longer used.
    var initialContentSize: NSSize?

    override var intrinsicContentSize: NSSize {
        let hostingSize = terminalView.intrinsicContentSize
        // The hosting view returns a valid size once SwiftUI has laid out
        // with the correct idealWidth/idealHeight. Before that (when
        // @FocusedValue hasn't propagated), it returns a tiny default.
        // Fall back to initialContentSize in that case.
        if let initialContentSize,
           hostingSize.width < initialContentSize.width || hostingSize.height < initialContentSize.height {
            return initialContentSize
        }
        return hostingSize
    }

    private func setup() {
        addSubview(terminalView)
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        let bottom = terminalView.bottomAnchor.constraint(equalTo: bottomAnchor)
        terminalBottomConstraint = bottom
        let leading = terminalView.leadingAnchor.constraint(equalTo: leadingAnchor)
        terminalLeadingConstraint = leading
        NSLayoutConstraint.activate([
            terminalView.topAnchor.constraint(equalTo: topAnchor),
            leading,
            bottom,
            terminalView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateGlassEffectIfNeeded()
        updateGlassEffectTopInsetIfNeeded()
        installTabSwitcherIfNeeded()
    }

    private func installTabSwitcherIfNeeded() {
        // Only regular terminal windows have tabs (not the quick terminal).
        guard let window, window is TerminalWindow else { return }
        tabSwitcherModel.attach(to: window)
        guard tabSwitcherView == nil else { return }

        // Pin only to the bottom-left so the hosting view sizes to its content and
        // the rest of the window keeps receiving mouse events.
        let host = NSHostingView(rootView: TabSwitcherOverlayView(model: tabSwitcherModel))
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = [.intrinsicContentSize]
        addSubview(host)
        let hostLeading = host.leadingAnchor.constraint(equalTo: leadingAnchor)
        tabSwitcherLeadingConstraint = hostLeading
        NSLayoutConstraint.activate([
            hostLeading,
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        tabSwitcherView = host
        installSidebar()

        // Renaming or adding a tab changes the strip's width, so make sure the hosting
        // view re-measures instead of keeping the size from the previous title.
        tabSwitcherCancellable = tabSwitcherModel.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                self?.tabSwitcherView?.invalidateIntrinsicContentSize()
                // Reserve room below the terminal for the tab strip while it is showing.
                let inset = items.count > 1 ? TabSwitcherOverlayView.stripHeight : 0
                self?.terminalBottomConstraint?.constant = -inset
                self?.needsLayout = true
            }
    }

    // MARK: Sessions sidebar

    private func installSidebar() {
        guard sidebarView == nil else { return }
        SessionSidebarModel.installMenuItemIfNeeded()

        let sidebar = SessionSidebarModel.shared
        let host = NSHostingView(rootView: SessionSidebarView(
            tabs: tabSwitcherModel,
            sidebar: sidebar,
            onReopen: { [weak self] name in self?.reopenSession(name) }
        ))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
            host.widthAnchor.constraint(equalToConstant: SessionSidebarModel.width),
        ])
        sidebarView = host

        sidebar.$isVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in self?.applySidebarVisibility(visible) }
            .store(in: &sidebarCancellables)

        // Tell the sidebar which tabs this window has, so sessions that belong to an open
        // tab never show up as detached.
        tabSwitcherModel.$allItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                guard let self else { return }
                sidebar.updateTabs(items.compactMap(\.surfaceID), from: self)
            }
            .store(in: &sidebarCancellables)
    }

    private func applySidebarVisibility(_ visible: Bool) {
        let inset = visible ? SessionSidebarModel.width : 0
        sidebarView?.isHidden = !visible
        terminalLeadingConstraint?.constant = inset
        tabSwitcherLeadingConstraint?.constant = inset
        needsLayout = true
    }

    /// Open a detached Zellij session in a new tab of this window. The launch script reads
    /// ZELLIJ_ATTACH_SESSION and attaches that session instead of creating a new one.
    private func reopenSession(_ name: String) {
        guard let window,
              let controller = window.windowController as? BaseTerminalController else { return }
        var config = Ghostty.SurfaceConfiguration()
        config.environmentVariables["ZELLIJ_ATTACH_SESSION"] = name
        _ = TerminalController.newTab(controller.ghostty, from: window, withBaseConfig: config)
    }

    deinit {
        SessionSidebarModel.shared.removeOwner(self)
    }

    override func layout() {
        super.layout()
        updateGlassEffectTopInsetIfNeeded()
    }

    func ghosttyConfigDidChange(_ config: Ghostty.Config, preferredBackgroundColor: NSColor?) {
        let newValue = DerivedConfig(config: config, preferredBackgroundColor: preferredBackgroundColor, cornerRadius: windowCornerRadius)
        guard newValue != derivedConfig else { return }
        derivedConfig = newValue

        // Attach the glass effect synchronously if missing to prevent flicker when a new tab appears.
        // Existing updates remain deferred, as they can occur during SwiftUI rendering.
        if glassEffectView == nil {
            updateGlassEffectIfNeeded()
        } else {
            DispatchQueue.main.async(execute: updateGlassEffectIfNeeded)
        }
    }
}

// MARK: - BaseTerminalController + terminalViewContainer

extension BaseTerminalController {
    var terminalViewContainer: TerminalViewContainer? {
        window?.contentView as? TerminalViewContainer
    }
}

// MARK: Glass

/// An `NSView` that contains a liquid glass background effect and
/// an inactive-window tint overlay.
#if compiler(>=6.2)
@available(macOS 26.0, *)
private class TerminalGlassView: NSView, ObservableObject {
    /// We use this to apply glass effect to background colors
    ///
    struct GlassBackground: View {
        @ObservedObject var model: GlassViewModel

        var body: some View {
            model.color
                .glassEffect(
                    model.glass,
                    in: RoundedRectangle(cornerRadius: model.cornerRadius)
                )
        }
    }

    class GlassViewModel: ObservableObject {
        @Published var backgroundColor: Color = .clear
        @Published var backgroundOpacity: Double = 0
        @Published var cornerRadius: CGFloat = 0
        @Published var glass: Glass = .identity

        /// backgroundColor applied with backgroundOpacity
        var color: Color {
            backgroundColor.opacity(backgroundOpacity)
        }
    }

    private let glassEffectView: NSView
    private var topConstraint: NSLayoutConstraint!
    private let glassViewModel: GlassViewModel

    init(topOffset: CGFloat) {
        let viewModel = GlassViewModel()
        self.glassEffectView = NSHostingView(rootView: GlassBackground(model: viewModel))
        self.glassViewModel = viewModel
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false

        // Glass effect view fills this view.
        glassEffectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassEffectView)
        topConstraint = glassEffectView.topAnchor.constraint(
            equalTo: topAnchor,
            constant: topOffset
        )
        NSLayoutConstraint.activate([
            topConstraint,
            glassEffectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassEffectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassEffectView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Configures the glass, tint color, corner radius.
    func configure(
        glass: Glass,
        backgroundColor: NSColor,
        backgroundOpacity: Double,
        cornerRadius: CGFloat?,
    ) {
        glassViewModel.backgroundColor = Color(backgroundColor)
        glassViewModel.backgroundOpacity = backgroundOpacity
        glassViewModel.cornerRadius = cornerRadius ?? 0
        glassViewModel.glass = glass
    }

    /// Updates the top inset offset for both the glass effect and tint overlay.
    /// Call this when the safe area insets change (e.g., during layout).
    func updateTopInset(_ offset: CGFloat) {
        topConstraint.constant = offset
    }
}
#endif // compiler(>=6.2)

extension TerminalViewContainer {
#if compiler(>=6.2)
    @available(macOS 26.0, *)
    private func addGlassEffectViewIfNeeded() -> TerminalGlassView? {
        if let existed = glassEffectView as? TerminalGlassView {
            updateGlassEffectTopInsetIfNeeded()
            return existed
        }
        guard let themeFrameView = windowThemeFrameView else {
            return nil
        }
        let effectView = TerminalGlassView(topOffset: -themeFrameView.safeAreaInsets.top)
        addSubview(effectView, positioned: .below, relativeTo: terminalView)
        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        glassEffectView = effectView
        return effectView
    }
#endif // compiler(>=6.2)

    private func updateGlassEffectIfNeeded() {
#if compiler(>=6.2)
        guard #available(macOS 26.0, *), let derivedConfig else {
            glassEffectView?.removeFromSuperview()
            glassEffectView = nil
            return
        }
        guard let effectView = addGlassEffectViewIfNeeded() else {
            return
        }

        effectView.configure(
            glass: derivedConfig.glass.official,
            backgroundColor: derivedConfig.backgroundColor,
            backgroundOpacity: derivedConfig.backgroundOpacity,
            cornerRadius: derivedConfig.cornerRadius,
        )
#endif // compiler(>=6.2)
    }

    private func updateGlassEffectTopInsetIfNeeded() {
#if compiler(>=6.2)
        guard
            #available(macOS 26.0, *),
            let effectView = glassEffectView as? TerminalGlassView,
            let themeFrameView = windowThemeFrameView
        else {
            return
        }
        effectView.updateTopInset(-themeFrameView.safeAreaInsets.top)
#endif // compiler(>=6.2)
    }

    struct DerivedConfig: Equatable {
        let glass: BackportGlass
        let backgroundColor: NSColor
        let backgroundOpacity: Double
        let cornerRadius: CGFloat?

        init?(config: Ghostty.Config, preferredBackgroundColor: NSColor?, cornerRadius: CGFloat?) {
            switch config.backgroundBlur {
            case .macosGlassRegular:
                glass = .regular
            case .macosGlassClear:
                glass = .clear
            default:
                return nil
            }
            self.backgroundColor = preferredBackgroundColor ?? NSColor(config.backgroundColor)
            self.backgroundOpacity = config.backgroundOpacity
            self.cornerRadius = cornerRadius
        }
    }
}
