import Darwin
import Foundation

struct Proc: Equatable {
    let pid: pid_t
    let ppid: pid_t
    /// Start time as `ps` prints it. With the pid it identifies a process even if the pid is reused.
    let started: String
    let command: String
}

enum ClaudeOrigin { case none, running, finished }

struct Listener: Identifiable {
    enum Kind { case dev, container, protected, airPlay }
    enum Target {
        case process(Proc)
        case container(Container)
    }
    let target: Target
    let ports: [Int]
    let name: String
    let project: String?
    let kind: Kind
    let claude: ClaudeOrigin
    var id: String {
        switch target {
        case .process(let p): "\(p.pid)"
        case .container(let c): c.id
        }
    }
    /// Safe for the "Stop All" sweep: started by a Claude session that is gone, and not a database or VM.
    var isLeftover: Bool { claude == .finished && kind == .dev }
    /// Worth showing by default. Ports from 49152 up are picked at random by tools, not by a dev server's config.
    var isProjectServer: Bool { kind == .container || kind == .dev && (ports[0] < 49152 || isLeftover) }
    var label: String { kind == .protected || kind == .airPlay ? name : project ?? name }
}

struct Container {
    let id: String
    /// The Docker API socket of the engine running it.
    let socket: String
    var engine: String { socket.contains("/.colima/") ? "Colima" : socket.contains("/.orbstack/") ? "OrbStack" : "Docker" }
}

struct Snapshot {
    var listeners: [Listener] = []
    var headless: [Proc] = []
    /// Throwaway browser profiles in the temp folders that nothing is using.
    var profiles: [String] = []
}

// MARK: - Parsing

/// Kills the command after `timeout`, so one that hangs can't freeze every later scan.
func run(_ path: String, _ args: [String], timeout: TimeInterval = 15) -> String {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.environment = ["LC_ALL": "C"]
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return "" }
    let watchdog = DispatchWorkItem { kill(p.processIdentifier, SIGKILL) }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
    defer { watchdog.cancel() }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// Parses `ps -o pid=,ppid=,lstart=,command=`.
func parseProcs(_ text: String) -> [pid_t: Proc] {
    var procs: [pid_t: Proc] = [:]
    for line in text.split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true)
        guard f.count == 8, let pid = pid_t(f[0]), let ppid = pid_t(f[1]) else { continue }
        procs[pid] = Proc(pid: pid, ppid: ppid, started: f[2...6].joined(separator: " "),
                          command: f[7].trimmingCharacters(in: .whitespaces))
    }
    return procs
}

/// Parses `lsof -Fpn` into the names listed under each pid.
func parseLsof(_ text: String) -> [pid_t: [String]] {
    var names: [pid_t: [String]] = [:]
    var pid: pid_t = 0
    for line in text.split(separator: "\n") {
        if line.first == "p" { pid = pid_t(line.dropFirst()) ?? 0 }
        if line.first == "n" { names[pid, default: []].append(String(line.dropFirst())) }
    }
    return names
}

func port(from address: String) -> Int? { address.split(separator: ":").last.flatMap { Int($0) } }

/// "node /x/node_modules/.bin/vite --host" reads as "vite", "/usr/bin/ruby" as "ruby".
func displayName(executable: String, command: String) -> String {
    if let app = executable.split(separator: "/").first(where: { $0.hasSuffix(".app") }), executable.hasPrefix("/Applications/") {
        return String(app.dropLast(4))
    }
    func base(_ s: some StringProtocol) -> String { String(s.split(separator: "/").last ?? "") }
    let words = command.split(separator: " ")
    // Servers such as Next.js replace their command line with a title.
    if let first = words.first, !first.contains("/"), first.hasPrefix("next-server") { return "next-server" }
    let exe = base(executable)
    let interpreters = ["node", "bun", "deno", "python", "ruby", "php", "tsx"]
    if interpreters.contains(where: { exe.lowercased().hasPrefix($0) }) {
        if let m = words.firstIndex(of: "-m"), m + 1 < words.count { return String(words[m + 1]) }
        if let script = words.dropFirst().first(where: { !$0.hasPrefix("-") }) { return base(script) }
    }
    return exe
}

func claudeOrigin(of proc: Proc, environment: String, procs: [pid_t: Proc]) -> ClaudeOrigin {
    guard environment.range(of: #"(^| )CLAUDECODE=1( |$)"#, options: .regularExpression) != nil else { return .none }
    func isClaude(_ p: Proc?) -> Bool { p?.command.lowercased().contains("claude") ?? false }
    if let r = environment.range(of: #"(?<= )CLAUDE_PID=\d+"#, options: .regularExpression),
       let pid = pid_t(environment[r].dropFirst("CLAUDE_PID=".count)) {
        return isClaude(procs[pid]) ? .running : .finished
    }
    // Older Claude Code versions don't pass their pid, so look for it among the ancestors.
    var next = procs[proc.ppid], hops = 0
    while let p = next, hops < 50 {
        if isClaude(p) { return .running }
        next = procs[p.ppid]
        hops += 1
    }
    return .finished
}

/// Stopping these breaks more than one project, so they ask first and are never swept.
let infrastructure: Set = [
    "limactl", "colima", "ssh", "cloudflared", "ngrok", "ollama", "postgres", "mysqld", "mariadbd", "mongod", "redis-server",
    "com.docker.backend", "nginx", "httpd", "caddy",
]

/// nil hides the listener: macOS restarts its own services, so stopping them does nothing useful.
func kind(executable: String, ports: [Int]) -> Listener.Kind? {
    let name = (executable as NSString).lastPathComponent
    if name == "ControlCenter" { return ports.contains(5000) || ports.contains(7000) ? .airPlay : nil }
    if ["/System/", "/usr/libexec/", "/usr/sbin/"].contains(where: executable.hasPrefix), !infrastructure.contains(name) { return nil }
    if executable.hasPrefix("/Applications/") || executable.hasPrefix(NSHomeDirectory() + "/Applications/") { return .protected }
    return infrastructure.contains(name) ? .protected : .dev
}

func isHeadlessBrowser(executable: String, command: String) -> Bool {
    let name = (executable as NSString).lastPathComponent.lowercased()
    let browser = ["chrom", "edge", "brave", "headless"].contains { name.contains($0) }
    return browser && !command.contains(" --type=") && (command.contains(" --headless") || name.contains("headless"))
}

func userDataDir(_ command: String) -> String? {
    command.range(of: #"(?<= --user-data-dir=).+?(?= --| about:| https?:|$)"#, options: .regularExpression).map { String(command[$0]) }
}

// MARK: - Scanning

func executablePath(_ proc: Proc) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(proc.pid, &buffer, UInt32(buffer.count)) > 0 else {
        return proc.command.split(separator: " ").first.map(String.init) ?? ""
    }
    return String(cString: buffer)
}

/// The repo a process runs in, plus the folder inside it for monorepos.
func projectName(cwd: String) -> String? {
    let home = URL(fileURLWithPath: NSHomeDirectory()), folder = URL(fileURLWithPath: cwd)
    guard cwd.hasPrefix(home.path + "/"), !cwd.hasPrefix(home.path + "/.") else { return nil }
    var root = folder
    while root.path != home.path, root.path != "/" {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            return root.path == folder.path ? root.lastPathComponent : "\(root.lastPathComponent)/\(folder.lastPathComponent)"
        }
        root.deleteLastPathComponent()
    }
    return folder.lastPathComponent
}

/// This user's processes. Ports held by other users (root) need admin rights and aren't listed.
func currentProcs() -> [pid_t: Proc] { parseProcs(run("/bin/ps", ["-xwwo", "pid=,ppid=,lstart=,command="])) }

func scan() -> Snapshot {
    let procs = currentProcs()
    var snapshot = Snapshot()

    let ports = parseLsof(run("/usr/sbin/lsof", ["-nP", "-a", "-u", "\(getuid())", "-iTCP", "-sTCP:LISTEN", "-Fpn"]))
        .mapValues { Array(Set($0.compactMap(port(from:)))).sorted() }
    if !ports.isEmpty {
        let pids = ports.keys.map(String.init).joined(separator: ",")
        let folders = parseLsof(run("/usr/sbin/lsof", ["-a", "-p", pids, "-d", "cwd", "-Fpn"]))
        // Environments are only readable for the user's own processes, which is all we need.
        let environments = parseProcs(run("/bin/ps", ["-Ewwo", "pid=,ppid=,lstart=,command=", "-p", pids]))
        for (pid, ports) in ports {
            guard let proc = procs[pid], !ports.isEmpty else { continue }
            let exe = executablePath(proc)
            guard let kind = kind(executable: exe, ports: ports) else { continue }
            snapshot.listeners.append(Listener(
                target: .process(proc), ports: ports,
                name: kind == .airPlay ? "AirPlay Receiver" : displayName(executable: exe, command: proc.command),
                project: folders[pid]?.first.flatMap(projectName(cwd:)), kind: kind,
                claude: claudeOrigin(of: proc, environment: environments[pid]?.command ?? "", procs: procs)))
        }
    }
    let containers = dockerSockets().flatMap { socket in
        parseContainers(dockerAPI(socket, "/containers/json", timeout: 3).body, socket: socket)
    }
    snapshot.listeners = withoutContainerPorts(snapshot.listeners, containers: containers) + containers
    func rank(_ l: Listener) -> Int { l.isLeftover ? 0 : l.kind == .dev ? 1 : l.kind == .container ? 2 : 3 }
    snapshot.listeners.sort { (rank($0), $0.ports[0], $0.id) < (rank($1), $1.ports[0], $1.id) }

    snapshot.headless = procs.values
        .filter { $0.command.contains("headless") && isHeadlessBrowser(executable: executablePath($0), command: $0.command) }
        .sorted { $0.pid < $1.pid }
    let commands = procs.values.map(\.command)
    snapshot.profiles = tempFolders.flatMap { root in
        ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).map { root + "/" + $0 }
    }.filter { isThrowawayProfile($0) && !isInUse($0, commands: commands) }.sorted()
    return snapshot
}

// MARK: - Docker

/// Docker's own process holds every published port, so containers have to be asked for by API.
func dockerSockets() -> [String] {
    let home = NSHomeDirectory(), fm = FileManager.default
    let colima = ((try? fm.contentsOfDirectory(atPath: home + "/.colima")) ?? []).sorted().map { "\(home)/.colima/\($0)/docker.sock" }
    let candidates = ["\(home)/.docker/run/docker.sock", "\(home)/.orbstack/run/docker.sock"] + colima + ["/var/run/docker.sock"]
    var seen: Set<String> = []
    return candidates.filter(fm.fileExists).map(realPath).filter { seen.insert($0).inserted }
}

func dockerAPI(_ socket: String, _ path: String, method: String = "GET", timeout: Int) -> (status: Int, body: String) {
    let out = run("/usr/bin/curl", ["-s", "--max-time", "\(timeout)", "-X", method, "-w", "\n%{http_code}",
                                    "--unix-socket", socket, "http://localhost" + path], timeout: TimeInterval(timeout + 2))
    guard let split = out.lastIndex(of: "\n") else { return (0, "") }
    return (Int(out[out.index(after: split)...]) ?? 0, String(out[..<split]))
}

/// Running containers that publish a port to this Mac.
func parseContainers(_ json: String, socket: String) -> [Listener] {
    struct Item: Decodable {
        struct Port: Decodable { let PublicPort: Int? }
        let Id: String
        let Names: [String]
        let Labels: [String: String]?
        let Ports: [Port]
    }
    let items = (try? JSONDecoder().decode([Item].self, from: Data(json.utf8))) ?? []
    return items.compactMap { c in
        let ports = Set(c.Ports.compactMap(\.PublicPort)).sorted()
        guard !ports.isEmpty else { return nil }
        let name = c.Names.first.map { String($0.drop { $0 == "/" }) } ?? String(c.Id.prefix(12))
        return Listener(target: .container(Container(id: c.Id, socket: socket)), ports: ports,
                        name: c.Labels?["com.docker.compose.service"] ?? name, project: c.Labels?["com.docker.compose.project"],
                        kind: .container, claude: .none)
    }
}

/// Drops the ports a container accounts for from the shared process forwarding them.
func withoutContainerPorts(_ listeners: [Listener], containers: [Listener]) -> [Listener] {
    let published = Set(containers.flatMap(\.ports))
    return listeners.compactMap { l in
        guard l.kind == .protected else { return l }
        let ports = l.ports.filter { !published.contains($0) }
        return ports.isEmpty ? nil : Listener(target: l.target, ports: ports, name: l.name, project: l.project, kind: l.kind, claude: l.claude)
    }
}

// MARK: - Browser profiles

let tempFolders = [NSTemporaryDirectory(), "/tmp"].map(realPath)

func realPath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
}

/// Only a real folder, owned by this user, inside a temp folder, that looks like a Chromium profile.
/// The user's own browser profile lives in ~/Library and can never match.
func isThrowawayProfile(_ path: String) -> Bool {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
    guard tempFolders.contains(where: { realPath(path).hasPrefix($0 + "/") }) else { return false }
    let name = (path as NSString).lastPathComponent
    if name.hasPrefix("playwright_") && name.contains("profile-") || name.hasPrefix("puppeteer_dev_") { return true }
    return ["Local State", "Default"].allSatisfy { FileManager.default.fileExists(atPath: path + "/" + $0) }
}

func isInUse(_ profile: String, commands: [String]) -> Bool {
    let name = (profile as NSString).lastPathComponent
    // strstr, because String.contains took over 10s with a few hundred leftover profiles.
    if commands.contains(where: { strstr($0, name) != nil }) { return true }
    // Chrome links SingletonLock to "<host>-<pid>" while it has the profile open.
    guard let lock = try? FileManager.default.destinationOfSymbolicLink(atPath: profile + "/SingletonLock"),
          let pid = lock.split(separator: "-").last.flatMap({ pid_t($0) }) else { return false }
    return kill(pid, 0) == 0 || errno == EPERM
}

func diskUsage(_ paths: [String]) -> Int64 {
    guard !paths.isEmpty else { return 0 }
    return run("/usr/bin/du", ["-sk"] + paths).split(separator: "\n")
        .compactMap { $0.split(separator: "\t").first.flatMap { Int64($0) } }.reduce(0, +) * 1024
}

// MARK: - Stopping

func isAlive(_ proc: Proc) -> Bool {
    parseProcs(run("/bin/ps", ["-wwo", "pid=,ppid=,lstart=,command=", "-p", "\(proc.pid)"]))[proc.pid]?.started == proc.started
}

/// Signals the process only if the pid still belongs to it, then waits. Returns whether it exited.
func stop(_ proc: Proc, signal: Int32 = SIGTERM, wait: TimeInterval = 3) -> Bool {
    guard isAlive(proc) else { return true }
    kill(proc.pid, signal)
    let deadline = Date().addingTimeInterval(wait)
    while Date() < deadline {
        if !isAlive(proc) { return true }
        usleep(100_000)
    }
    return !isAlive(proc)
}

func stop(_ target: Listener.Target, force: Bool) -> Bool {
    switch target {
    case .process(let proc): return stop(proc, signal: force ? SIGKILL : SIGTERM)
    case .container(let c):
        // Docker gives it 10s to shut down cleanly. The container and its data are kept, as with `docker stop`.
        // 304: already stopped, 404: already removed, 409: not running.
        let status = dockerAPI(c.socket, "/containers/\(c.id)/\(force ? "kill" : "stop")", method: "POST", timeout: 30).status
        return [204, 304, 404, 409].contains(status)
    }
}

/// Stops headless browsers, then deletes their throwaway profiles and the given leftover ones.
func stopAndClear(headless: [Proc], profiles: [String]) {
    DispatchQueue.concurrentPerform(iterations: headless.count) { i in
        if !stop(headless[i]) { _ = stop(headless[i], signal: SIGKILL) }
    }
    var remaining = Set((headless.compactMap { userDataDir($0.command) } + profiles).map(realPath)).filter(isThrowawayProfile)
    // Browser helpers can hold files for a moment after the main process exits.
    for attempt in 0..<4 where !remaining.isEmpty {
        if attempt > 0 { usleep(700_000) }
        let commands = currentProcs().values.map(\.command)
        let open = run("/usr/sbin/lsof", ["-nP", "-u", "\(getuid())", "-Fn"])
        guard !commands.isEmpty, !open.isEmpty else { return } // can't tell what's in use, so delete nothing
        for path in remaining where !isInUse(path, commands: commands) && !open.contains("n" + path + "/") {
            try? FileManager.default.removeItem(atPath: path)
            remaining.remove(path)
        }
    }
}
