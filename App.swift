import AppKit
import ServiceManagement
import SwiftUI

enum Edge: String, CaseIterable {
    case left = "Left", right = "Right", top = "Top", bottom = "Bottom"

    /// Whether the edge runs left to right.
    var isHorizontal: Bool { self == .top || self == .bottom }

    /// A rect of the given size on this edge. `position` is how far along the edge its centre sits, from 0 (left or
    /// top) to 1. Near a corner it stops where it still fits.
    func rect(_ size: CGSize, in bounds: CGRect, position: Double, flipped: Bool = false) -> CGRect {
        func start(_ length: CGFloat, _ total: CGFloat) -> CGFloat { max(0, min(total * position - length / 2, total - length)) }
        let x: CGFloat = switch self {
        case .left: 0
        case .right: bounds.width - size.width
        case .top, .bottom: start(size.width, bounds.width)
        }
        let y: CGFloat = switch self {
        case .top: 0
        case .bottom: bounds.height - size.height
        case .left, .right: start(size.height, bounds.height)
        }
        // y counts down from the top as in SwiftUI. Screens count up from the bottom.
        return CGRect(x: bounds.minX + x, y: flipped ? bounds.minY + y : bounds.maxY - y - size.height, width: size.width, height: size.height)
    }

    /// The edge nearest to a point on screen, and the position along it.
    static func nearest(to point: CGPoint, in screen: CGRect, current: Edge) -> (edge: Edge, position: Double) {
        let distances: [(Edge, CGFloat)] = [
            (.left, point.x - screen.minX), (.right, screen.maxX - point.x),
            (.top, screen.maxY - point.y), (.bottom, point.y - screen.minY),
        ]
        // Favour the current edge a little, so it doesn't flicker between two near a corner.
        let edge = distances.min { $0.1 - ($0.0 == current ? 30 : 0) < $1.1 - ($1.0 == current ? 30 : 0) }!.0
        let position = edge.isHorizontal ? (point.x - screen.minX) / screen.width : (screen.maxY - point.y) / screen.height
        return (edge, min(1, max(0, position)))
    }
}

/// Places the notch along its edge of the window, by the same rule that places the window on the screen.
struct EdgeLayout: Layout {
    let edge: Edge
    let position: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for view in subviews {
            let rect = edge.rect(view.sizeThatFits(proposal), in: bounds, position: position, flipped: true)
            view.place(at: rect.origin, proposal: proposal)
        }
    }
}

final class Model: ObservableObject {
    @Published var open = false
    @Published var edge = Edge(rawValue: UserDefaults.standard.string(forKey: "edge") ?? "") ?? .left {
        didSet { UserDefaults.standard.set(edge.rawValue, forKey: "edge") }
    }
    /// How far along the edge it sits, from 0 (left or top) to 1.
    @Published var position = UserDefaults.standard.object(forKey: "position") == nil ? 0.5 : UserDefaults.standard.double(forKey: "position") {
        didSet { UserDefaults.standard.set(position, forKey: "position") }
    }
    /// UUID of the display it was dropped on.
    var display = UserDefaults.standard.string(forKey: "display") {
        didSet { UserDefaults.standard.set(display, forKey: "display") }
    }
    @Published var showAll = UserDefaults.standard.bool(forKey: "showAll") {
        didSet { UserDefaults.standard.set(showAll, forKey: "showAll") }
    }
    @Published var snapshot = Snapshot()
    @Published var profileBytes: Int64 = 0
    @Published var stopping: Set<String> = []
    /// Processes that ignored a polite stop and need a forced one.
    @Published var stuck: Set<String> = []
    @Published var clearing = false
    /// The camera notch, when the tab sits right under it.
    @Published var camera = CGSize.zero
    /// Space the open panel leaves at the top so the camera never covers it.
    @Published var topInset: CGFloat = 0
    /// Size of the visible black shape. The window around it is larger and transparent.
    var shapeSize = CGSize.zero
    /// Opens the panel. Set by the app, which has to enlarge the window first.
    var requestOpen: () -> Void = {}

    private var scanning = false
    private var scanIsStale = false
    private var measuring = false
    private var measured: [String] = []

    var visible: [Listener] { showAll ? snapshot.listeners : snapshot.listeners.filter(\.isProjectServer) }
    var leftovers: [Listener] { snapshot.listeners.filter(\.isLeftover) }
    var needsAttention: Bool { !leftovers.isEmpty || !snapshot.headless.isEmpty }

    /// Pass `changed` after stopping something: a scan already under way may have seen it running, so it's redone.
    func refresh(changed: Bool = false) {
        if isDemo { return }
        guard !scanning else {
            if changed { scanIsStale = true }
            return
        }
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let s = scan()
            DispatchQueue.main.async {
                self.scanning = false
                if self.scanIsStale {
                    self.scanIsStale = false
                    return self.refresh()
                }
                self.snapshot = s
                self.stuck.formIntersection(s.listeners.map(\.id))
                self.measure(s.profiles)
            }
        }
    }

    /// Separate from the scan, so sizing hundreds of profiles doesn't hold up the list of servers.
    private func measure(_ profiles: [String]) {
        guard !measuring, profiles != measured else { return }
        measuring = true
        DispatchQueue.global(qos: .utility).async {
            let bytes = diskUsage(profiles)
            DispatchQueue.main.async {
                self.measuring = false
                self.profileBytes = bytes
                self.measured = profiles
            }
        }
    }

    func stopListeners(_ listeners: [Listener]) {
        if isDemo { return snapshot.listeners.removeAll { l in listeners.contains { $0.id == l.id } } }
        for l in listeners where !stopping.contains(l.id) {
            let force = stuck.contains(l.id)
            stopping.insert(l.id)
            DispatchQueue.global(qos: .userInitiated).async {
                let exited = stop(l.target, force: force)
                DispatchQueue.main.async {
                    self.stopping.remove(l.id)
                    if exited { self.snapshot.listeners.removeAll { $0.id == l.id } } else { self.stuck.insert(l.id) }
                    self.refresh(changed: true)
                }
            }
        }
    }

    func clearHeadless() {
        if isDemo { return snapshot.headless = [] }
        clearing = true
        let s = snapshot
        DispatchQueue.global(qos: .userInitiated).async {
            stopAndClear(headless: s.headless, profiles: s.profiles)
            DispatchQueue.main.async {
                self.clearing = false
                self.refresh(changed: true)
            }
        }
    }
}

// MARK: - Views

/// The MacBook notch: flush with the screen edge, flaring out where it meets it.
struct NotchShape: Shape {
    var edge: Edge
    var ear: CGFloat
    var radius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(ear, radius) }
        set { (ear, radius) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        // Drawn hanging from the top, then turned to the edge it sits on.
        let w = edge.isHorizontal ? rect.width : rect.height, h = edge.isHorizontal ? rect.height : rect.width
        let r = min(radius, h / 2, w / 2 - ear), e = min(ear, h - r)
        var p = Path()
        p.move(to: .zero)
        p.addQuadCurve(to: CGPoint(x: ear, y: e), control: CGPoint(x: ear, y: 0))
        p.addLine(to: CGPoint(x: ear, y: h - r))
        p.addQuadCurve(to: CGPoint(x: ear + r, y: h), control: CGPoint(x: ear, y: h))
        p.addLine(to: CGPoint(x: w - ear - r, y: h))
        p.addQuadCurve(to: CGPoint(x: w - ear, y: h - r), control: CGPoint(x: w - ear, y: h))
        p.addLine(to: CGPoint(x: w - ear, y: e))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - ear, y: 0))
        p.closeSubpath()
        let turn: CGAffineTransform = switch edge {
        case .top: .identity
        case .bottom: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: rect.height)
        case .left: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .right: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: rect.width, ty: 0)
        }
        return p.applying(turn).offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

struct NotchView: View {
    @ObservedObject var model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ear: CGFloat = model.open ? 16 : 8
        let shape = NotchShape(edge: model.edge, ear: ear, radius: model.open ? 22 : 9)
        EdgeLayout(edge: model.edge, position: model.position) {
            notch(ear: ear, shape: shape)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.12), value: model.open)
        .environment(\.colorScheme, .dark)
    }

    private func notch(ear: CGFloat, shape: NotchShape) -> some View {
        ZStack {
            if model.open {
                PanelView(model: model)
                    .padding(.top, model.topInset)
                    .transition(.opacity)
            } else {
                tab.transition(.opacity)
            }
        }
        .padding(model.edge.isHorizontal ? .horizontal : .vertical, ear)
        .background(shape.fill(.black))
        .clipShape(shape)
        .contentShape(shape)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.shapeSize = $0 }
        .contextMenu { SettingsMenu(model: model) }
    }

    private var tab: some View {
        let long = max(72, model.camera.width), horizontal = model.edge.isHorizontal
        return Capsule()
            .fill(model.needsAttention ? Color.orange : Color.white.opacity(0.35))
            .frame(width: horizontal ? 24 : 4, height: horizontal ? 4 : 24)
            .frame(width: horizontal ? long : 14, height: horizontal ? 14 : long)
            .padding(.top, model.camera.height)
            .accessibilityElement()
            .accessibilityLabel(model.needsAttention ? "Port Notch, leftovers found" : "Port Notch")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.requestOpen() }
    }
}

struct SettingsMenu: View {
    @ObservedObject var model: Model

    var body: some View {
        Picker("Position", selection: $model.edge) {
            ForEach(Edge.allCases, id: \.self) { Text($0.rawValue) }
        }
        Toggle("Show Apps and Services", isOn: $model.showAll)
        Toggle("Open at Login", isOn: Binding(
            get: { SMAppService.mainApp.status == .enabled },
            set: { on in try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }))
        Divider()
        Button("Quit Port Notch") { NSApp.terminate(nil) }
    }
}

private let rowHeight: CGFloat = 32

struct PanelView: View {
    @ObservedObject var model: Model

    var body: some View {
        let listeners = model.visible
        let hasData = !model.snapshot.headless.isEmpty || !model.snapshot.profiles.isEmpty
        VStack(spacing: 4) {
            if listeners.isEmpty {
                Text("No servers running").foregroundStyle(.secondary).frame(height: rowHeight)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(listeners) { l in
                            // The process name only matters when different servers share a project.
                            ListenerRow(model: model, listener: l, showsName: listeners.contains { $0.label == l.label && $0.name != l.name },
                                        sharesPort: listeners.contains { $0.id != l.id && $0.ports[0] == l.ports[0] })
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(listeners.count), 9.5) * rowHeight)
            }
            if model.leftovers.count > 1 || hasData { Divider().padding(.horizontal, 8) }
            if model.leftovers.count > 1 {
                FooterRow(title: "Claude leftovers", detail: "\(model.leftovers.count)") {
                    ConfirmButton(title: "Stop All", confirm: false) { model.stopListeners(model.leftovers) }
                }
            }
            if hasData { chrome }
        }
        .padding(12)
        .frame(width: 284)
    }

    private var chrome: some View {
        let running = model.snapshot.headless.count, profiles = model.snapshot.profiles
        let size = ByteCountFormatter.string(fromByteCount: model.profileBytes, countStyle: .file)
        return FooterRow(title: "Headless Chrome", detail: running > 0 ? "\(running) running" : size) {
            if model.clearing {
                ProgressView().controlSize(.small)
            } else {
                ConfirmButton(title: running > 0 ? "Stop" : "Clear", confirm: true) { model.clearHeadless() }
                    .help((running > 0 ? "Stops headless Chrome and deletes its temporary data" : "Deletes temporary data headless Chrome left behind")
                        + (profiles.isEmpty ? "" : ":\n" + profiles.joined(separator: "\n")))
            }
        }
    }
}

struct FooterRow<Action: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Text(detail).foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 0)
            action
        }
        .lineLimit(1)
        .font(.callout)
        .padding(.horizontal, 8)
        .frame(height: rowHeight)
    }
}

/// "3000  my-project  ×". Click the row to open it in the browser.
struct ListenerRow: View {
    @ObservedObject var model: Model
    let listener: Listener
    let showsName: Bool
    /// Two Docker engines can publish the same port, so the row says which one it is.
    let sharesPort: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            if listener.isProjectServer || listener.kind == .dev {
                Button { NSWorkspace.shared.open(URL(string: "http://localhost:\(listener.ports[0])")!) } label: { label }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens in browser")
            } else {
                label
            }
            action
        }
        .padding(.horizontal, 8)
        .frame(height: rowHeight)
        .background(.white.opacity(hovering ? 0.1 : 0), in: .rect(cornerRadius: 8))
        .onHover { hovering = $0 }
        .help(tooltip)
    }

    private var label: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(listener.ports[0])")
                .fontWeight(.semibold).monospacedDigit()
                .foregroundStyle(listener.isLeftover ? .orange : .primary)
                .frame(width: 46, alignment: .leading)
            Text(listener.label).foregroundStyle(.secondary).truncationMode(.middle).layoutPriority(1)
            if let suffix { Text(suffix).foregroundStyle(.secondary).opacity(0.7).layoutPriority(sharesPort ? 2 : 0) }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(maxHeight: .infinity)
        .contentShape(.rect)
    }

    private var suffix: String? {
        var parts = showsName && listener.name != listener.label ? [listener.name] : []
        if sharesPort, case .container(let c) = listener.target { parts.append(c.engine) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var tooltip: String {
        var lines = ["\(listener.name) on " + listener.ports.map(String.init).joined(separator: ", ")]
        if listener.isLeftover { lines.append("Left running by a Claude session that has ended") }
        if case .container(let c) = listener.target { lines.append("\(c.engine) container") }
        if listener.isProjectServer || listener.kind == .dev { lines.append("Click to open in browser") }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder private var action: some View {
        if listener.kind == .airPlay {
            Button {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension")!)
            } label: { Image(systemName: "gearshape").frame(width: 24, height: 24).contentShape(.rect) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("AirPlay Receiver can only be turned off in System Settings")
                .accessibilityLabel("Open AirPlay settings")
        } else if model.stopping.contains(listener.id) {
            ProgressView().controlSize(.small).frame(width: 24)
        } else {
            let stuck = model.stuck.contains(listener.id)
            ConfirmButton(title: stuck ? "Force Stop" : "Stop", icon: stuck ? nil : "xmark", confirm: listener.kind == .protected) {
                model.stopListeners([listener])
            }
            .help(stuck ? "It ignored a normal stop" : "Stop")
        }
    }
}

/// With `confirm`, the first click asks and the second one acts.
struct ConfirmButton: View {
    let title: String
    var icon: String?
    let confirm: Bool
    let action: () -> Void
    @State private var asking = false
    @State private var hovering = false

    var body: some View {
        Button {
            if confirm && !asking { asking = true } else { asking = false; action() }
        } label: {
            Group {
                if let icon, !asking {
                    Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24)
                        .accessibilityLabel(title)
                } else {
                    Text(asking ? "Sure?" : title).font(.callout.weight(.medium)).frame(height: 24).padding(.leading, 8)
                }
            }
            .foregroundStyle(asking ? AnyShapeStyle(.red) : hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .task(id: asking) {
            guard asking, (try? await Task.sleep(for: .seconds(3))) != nil else { return }
            asking = false
        }
    }
}

// MARK: - Window

final class NotchPanel: NSPanel {
    // Lets buttons and menus work without taking focus from the app being used.
    override var canBecomeKey: Bool { true }

    var onDrag: (CGPoint) -> Void = { _ in }
    private(set) var isDragging = false
    private var pressedAt: CGPoint?

    /// Dragging from anywhere on the notch moves it, buttons included. Short of 6pt it's still a click.
    override func sendEvent(_ event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        switch event.type {
        case .leftMouseDown:
            pressedAt = mouse
        case .leftMouseDragged:
            if !isDragging, let start = pressedAt, hypot(mouse.x - start.x, mouse.y - start.y) > 6 {
                isDragging = true
                // Release the pressed button from far away, which cancels it.
                if let cancel = NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: -9999, y: -9999), modifierFlags: [],
                                                   timestamp: event.timestamp, windowNumber: windowNumber, context: nil,
                                                   eventNumber: event.eventNumber, clickCount: 1, pressure: 0) {
                    super.sendEvent(cancel)
                }
            }
            if isDragging { return onDrag(mouse) }
        case .leftMouseUp:
            pressedAt = nil
            if isDragging { isDragging = false; return }
        default: break
        }
        super.sendEvent(event)
    }

    // macOS otherwise pushes windows down below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class HoverHostingView: NSHostingView<NotchView> {
    var onEnter: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self && $0.userInfo?["hover"] != nil }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: ["hover": true]))
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onEnter()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var panel: NotchPanel!
    private var openTimer: Timer?
    private var outsideSince: Date?
    private var observers: [Any] = []

    func applicationDidFinishLaunching(_: Notification) {
        panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        let view = HoverHostingView(rootView: NotchView(model: model))
        view.sizingOptions = []
        view.safeAreaRegions = []
        panel.onDrag = { [weak self] in self?.dragged(to: $0) }
        view.onEnter = { [weak self] in self?.entered() }
        panel.contentView = view
        model.requestOpen = { [weak self] in self?.open() }
        place()
        panel.orderFrontRegardless()

        observers = [
            model.$open.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] in self?.openChanged($0) },
            model.$edge.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, !self.panel.isDragging else { return }
                self.model.open = false
                self.place()
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                   queue: .main) { [weak self] _ in self?.place(open: self?.model.open ?? false) },
        ]
        if isDemo { model.snapshot = demoSnapshot }
        model.refresh()
        let idle = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.model.refresh() }
        idle.tolerance = 10
        // The first time, show where it lives: there's no Dock icon or window to find it by.
        let welcomed = UserDefaults.standard.bool(forKey: "welcomed")
        if keepOpen || !welcomed { show() }
        UserDefaults.standard.set(true, forKey: "welcomed")
    }

    /// Opening the app again while it runs shows the panel, for anyone who can't find it.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        show()
        return false
    }

    /// `--open` keeps the panel open, for looking at it without a mouse.
    private let keepOpen = CommandLine.arguments.contains("--open")
    /// Opened without the mouse, so it waits for the mouse to come and go before it closes.
    private var awaitingMouse = false

    private func show() {
        awaitingMouse = true
        if !model.open { open() }
    }

    /// The display it was dropped on, or the main one while that's unplugged.
    private var screen: NSScreen? {
        NSScreen.screens.first { $0.uuid == model.display } ?? NSScreen.screens.first
    }

    private func dragged(to mouse: CGPoint) {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) else { return }
        awaitingMouse = false
        if model.open {
            var instantly = Transaction()
            instantly.disablesAnimations = true
            withTransaction(instantly) { model.open = false }
        }
        var (edge, position) = Edge.nearest(to: mouse, in: screen.frame, current: model.edge)
        // Click into place under the camera instead of sitting half behind it.
        if edge == .top, let camera = screen.camera, abs(position - 0.5) * screen.frame.width < camera.width { position = 0.5 }
        if model.display != screen.uuid { model.display = screen.uuid }
        if model.edge != edge { model.edge = edge }
        if model.position != position { model.position = position }
        place()
    }

    private func place(open: Bool = false) {
        guard let screen else { return }
        let camera = model.edge == .top ? screen.camera : nil
        let tabCamera = model.position == 0.5 ? camera ?? .zero : .zero
        if model.camera != tabCamera { model.camera = tabCamera }
        if model.topInset != camera?.height ?? 0 { model.topInset = camera?.height ?? 0 }
        // Small while closed. Open, it spans the edge so the panel can grow from the tab wherever that is;
        // clicks go through the transparent part.
        let long = max(72, tabCamera.width) + 16, short = 14 + tabCamera.height
        let size = switch (open, model.edge.isHorizontal) {
        case (true, true): CGSize(width: screen.frame.width, height: 560)
        case (true, false): CGSize(width: 400, height: screen.frame.height)
        case (false, true): CGSize(width: long, height: short)
        case (false, false): CGSize(width: short, height: long)
        }
        panel.setFrame(model.edge.rect(size, in: screen.frame, position: model.position), display: true)
    }

    private var mouseIsOver: Bool {
        guard let screen else { return false }
        return model.edge.rect(model.shapeSize, in: screen.frame, position: model.position).insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
    }

    private func entered() {
        guard !model.open, !panel.isDragging else { return }
        // A short dwell, so passing over the edge doesn't open it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.mouseIsOver, !self.panel.isDragging else { return }
            self.open()
        }
    }

    /// Enlarges the window before the animation starts. Doing both at once makes the shape drift off the edge.
    private func open() {
        place(open: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        DispatchQueue.main.async { self.model.open = true }
    }

    private func openChanged(_ open: Bool) {
        openTimer?.invalidate()
        guard open else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                if let self, !self.model.open { self.place() }
            }
            return
        }
        model.refresh()
        outsideSince = nil
        var lastScan = Date()
        // Runs in the default mode only, so an open menu pauses it and doesn't close the panel.
        openTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if Date().timeIntervalSince(lastScan) > 2 { lastScan = Date(); self.model.refresh() }
            if self.mouseIsOver { self.awaitingMouse = false }
            if self.keepOpen || self.awaitingMouse || self.mouseIsOver { self.outsideSince = nil; return }
            let since = self.outsideSince ?? Date()
            self.outsideSince = since
            if Date().timeIntervalSince(since) > 0.3 { self.model.open = false }
        }
    }
}

extension NSScreen {
    var uuid: String? {
        guard let id = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Size of the camera notch, if this display has one.
    var camera: CGSize? {
        guard let l = auxiliaryTopLeftArea, let r = auxiliaryTopRightArea else { return nil }
        return CGSize(width: frame.width - l.width - r.width, height: safeAreaInsets.top)
    }
}
