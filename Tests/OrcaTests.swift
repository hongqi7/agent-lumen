import AppKit
import SwiftUI

private typealias Object = [String: Any]
private let fm = FileManager.default
private let sample = UUID().uuidString.lowercased()
private let canary = "fixture-private-content"

private func check(_ pass: Bool, _ line: Int = #line) {
    if !pass { print("FAIL line=\(line)"); exit(1) }
}

private func row(_ state: String, _ stamp: Int64, id: String = sample, success: Bool = true) -> Object {
    var main: Object = ["state": state, "stateStartedAt": stamp]
    if state == "done" && success { main["outcome"] = "success" }
    return ["orcaSessionId": id, "paneKey": "structured-agent-session-\(id):\(UUID())",
            "parentPaneKey": NSNull(), "state": state, "mainAgent": main,
            "agentType": "codex", "interrupted": false, "prompt": canary,
            "lastAssistantMessage": canary]
}

private func packet(_ rows: [Object], tree: Object = [:]) throws -> Data {
    var item: Object = ["workspaceKind": "git", "hostId": "local", "isArchived": false,
                        "parentWorktreeId": NSNull(), "parent": NSNull(), "agents": rows, "path": canary]
    item.merge(tree) { _, new in new }
    return try JSONSerialization.data(withJSONObject: ["ok": true,
        "result": ["worktrees": [item], "truncated": false]])
}

private func hook(_ state: String, _ arg: String, id: String = sample) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = ["lumen-hook", state, arg]
    task.environment = ["HOME": URL(fileURLWithPath: home).path, "PATH": "/usr/bin:/bin"]
    let input = Pipe()
    task.standardInput = input
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try task.run()
    let key = arg == "agy" ? "conversationId" : "session_id"
    input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: [key: id]))
    input.fileHandleForWriting.closeFile()
    task.waitUntilExit()
    check(task.terminationStatus == 0)
}

private func hooks() -> [Session] { readSessions(includeLegacy: false) }

private func regression() throws {
    check(targets.count == 8)
    let monitor = OrcaMonitor(locate: { .failure(.stopped) })
    for t in targets {
        try setHooks(t, install: true)
        check(!hooksOutdated(t) && t.status == .lumen)
        for state in ["working", "attention", "working", "done", "end"] {
            try hook(state, t.arg)
            let result = monitor.sessions(enabled: true, hooks: hooks())
            if state == "end" { check(result.isEmpty) }
            else { check(result.count == 1 && result[0].agent == t.name && result[0].light == Light(word: state)) }
        }
        try setHooks(t, install: false)
        check(t.status != .lumen)
    }
    print("hooks=\(targets.count) install/remove=ok working→attention→working→done→end=ok orca=stopped")
}

private func unit() throws {
    let domain = "AgentLumenTests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    check(!OrcaMonitor.enabled(in: defaults))
    defaults.set(true, forKey: OrcaMonitor.preference)
    check(OrcaMonitor.enabled(in: UserDefaults(suiteName: domain)!))
    check(AgentRow.orca(enabled: true, status: .stopped).status == .lumen)
    check(AgentRow.orca(enabled: false, status: .off).status == .off)
    var snapshot = OrcaSnapshot()
    var now = Date()
    func feed(_ rows: [Object], tree: Object = [:]) throws -> [Session] {
        now.addTimeInterval(1)
        snapshot.accept(try OrcaReport.decode(packet(rows, tree: tree)), now: now)
        return snapshot.merging(hooks())
    }
    let history = (0..<100).map { row("done", Int64($0 + 1), id: UUID().uuidString) }
    check(try feed(history).isEmpty)
    let busy = row("working", 101)
    let done = row("done", 104)
    let native = try feed([busy])
    check(native.count == 1 && native[0].agent == "Orca" && native[0].light == .working)
    check(!targets.contains { t in t.needsTrust && native.contains { $0.agent == t.name } })
    // A genuine hook event supplies blue. No mock permission flag is admitted to the native parser.
    let other = UUID().uuidString.lowercased()
    try hook("attention", "codex", id: other)
    let together = try feed([busy])
    check(together.count == 2 && together.map(\.light).max() == .attention)
    try hook("end", "codex", id: other)
    check(try feed([busy]).map(\.light) == [.working])
    let finished = try feed([done])
    check(finished.map(\.light) == [.done])
    let stamp = finished[0].changed
    var watch = DoneWatch()
    check(watch.stillOn(newest: stamp, delay: -1, idleFor: 0))
    watch.seenThrough = stamp
    for _ in 0..<100 {
        let results = try feed([done])
        check(results.count == 1 && results[0].changed == stamp)
        check(!watch.stillOn(newest: results[0].changed, delay: -1, idleFor: 0))
    }
    check(try feed([row("working", 105)]).first?.light == .working)
    let next = try feed([row("done", 106)]).first
    check(next?.light == .done && watch.stillOn(newest: next?.changed, delay: -1, idleFor: 0))
    check(try feed([]).isEmpty)
    print("history=\(history.count) green=0 native+hook=working→attention→working→done repeats=100 dismissal=ok nextTurn=ok")
    var terminal = busy
    terminal["paneKey"] = "terminal"
    let parallel = row("working", 101, id: other)
    try hook("attention", "codex")
    let dedup = try feed([terminal, busy, parallel])
    check(dedup.count == 2 && dedup.filter { $0.light == .attention }.count == 1 && dedup.filter { $0.agent == "Orca" }.count == 1)
    try hook("end", "codex")
    check(try feed([done, parallel]).map(\.light) == [.working])
    check(try feed([busy, parallel]).count == 2)
    check(try feed([terminal]).isEmpty)
    check(try feed([busy, busy]).isEmpty)
    for extra: Object in [["bot": "test"], ["botHome": true], ["botOwner": [:]], ["hostId":"remote"],
                          ["automationId": "test"], ["cliCreated": true], ["isArchived": true],
                          ["workspaceKind":"folder-workspace"], ["parentWorktreeId": "test"]] {
        check(try feed([busy], tree: extra).isEmpty)
    }
    for extra: Object in [["parentPaneKey": "parent"], ["botLatestRequest": [:]], ["automationId": "test"],
                          ["agentType": "unknown"], ["interrupted": true], ["restoredParent": true]] {
        check(try feed([busy.merging(extra) { _, new in new }]).isEmpty)
    }
    for invalid in [row("waiting", 102), row("blocked", 102), row("done", 103, success: false),
                    done.merging(["interrupted": true]) { _, new in new }, row("cancelled", 103)] {
        check(try feed([busy]).count == 1)
        check(try feed([invalid]).isEmpty)
        check(try feed([done]).isEmpty)
    }
    check(try feed([busy]).count == 1)
    check(try feed([]).isEmpty)
    check(try feed([done]).isEmpty)
    print("parallel=ok exactUUID=ok terminal=excluded child/bot/automation=excluded waiting/blocked/cancel/closed=idle")
}

private func ui() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let model = PanelModel()
    model.onAgentsPage = true
    let states: [OrcaStatus] = [.off, .stopped, .checking, .ready, .missing, .unreadable, .unsupported]
    let style = GlowStyle(light: .working, help: "", onKey: "", keyboardKey: "", levelKey: "", period: 2)
    for (i, status) in states.enumerated() {
        model.agents = [AgentRow(id: 1, name: "Codex", status: .off, waitingForTrust: false, failed: false, note: nil),
                        .orca(enabled: status != .off, status: status)]
        let content = PanelContent(model: model, styles: [style], delays: []).background(Ink.back)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        check(size.width == panelWidth && size.height > 100)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = host
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw OrcaStatus.unreadable }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = bitmap.representation(using: .png, properties: [:])!
        check(png.count > 2000)
        if ProcessInfo.processInfo.environment["LUMEN_TEST_RENDER"] == "1" {
            try png.write(to: URL(fileURLWithPath: "../panel-\(chinese ? "zh" : "en")-\(i).png"))
        }
        window.orderOut(nil)
    }
    print("offscreen=\(chinese ? "zh" : "en") states=\(states.count) width=\(Int(panelWidth))")
}

private func spin(_ seconds: Double, until: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(seconds)
    while !until() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
}

private func mockCLI(_ mode: String) throws {
    check(Array(CommandLine.arguments.dropFirst()) == ["worktree", "ps", "--json"])
    switch mode {
    case "hang":
        // A shell background child inherits the query process group.
        let script = "sleep 15 & echo $$ $! > probe; wait"
        execlShell(script)
    case "bad": print("{")
    case "nonzero": exit(7)
    case "unsupported": print("{}")
    case "blank": break
    case "empty": FileHandle.standardOutput.write(try packet([]))
    case "busy": FileHandle.standardOutput.write(try packet([row("working", 10)]))
    default: exit(2)
    }
}

private func execlShell(_ script: String) {
    var argv = ["sh", "-c", script].map { strdup($0) } + [nil]
    _ = execv("/bin/sh", &argv)
    exit(2)
}

private func mock() throws {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    func target(_ name: String) throws -> OrcaTarget {
        let link = exe.deletingLastPathComponent().appendingPathComponent(name)
        try fm.createSymbolicLink(at: link, withDestinationURL: exe)
        return OrcaTarget(pid: getpid(), cli: link)
    }
    let busy = try target("busy")
    let invalid = try target("bad")
    let empty = try target("empty")
    check(try OrcaQuery().run(empty).isEmpty)
    check(try OrcaQuery().run(busy).map(\.light) == [.working])
    for fixture in [invalid, try target("unsupported"), try target("nonzero"), try target("blank")] {
        do { _ = try OrcaQuery().run(fixture); check(false) }
        catch let error as OrcaStatus { check(error == (fixture.cli.lastPathComponent == "unsupported" ? .unsupported : .unreadable)) }
    }
    check(mkfifo("probe", 0o600) == 0)
    let fd = open("probe", O_RDONLY | O_NONBLOCK)
    check(fd >= 0)
    let start = Date()
    do { _ = try OrcaQuery().run(target("hang"), timeout: 0.5); check(false) }
    catch OrcaStatus.unreadable {}
    let ms = Int(Date().timeIntervalSince(start) * 1000)
    var bytes = [UInt8](repeating: 0, count: 128)
    let n = read(fd, &bytes, bytes.count)
    close(fd)
    unlink("probe")
    check(n > 0 && ms < 1500)
    let pids = String(decoding: bytes.prefix(n), as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
    check(pids.count == 2)
    spin(1) { pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } }
    let remaining = pids.filter { kill($0, 0) == 0 }.count
    check(remaining == 0)
    print("empty=ok badJSON/nonzero/blank=unreadable schema=unsupported timeoutMs=\(ms) survivors=\(remaining)")
    var found: Result<OrcaTarget, OrcaStatus> = .success(busy)
    let gate = NSLock()
    let firstRead = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    var invoked = 0, active = 0, peak = 0, finished = 0
    let monitor = OrcaMonitor(locate: { found }, query: { task, app in
        gate.lock()
        invoked += 1
        let index = invoked
        active += 1
        peak = max(peak, active)
        gate.unlock()
        defer { gate.lock(); active -= 1; finished += 1; gate.unlock() }
        check(!Thread.isMainThread)
        let reports = try task.run(index >= 3 ? invalid : app)
        if index == 1 {
            firstRead.signal()
            check(releaseFirst.wait(timeout: .now() + 2) == .success)
        }
        return reports
    })
    func counts() -> (Int, Int, Int) {
        gate.lock(); defer { gate.unlock() }
        return (invoked, peak, finished)
    }
    func pollMonitor(_ on: Bool = true) -> [Session] { monitor.sessions(enabled: on, hooks: []) }
    for _ in 0..<100 { check(pollMonitor(false).isEmpty) }
    for reason in [OrcaStatus.missing, .stopped] {
        found = .failure(reason)
        for _ in 0..<100 { check(pollMonitor().isEmpty && monitor.status == reason) }
    }
    spin(0.1)
    check(counts().0 == 0)
    found = .success(busy)
    for _ in 0..<100 { _ = pollMonitor() }
    check(firstRead.wait(timeout: .now() + 2) == .success)
    check(pollMonitor(false).isEmpty && monitor.status == .off)
    releaseFirst.signal()
    spin(0.3) { counts().2 == 1 }
    spin(0.05)
    check(monitor.status == .off && counts().0 == 1)
    for _ in 0..<100 { _ = pollMonitor() }
    spin(1.5) { monitor.status == .ready }
    check(pollMonitor().map(\.light) == [.working])
    check(counts() == (2, 1, 2))
    spin(2) { _ = pollMonitor(); return monitor.status == .unreadable }
    check(monitor.status == .unreadable && pollMonitor().count == 1)
    spin(3) { pollMonitor().isEmpty }
    check(pollMonitor().isEmpty && counts() == (4, 1, 4))
    found = .failure(.stopped)
    check(pollMonitor().isEmpty && monitor.status == .stopped)
    let exitMonitor = OrcaMonitor(locate: { found })
    for turn in 0..<2 {
        found = .success(busy)
        _ = exitMonitor.sessions(enabled: true, hooks: [])
        spin(1.5) { exitMonitor.status == .ready }
        check(exitMonitor.sessions(enabled: true, hooks: []).count == 1)
        if turn == 0 { found = .failure(.stopped) }
        check(exitMonitor.sessions(enabled: turn == 0, hooks: []).isEmpty)
        check(exitMonitor.status == (turn == 0 ? .stopped : .off))
    }
    let files = try fm.subpathsOfDirectory(atPath: home)
    check(files.isEmpty)
    print("disabled/missing/stopped=0 peak=\(counts().1) stale=cleared late=ignored sandboxFiles=\(files.count)")
}

private func live() throws {
    let app = try OrcaTarget.locate().get()
    var durations = [Int]()
    var snapshot = OrcaSnapshot()
    var previous = [String: Light]()
    var transitions = [String: Int]()
    var observed = [Light: Int]()
    for i in 0..<10 {
        check(try OrcaTarget.locate().get() == app)
        let start = DispatchTime.now().uptimeNanoseconds
        let reports = try OrcaQuery().run(app)
        durations.append(Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
        let states = Dictionary(uniqueKeysWithValues: reports.map { ($0.key, $0.light) })
        for (key, state) in states {
            if let old = previous[key], old != state { transitions["\(old)→\(state)", default: 0] += 1 }
        }
        for key in previous.keys where states[key] == nil { transitions["removed", default: 0] += 1 }
        snapshot.accept(reports, now: Date())
        for item in snapshot.merging([]) { observed[item.light, default: 0] += 1 }
        previous = states
        if i < 9 { Thread.sleep(forTimeInterval: 1) }
    }
    print("live reads=\(durations.count) elapsedMs=\(durations) eligible=\(previous.count) states=\(Dictionary(grouping: previous.values, by: { $0 }).mapValues(\.count)) transitions=\(transitions) lights=\(observed)")
    check(try fm.subpathsOfDirectory(atPath: home).isEmpty)
}

func runTests() {
    do {
        if CommandLine.arguments[1] == "worktree" {
            try mockCLI(URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent)
            return
        }
        check(home == "sandbox" && fm.fileExists(atPath: home))
        switch CommandLine.arguments[1] {
        case "--unit": try unit()
        case "--ui": try ui()
        case "--hooks": try regression()
        case "--mock": try mock()
        case "--live": try live()
        default: exit(2)
        }
    } catch let error as OrcaStatus {
        print("FAIL status=\(error)")
        exit(1)
    } catch {
        print("FAIL error=\((error as NSError).code)")
        exit(1)
    }
}
