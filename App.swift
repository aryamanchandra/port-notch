import AppKit
import ServiceManagement
import SwiftUI

enum Edge: String, CaseIterable {
    case left = "Left", right = "Right", top = "Top"

    var alignment: Alignment {
        switch self {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        }
    }

    /// A rect of the given size, centred on this edge of the screen.
    func rect(_ size: CGSize, on screen: CGRect) -> CGRect {
        switch self {
        case .left: CGRect(x: screen.minX, y: screen.midY - size.height / 2, width: size.width, height: size.height)
        case .right: CGRect(x: screen.maxX - size.width, y: screen.midY - size.height / 2, width: size.width, height: size.height)
        case .top: CGRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height)
        }
    }
}

final class Model: ObservableObject {
    @Published var open = false
    @Published var edge = Edge(rawValue: UserDefaults.standard.string(forKey: "edge") ?? "") ?? .left {
        didSet { UserDefaults.standard.set(edge.rawValue, forKey: "edge") }
    }
    @Published var snapshot = Snapshot()
    @Published var profileBytes: Int64 = 0
    @Published var stopping: Set<pid_t> = []
    /// Processes that ignored a polite stop and need a forced one.
    @Published var stuck: Set<pid_t> = []
    @Published var clearing = false
    /// The camera notch, when docked at the top of a screen that has one.
    @Published var camera = CGSize.zero
    /// Size of the visible black shape. The window around it is larger and transparent.
    var shapeSize = CGSize.zero
    /// Opens the panel. Set by the app, which has to enlarge the window first.
    var requestOpen: () -> Void = {}

    private var scanning = false
    private var measured: [String] = []

    var leftovers: [Listener] { snapshot.listeners.filter(\.isLeftover) }
    var needsAttention: Bool { !leftovers.isEmpty || !snapshot.headless.isEmpty }

    func refresh() {
        guard !scanning else { return }
        scanning = true
        let measured = measured
        DispatchQueue.global(qos: .utility).async {
            let s = scan()
            let bytes = s.profiles == measured ? nil : diskUsage(s.profiles)
            DispatchQueue.main.async {
                self.scanning = false
                self.snapshot = s
                self.stuck.formIntersection(s.listeners.map(\.id))
                if let bytes { self.profileBytes = bytes; self.measured = s.profiles }
            }
        }
    }

    func stopListeners(_ listeners: [Listener]) {
        for l in listeners where !stopping.contains(l.id) {
            let force = stuck.contains(l.id)
            stopping.insert(l.id)
            DispatchQueue.global(qos: .userInitiated).async {
                let exited = stop(l.proc, signal: force ? SIGKILL : SIGTERM)
                DispatchQueue.main.async {
                    self.stopping.remove(l.id)
                    if exited { self.snapshot.listeners.removeAll { $0.id == l.id } } else { self.stuck.insert(l.id) }
                    self.refresh()
                }
            }
        }
    }

    func clearHeadless() {
        clearing = true
        let s = snapshot
        DispatchQueue.global(qos: .userInitiated).async {
            stopAndClear(headless: s.headless, profiles: s.profiles)
            DispatchQueue.main.async {
                self.clearing = false
                self.refresh()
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
        let w = edge == .top ? rect.width : rect.height, h = edge == .top ? rect.height : rect.width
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
        ZStack {
            if model.open {
                PanelView(model: model)
                    .padding(.top, model.edge == .top ? model.camera.height : 0)
                    .transition(.opacity)
            } else {
                tab.transition(.opacity)
            }
        }
        .padding(model.edge == .top ? .horizontal : .vertical, ear)
        .background(shape.fill(.black))
        .clipShape(shape)
        .contentShape(shape)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.shapeSize = $0 }
        .contextMenu { SettingsMenu(model: model) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.edge.alignment)
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.12), value: model.open)
        .environment(\.colorScheme, .dark)
    }

    private var tab: some View {
        let long = max(72, model.camera.width), top = model.edge == .top
        return Capsule()
            .fill(model.needsAttention ? Color.orange : Color.white.opacity(0.35))
            .frame(width: top ? 24 : 4, height: top ? 4 : 24)
            .frame(width: top ? long : 14, height: top ? 14 : long)
            .padding(.top, top ? model.camera.height : 0)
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
        Toggle("Open at Login", isOn: Binding(
            get: { SMAppService.mainApp.status == .enabled },
            set: { on in try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }))
        Divider()
        Button("Quit Port Notch") { NSApp.terminate(nil) }
    }
}

struct PanelView: View {
    @ObservedObject var model: Model

    var body: some View {
        let listeners = model.snapshot.listeners
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ports").font(.headline)
                Spacer()
                Menu { SettingsMenu(model: model) } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Settings")
            }
            if !model.leftovers.isEmpty {
                HStack {
                    Text("\(model.leftovers.count) left running by finished Claude sessions")
                        .font(.callout).foregroundStyle(.orange)
                    Spacer()
                    Button("Stop All") { model.stopListeners(model.leftovers) }
                }
            }
            if listeners.isEmpty {
                Text("No ports in use").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(listeners) { ListenerRow(model: model, listener: $0).frame(height: 40) }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(listeners.count) * 40, 300))
            }
            Divider()
            headless
        }
        .controlSize(.small)
        .padding(16)
        .frame(width: 340)
    }

    private var headless: some View {
        let running = model.snapshot.headless.count, profiles = model.snapshot.profiles
        let size = ByteCountFormatter.string(fromByteCount: model.profileBytes, countStyle: .file)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Headless Chrome")
                Text([running > 0 ? "\(running) running" : "None running", profiles.isEmpty ? nil : "\(size) of old data"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(running > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Spacer()
            if model.clearing {
                ProgressView().controlSize(.small)
            } else if running > 0 || !profiles.isEmpty {
                ConfirmButton(title: running > 0 ? "Stop & Clear" : "Clear", confirm: true) { model.clearHeadless() }
                    .help(profiles.isEmpty ? "Stops headless Chrome and deletes its temporary profile"
                        : "Deletes these temporary profiles:\n" + profiles.joined(separator: "\n"))
            }
        }
    }
}

struct ListenerRow: View {
    @ObservedObject var model: Model
    let listener: Listener

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    ForEach(listener.ports.prefix(3), id: \.self, content: portLabel)
                    if listener.ports.count > 3 { Text("+\(listener.ports.count - 3)").foregroundStyle(.secondary) }
                    Text(listener.name).lineLimit(1).truncationMode(.middle)
                }
                if let detail {
                    Text(detail).font(.caption).lineLimit(1)
                        .foregroundStyle(listener.isLeftover ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                }
            }
            Spacer(minLength: 0)
            action
        }
        .help(listener.proc.command)
    }

    private var detail: String? {
        let claude: String? = switch listener.claude {
        case .none: nil
        case .running: "Claude is running"
        case .finished: "Claude finished"
        }
        let note: String? = switch listener.kind {
        case .dev: claude
        case .protected: "App or shared service"
        case .airPlay: "Turn off in System Settings"
        }
        let parts = [listener.project, note].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private func portLabel(_ port: Int) -> some View {
        let label = Text(verbatim: "\(port)").fontWeight(.semibold).monospacedDigit()
        if listener.kind == .dev {
            Button { NSWorkspace.shared.open(URL(string: "http://localhost:\(port)")!) } label: { label.foregroundStyle(.tint) }
                .buttonStyle(.plain)
                .help("Open localhost:\(port)")
                .accessibilityLabel("Open localhost \(port)")
        } else {
            label
        }
    }

    @ViewBuilder private var action: some View {
        if listener.kind == .airPlay {
            Button("Settings…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension")!)
            }
        } else if model.stopping.contains(listener.id) {
            ProgressView().controlSize(.small)
        } else {
            let stuck = model.stuck.contains(listener.id)
            ConfirmButton(title: stuck ? "Force Stop" : "Stop", confirm: listener.kind == .protected) {
                model.stopListeners([listener])
            }
            .accessibilityLabel("\(stuck ? "Force stop" : "Stop") \(listener.name)")
        }
    }
}

/// With `confirm`, the first click asks and the second one acts.
struct ConfirmButton: View {
    let title: String
    let confirm: Bool
    let action: () -> Void
    @State private var asking = false

    var body: some View {
        Button(asking ? "Sure?" : title) {
            if confirm && !asking { asking = true } else { asking = false; action() }
        }
        .tint(asking ? .red : nil)
        .buttonStyle(.bordered)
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
        view.onEnter = { [weak self] in self?.entered() }
        panel.contentView = view
        model.requestOpen = { [weak self] in self?.open() }
        place()
        panel.orderFrontRegardless()

        observers = [
            model.$open.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] in self?.openChanged($0) },
            model.$edge.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.model.open = false
                self?.place()
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                   queue: .main) { [weak self] _ in self?.place(open: self?.model.open ?? false) },
        ]
        model.refresh()
        let idle = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.model.refresh() }
        idle.tolerance = 10
        if CommandLine.arguments.contains("--open") { pinned = true; open() }
    }

    /// `--open` keeps the panel open, for looking at it without a mouse.
    private var pinned = false

    // ponytail: main display only, one panel per screen if external monitors need it
    private var screen: NSScreen? { NSScreen.screens.first }

    private func place(open: Bool = false) {
        guard let screen else { return }
        var camera = CGSize.zero
        if model.edge == .top, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            camera = CGSize(width: screen.frame.width - l.width - r.width, height: screen.safeAreaInsets.top)
        }
        if model.camera != camera { model.camera = camera }
        // Small while closed, so the transparent part never covers other apps.
        let long = max(72, camera.width) + 16, short = 14 + camera.height
        let closed = model.edge == .top ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
        let size = open ? CGSize(width: 400, height: 560) : closed
        panel.setFrame(model.edge.rect(size, on: screen.frame), display: true)
    }

    private var mouseIsOver: Bool {
        guard let screen else { return false }
        return model.edge.rect(model.shapeSize, on: screen.frame).insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
    }

    private func entered() {
        guard !model.open else { return }
        // A short dwell, so passing over the edge doesn't open it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.mouseIsOver else { return }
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
            if self.pinned || self.mouseIsOver { self.outsideSince = nil; return }
            let since = self.outsideSince ?? Date()
            self.outsideSince = since
            if Date().timeIntervalSince(since) > 0.3 { self.model.open = false }
        }
    }
}
