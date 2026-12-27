import Foundation

/// `PortNotch --listen [--stubborn]`: a server for the self-test to stop. Prints its port.
func testServer() -> Never {
    if CommandLine.arguments.contains("--stubborn") { signal(SIGTERM, SIG_IGN) }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(fd, $0, len)
            listen(fd, 1)
            getsockname(fd, $0, &len)
        }
    }
    print(UInt16(bigEndian: addr.sin_port))
    while true { sleep(60) }
}

/// `PortNotch --scan`: prints what the notch would show. Changes nothing.
func printScan() -> Never {
    let s = scan()
    for l in s.listeners {
        print("\(l.ports) \(l.name) | \(l.project ?? "-") | \(l.kind) | claude: \(l.claude) | \(l.id.prefix(12))")
    }
    print("headless: \(s.headless.count), leftover profiles: \(s.profiles.count), \(diskUsage(s.profiles) / 1_000_000) MB")
    s.profiles.forEach { print("  \($0)") }
    exit(0)
}

/// `PortNotch --demo`: made-up servers for screenshots. Nothing is scanned or stopped.
let isDemo = CommandLine.arguments.contains("--demo")
let demoSnapshot: Snapshot = {
    func item(_ port: Int, _ project: String, _ name: String, docker: Bool = false, leftover: Bool = false) -> Listener {
        Listener(target: .container(Container(id: "\(port)", socket: "")), ports: [port], name: name, project: project,
                 kind: docker ? .container : .dev, claude: leftover ? .finished : .none)
    }
    let browser = Proc(pid: 0, ppid: 0, started: "", command: "")
    return Snapshot(listeners: [
        item(4321, "old-blog", "astro", leftover: true), item(8000, "test-api", "uvicorn", leftover: true),
        item(3000, "my-shop", "next-server"), item(5173, "dashboard", "vite"),
        item(5432, "my-shop", "db", docker: true), item(6379, "my-shop", "redis", docker: true),
    ], headless: [browser, browser])
}()

/// `PortNotch --selftest`: only touches processes and folders it creates.
func selfTest() -> Never {
    var children: [Process] = []
    let fake = tempFolders[0] + "/portnotch-test-\(getpid())"
    func expect(_ ok: Bool, _ what: String) {
        print(ok ? "ok   \(what)" : "FAIL \(what)")
        if !ok {
            children.forEach { kill($0.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(atPath: fake)
            exit(1)
        }
    }

    let procs = parseProcs("  12     1 Sun Dec 20 14:44:52 2026     /x/claude.exe --y\n 40 12 Sun Dec  6 14:44:52 2026 node a b\n")
    expect(procs[40]?.command == "node a b" && procs[40]?.started == "Sun Dec 6 14:44:52 2026", "parse ps")
    expect(parseLsof("p7\nf3\nn*:3000\nn[::1]:3001\n")[7]?.compactMap(port(from:)) == [3000, 3001], "parse lsof")
    let p = procs[40]!
    expect(claudeOrigin(of: p, environment: "node a", procs: procs) == .none, "not from Claude")
    expect(claudeOrigin(of: p, environment: "node a CLAUDECODE=1 CLAUDE_PID=12", procs: procs) == .running, "Claude running")
    expect(claudeOrigin(of: p, environment: "node a CLAUDECODE=1 CLAUDE_PID=99", procs: procs) == .finished, "Claude finished")
    expect(claudeOrigin(of: p, environment: "node a CLAUDECODE=1", procs: procs) == .running, "Claude found by ancestor")
    expect(displayName(executable: "/opt/bin/node", command: "node /x/.bin/vite --host") == "vite", "script name")
    expect(displayName(executable: "/opt/Python", command: "python3 -m http.server 80") == "http.server", "module name")
    expect(kind(executable: "/usr/bin/ssh", ports: [80]) == .protected && kind(executable: "/usr/libexec/rapportd", ports: [1]) == nil
        && kind(executable: "/opt/homebrew/bin/node", ports: [1]) == .dev, "kinds")
    func shown(_ port: Int, _ kind: Listener.Kind, _ claude: ClaudeOrigin) -> Bool {
        Listener(target: .process(p), ports: [port], name: "", project: nil, kind: kind, claude: claude).isProjectServer
    }
    expect(shown(3000, .dev, .none) && shown(56755, .dev, .finished) && !shown(56755, .dev, .none) && !shown(53, .protected, .finished),
           "shows only project servers")
    let containers = parseContainers("""
        [{"Id":"abc","Names":["/app-db-1"],"Labels":{"com.docker.compose.project":"app","com.docker.compose.service":"db"},
          "Ports":[{"IP":"0.0.0.0","PrivatePort":5432,"PublicPort":5433,"Type":"tcp"},{"IP":"::","PrivatePort":5432,"PublicPort":5433,"Type":"tcp"}]},
         {"Id":"def","Names":["/app-web-1"],"Labels":{},"Ports":[{"PrivatePort":8000,"Type":"tcp"}]}]
        """, socket: "/x/.colima/default/docker.sock")
    expect(containers.count == 1 && containers[0].ports == [5433] && containers[0].label == "app" && containers[0].name == "db"
        && containers[0].isProjectServer, "containers with published ports")
    func docker(_ ports: [Int]) -> Listener {
        Listener(target: .process(p), ports: ports, name: "Docker", project: nil, kind: .protected, claude: .none)
    }
    expect(withoutContainerPorts([docker([5433]), docker([80, 5433])], containers: containers).map(\.ports) == [[80]], "container ports listed once")
    let screen = CGRect(x: 100, y: 0, width: 1000, height: 800), tab = CGSize(width: 14, height: 88)
    expect(Edge.left.rect(tab, in: screen, position: 0.25) == CGRect(x: 100, y: 556, width: 14, height: 88)
        && Edge.left.rect(tab, in: screen, position: 0) == CGRect(x: 100, y: 712, width: 14, height: 88)
        && Edge.right.rect(tab, in: screen, position: 1) == CGRect(x: 1086, y: 0, width: 14, height: 88)
        && Edge.bottom.rect(tab, in: screen, position: 0.5).minY == 0 && Edge.top.rect(tab, in: screen, position: 0.5).maxY == 800,
        "position along an edge, kept on screen")
    let drop = Edge.nearest(to: CGPoint(x: 1090, y: 600), in: screen, current: .left)
    expect(drop.edge == .right && drop.position == 0.25, "dropped on the nearest edge")
    expect(Edge.nearest(to: CGPoint(x: 120, y: 790), in: screen, current: .left).edge == .left, "no flicker at a corner")
    let started = Date()
    expect(run("/bin/sleep", ["20"], timeout: 0.5).isEmpty && Date().timeIntervalSince(started) < 5, "hung command is cut off")
    let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    expect(isHeadlessBrowser(executable: chrome, command: chrome + " --headless=new"), "headless")
    expect(!isHeadlessBrowser(executable: chrome, command: chrome) && !isHeadlessBrowser(executable: "/bin/zsh", command: "zsh -c chrome --headless")
        && !isHeadlessBrowser(executable: chrome, command: chrome + " --type=gpu --headless"), "not headless")
    expect(userDataDir("x --headless --user-data-dir=/tmp/a b --foo") == "/tmp/a b", "profile path")
    expect(!isThrowawayProfile(NSHomeDirectory() + "/Library/Application Support/Google/Chrome"), "real profile is never throwaway")
    let commands = (0..<800).map { "/bin/tool \($0) " + String(repeating: "--flag=value ", count: 80) }, checking = Date()
    expect(isInUse("/tmp/profile-x", commands: commands + ["chrome --user-data-dir=/tmp/profile-x"]), "profile named by a command")
    expect(!(0..<400).contains { isInUse("/tmp/profile-\($0)", commands: commands) } && Date().timeIntervalSince(checking) < 3,
           "hundreds of profiles are checked quickly")

    func spawn(_ path: String, _ args: [String], env: [String: String]) -> Pipe {
        let c = Process(), out = Pipe()
        c.executableURL = URL(fileURLWithPath: path)
        c.arguments = args
        c.environment = env
        c.standardOutput = out
        c.standardError = FileHandle.nullDevice
        try! c.run()
        children.append(c)
        return out
    }
    let me = Bundle.main.executablePath!
    let out = spawn(me, ["--listen", "--stubborn"], env: ["CLAUDECODE": "1", "CLAUDE_PID": "999999"])
    let testPort = Int(String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
    let found = scan().listeners.first { $0.ports == [testPort] }
    expect(found?.isLeftover == true, "finds a server left by a finished Claude session")
    guard case .process(let server) = found!.target else { exit(1) }
    expect(stop(Proc(pid: server.pid, ppid: 1, started: "other", command: ""), signal: SIGKILL) && isAlive(server), "reused pid is not signalled")
    expect(!stop(server, wait: 0.5), "reports a server that ignores a polite stop")
    expect(stop(server, signal: SIGKILL), "force stop")
    expect(!scan().listeners.contains { $0.ports == [testPort] }, "port is free")

    let fm = FileManager.default
    try! fm.createDirectory(atPath: fake + "/Default", withIntermediateDirectories: true)
    fm.createFile(atPath: fake + "/Local State", contents: Data())
    expect(scan().profiles.contains(fake), "finds a leftover profile")
    let handle = FileHandle(forReadingAtPath: fake + "/Local State")
    stopAndClear(headless: [], profiles: [fake])
    expect(fm.fileExists(atPath: fake), "keeps a profile with open files")
    try? handle?.close()
    stopAndClear(headless: [], profiles: [fake])
    expect(!fm.fileExists(atPath: fake), "deletes it once closed")

    if fm.fileExists(atPath: chrome) {
        _ = spawn(chrome, ["--headless=new", "--user-data-dir=\(fake)", "--remote-debugging-port=0", "--no-first-run", "about:blank"],
                  env: ProcessInfo.processInfo.environment)
        var mine: Proc?
        for _ in 0..<50 where mine == nil || !isThrowawayProfile(fake) {
            usleep(200_000)
            mine = scan().headless.first { $0.command.contains(fake) }
        }
        expect(mine != nil, "finds headless Chrome")
        expect(!scan().profiles.contains(fake), "its profile counts as in use")
        stopAndClear(headless: [mine!], profiles: [])
        expect(!isAlive(mine!) && !fm.fileExists(atPath: fake), "stops headless Chrome and clears its data")
    }
    print("PASS")
    exit(0)
}
