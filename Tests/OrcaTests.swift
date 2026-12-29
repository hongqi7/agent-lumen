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

private func hook(_ state: String, _ arg: String, id: String = sample, env: [String:String] = [:]) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = [fm.fileExists(atPath: hookPath) ? hookPath : "lumen-hook", state, arg]
    task.environment = ["HOME": URL(fileURLWithPath: home).path, "PATH": "/usr/bin:/bin"]
    task.environment?.merge(env) { _, new in new }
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
    try fm.createDirectory(atPath: lumenDir, withIntermediateDirectories: true)
    try Data("exit 2".utf8).write(to: URL(fileURLWithPath: hookPath))
    for t in targets {
        try setHooks(t, install: true)
        let old = try String(contentsOfFile: t.settings, encoding: .utf8)
            .replacingOccurrences(of: "working", with: "obsolete")
        try old.write(toFile: t.settings, atomically: true, encoding: .utf8)
        check(hooksOutdated(t))
    }
    refreshInstalledHooks()
    check(fm.contentsEqual(atPath: hookPath, andPath: "lumen-hook") && fm.isExecutableFile(atPath: hookPath))
    for t in targets {
        check(!hooksOutdated(t) && t.status == .lumen)
        for env in [[:], ["ORCA_PANE_KEY": "terminal"]] {
            for state in ["working", "attention", "working", "done", "end"] {
                try hook(state, t.arg, env: env)
                let reports = hooks()
                for enabled in [false, true] {
                    let result = monitor.sessions(enabled: enabled, hooks: reports)
                    if state == "end" { check(result.isEmpty) }
                    else { check(result.count == 1 && result[0].agent == t.name && result[0].light == Light(word: state)) }
                }
            }
        }
        try hook("working", t.arg, id: UUID().uuidString, env: ["ORCA_STRUCTURED_SESSION":"1", "ORCA_AGENT_SESSION_ID":sample])
        check(hooks().isEmpty)
        try setHooks(t, install: false)
        check(t.status != .lumen)
    }
    try routingCases()
    print("autoUpgrade=script+8 terminal+standalone=ok off+on=ok structuredHookLeaks=0")
    print("hooks=\(targets.count) install/remove=ok working→attention→working→done→end=ok orca=stopped")
}

private func unit() throws {
    let domain = "AgentLumenTests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    try completionCases(defaults)
    check(!OrcaMonitor.enabled(in: defaults))
    defaults.set(true, forKey: OrcaMonitor.preference)
    check(OrcaMonitor.enabled(in: UserDefaults(suiteName: domain)!))
    check(AgentRow.orca(enabled: true, status: .stopped, installed: true).status == .lumen)
    check(AgentRow.orca(enabled: false, status: .off, installed: false).status == .absent)
    check(AgentRow.orca(enabled: false, status: .off, installed: true).status == .off)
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
    let terminalID = UUID().uuidString.lowercased()
    try hook("attention", "codex", id: terminalID, env: ["ORCA_PANE_KEY": "terminal"])
    let mixed = try feed([terminal, busy, parallel])
    check(mixed.count == 3 && mixed.filter { $0.light == .attention }.count == 1 && mixed.filter { $0.agent == "Orca" }.count == 2)
    try hook("end", "codex", id: terminalID)
    check(try feed([busy, parallel]).count == 2)
    check(try feed([terminal]).isEmpty)
    check(try feed([busy, busy]).isEmpty)
    for extra: Object in [["bot": "test"], ["botHome": true], ["botOwner": [:]], ["hostId":"remote"],
                          ["automationId": "test"], ["automationCreated": true], ["isArchived": true]] {
        check(try feed([busy], tree: extra).isEmpty)
    }
    for extra: Object in [["parentPaneKey": "parent"], ["botLatestRequest": [:]], ["automationId": "test"],
                          ["interrupted": true], ["restoredParent": true]] {
        check(try feed([busy.merging(extra) { _, new in new }]).isEmpty)
    }
    for invalid in [row("done", 103, success: false),
                    done.merging(["interrupted": true]) { _, new in new }, row("cancelled", 103)] {
        check(try feed([busy]).count == 1)
        check(try feed([invalid]).isEmpty)
        check(try feed([done]).isEmpty)
    }
    check(try feed([busy]).count == 1)
    check(try feed([]).isEmpty)
    check(try feed([done]).isEmpty)
    print("parallel=ok terminal+native=ok child/bot/automation=excluded waiting/blocked/cancel/closed=idle")
}

private func ui() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    UserDefaults.standard.register(defaults: ["glowDone": true, "keyboardDone": true, "levelDone": 0.35,
                                              "doneScreenDelay": 8.0, "doneKeyboardDelay": -1.0])
    let model = PanelModel()
    model.onAgentsPage = true
    let states: [OrcaStatus] = [.off, .stopped, .checking, .ready, .missing, .unreadable, .unsupported]
    for (i, status) in (states + [.off, .ready]).enumerated() {
        model.onAgentsPage = i <= states.count
        if !model.onAgentsPage {
            model.selected = .done
            model.doneOnScreen = true
            model.doneOnKeyboard = true
            model.keyboardName = "Air60 V2"
        }
        model.agents = [AgentRow(id: 1, name: "Codex", status: .off, waitingForTrust: false, failed: false, note: nil),
                        .orca(enabled: status != .off, status: status, installed: i != states.count)]
        model.absentAgentsOpen = i == states.count
        let content = VStack(spacing: 4) {
            if status == .off && i == 0 { InfoButton(text: completionHelp).helpText }
            PanelContent(model: model, styles: AppDelegate.panelStyles, delays: AppDelegate.panelDelays)
            if model.onAgentsPage && status == .ready, let note = model.agents.last?.note { InfoButton(text: note).helpText }
        }.background(Ink.back)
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
            print("PNG-\(chinese ? "zh" : "en")-\(i):\(png.base64EncodedString())")
        }
        window.orderOut(nil)
    }
    print("offscreen=\(chinese ? "zh" : "en") states=\(states.count) absent=expanded donePanel=ok width=\(Int(panelWidth))")
}

private func spin(_ seconds: Double, until: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(seconds)
    while !until() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
}

private func mockCLI(_ mode: String) throws {
    check(Array(CommandLine.arguments.dropFirst()) == ["worktree", "ps", "--limit", "1000", "--json"])
    switch mode {
    case "hang":
        // A shell background child inherits the query process group.
        let script = "sleep 15 & echo $$ $! > probe; wait"
        execlShell(script)
    case "large", "over":
        let size = mode == "large" ? 4 : 17
        let blob = String(repeating: "x", count: size * 1024 * 1024)
        FileHandle.standardOutput.write(try packet([row("working", 10)], tree: ["preview": blob]))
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
    let largeStart = Date()
    check(try OrcaQuery().run(target("large")).map(\.light) == [.working])
    print("sizeMiB=4 elapsedMs=\(Int(-largeStart.timeIntervalSinceNow * 1000))")
    for fixture in [invalid, try target("over"), try target("unsupported"), try target("nonzero"), try target("blank")] {
        do { _ = try OrcaQuery().run(fixture); check(false) }
        catch let error as OrcaStatus { check(error == (fixture.cli.lastPathComponent == "unsupported" ? .unsupported : .unreadable)) }
    }
    print("sizeMiB=17 rejected=ok")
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
    guard CommandLine.arguments.count > 1 else { exit(2) }
    do {
        if CommandLine.arguments[1] == "worktree" {
            try mockCLI(URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent)
            return
        }
        check(home == "sandbox" && fm.fileExists(atPath: home))
        check(ProcessInfo.processInfo.environment["HOME"].map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath() == URL(fileURLWithPath: "user").resolvingSymlinksInPath()
        } == true)
        switch CommandLine.arguments[1] {
        case "--unit": try probes(); try unit()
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

// Adversarial cases from the first independent audit. No captured payloads.
private func probes() throws {
    var failures = 0
    func probe(_ label: String, _ passed: Bool, _ count: Int) {
        print("probe=\(label) pass=\(passed) count=\(count)")
        if !passed { failures += 1 }
    }
    let busy = row("working", 100)
    let done = row("done", 120)
    let userTrees: [(String, Object)] = [
        ("2-folder", ["workspaceKind": "folder-workspace", "repo": "Project"]),
        ("3-branch", ["parentWorktreeId": "parent", "parent": ["kind": "git"]]),
        ("3-cli", ["cliCreated": true]), ("3-released", ["botOwner": ["released": true]])]
    for (label, tree) in userTrees {
        var snap = OrcaSnapshot()
        snap.accept(try OrcaReport.decode(packet([busy], tree: tree)), now: Date())
        let working = snap.merging([]).map(\.light)
        snap.accept(try OrcaReport.decode(packet([done], tree: tree)), now: Date())
        probe(label, working == [.working] && snap.merging([]).map(\.light) == [.done], working.count)
    }
    var covered = 0
    for provider in ["claude", "dsh", "gemini", "opencode2", "pi", "omp", "future"] {
        var snap = OrcaSnapshot()
        var lights = [Light]()
        for var item in [busy, done] {
            item["agentType"] = provider
            snap.accept(try OrcaReport.decode(packet([item])), now: Date())
            lights += snap.merging([]).map(\.light)
        }
        if lights == [.working, .done] { covered += 1 }
    }
    probe("4-provider", covered == 7, covered)
    for (name, tree) in [("automation", ["automationCreated": true] as Object),
                         ("bot-repo", ["repo":"Bots", "workspaceKind":"folder-workspace"]),
                         ("bot", ["bot": "bot"]), ("bot-home", ["botHome": true])] {
        var snap = OrcaSnapshot()
        var leaks = 0
        for item in [busy, done] {
            snap.accept(try OrcaReport.decode(packet([item], tree: tree)), now: Date())
            leaks += snap.merging([]).count
        }
        probe("5-" + name, leaks == 0, leaks)
    }

    let engine = UUID().uuidString.lowercased()
    check(engine != sample)
    let native = ["ORCA_STRUCTURED_SESSION": "1", "ORCA_AGENT_SESSION_ID": sample]
    var snap = OrcaSnapshot()
    func poll(_ item: Object, at now: Date) throws {
        var agy = item
        agy["agentType"] = "antigravity"
        snap.accept(try OrcaReport.decode(packet([agy])), now: now)
    }
    try hook("working", "agy", id: engine, env: native)
    try poll(busy, at: Date())
    let first = snap.merging(hooks())
    probe("6A-sources", first.map(\.light) == [.working], first.count)
    try hook("done", "agy", id: engine, env: native)
    let before = snap.merging(hooks())
    probe("6B-beforePoll", before.count == 1, before.count)
    var watch = DoneWatch()
    let early = before.filter { $0.light == .done }.map(\.changed).max()
    if let early { watch.seenThrough = early }
    try poll(done, at: Date().addingTimeInterval(1.2))
    let completed = snap.merging(hooks()).filter { $0.light == .done }
    let latest = completed.map(\.changed).max()
    let shown = watch.stillOn(newest: latest, delay: -1, idleFor: 0)
    if let latest { watch.seenThrough = latest }
    try poll(done, at: Date().addingTimeInterval(3))
    let repeated = snap.merging(hooks()).map(\.changed).max()
    let relit = watch.stillOn(newest: repeated, delay: -1, idleFor: 0)
    probe("6C-dismiss", completed.count == 1 && shown == (early == nil) && !relit, completed.count)
    try hook("end", "agy", id: engine, env: native)

    // A pre-upgrade hook may already have written the engine's file.
    let db = home + "/Library/Application Support/orca/agy-sessions/fixture/conversations"
    try fm.createDirectory(atPath: db, withIntermediateDirectories: true)
    check(fm.createFile(atPath: db + "/" + engine + ".db", contents: Data()))
    try hook("working", "agy", id: engine)
    let path = lumenSessions + "/agy-" + engine
    try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-16)], ofItemAtPath: path)
    try poll(row("working", 130), at: Date().addingTimeInterval(16))
    let surviving = snap.merging(hooks())
    let exists = fm.fileExists(atPath: path)
    probe("6D-liveDB", exists && surviving.map(\.light) == [.working], exists ? 1 : 0)
    try hook("end", "agy", id: engine)
    for id in ["bot-group-member-" + UUID().uuidString, UUID().uuidString.lowercased()] {
        var env = native
        env["ORCA_AGENT_SESSION_ID"] = id
        var leaks = 0
        var child = OrcaSnapshot()
        for item in ["working","done"] {
            try hook(item, "codex", id: engine, env: env)
            var record = row(item, item == "working" ? 100 : 120, id: id)
            if !id.hasPrefix("bot-") { record["parentPaneKey"] = "parent" }
            child.accept(try OrcaReport.decode(packet([record])), now: Date())
            leaks += child.merging(hooks()).count
        }
        try hook("end", "codex", id: engine, env: env)
        probe(id.hasPrefix("bot-") ? "6E-bot" : "6E-child", leaks == 0, leaks)
    }
    for scenario in ["7A-truncated", "7B-archive", "7C-initializing"] {
        var partial = row("working", 100, id: UUID().uuidString)
        partial.removeValue(forKey: "mainAgent")
        let rows = scenario == "7C-initializing" ? [busy, partial] : [busy]
        var trees: [Object] = [["workspaceKind":"git", "hostId":"local", "isArchived":false,
                                "parentWorktreeId": NSNull(), "parent":NSNull(), "agents":rows]]
        if scenario == "7B-archive" { trees.append(["workspaceKind":"git", "isArchived":true, "agents":[]]) }
        let truncated = scenario == "7A-truncated"
        if truncated {
            trees += Array(repeating: ["workspaceKind":"git", "hostId":"local","agents":[],"isArchived":false], count: 199)
        }
        let data = try JSONSerialization.data(withJSONObject: ["ok":true, "result":["worktrees":trees,
            "totalCount":truncated ? 201 : trees.count, "truncated":truncated]])
        let lights = try? OrcaReport.decode(data).map(\.light)
        probe(scenario, lights == [.working], lights?.count ?? -1)
    }
    for pause in ["waiting", "blocked"] {
        var paused = OrcaSnapshot()
        var lights = [Light]()
        var active = false
        for item in [busy, row(pause, 110), done] {
            paused.accept(try OrcaReport.decode(packet([item])), now: Date())
            lights += paused.merging([]).map(\.light)
            if item["state"] as? String == pause { active = paused.active }
        }
        probe("8-" + pause, active && lights == [.working, .done], lights.count)
    }
    var partial = OrcaSnapshot()
    let full = try OrcaReport.decode(packet([busy]))
    partial.accept(full, now: Date())
    let omitted = OrcaPage(reports: [], truncated: true)
    partial.accept(omitted, now: Date())
    check(partial.merging([]).map(\.light) == [.working])
    partial.accept(omitted, now: Date())
    check(partial.merging([]).isEmpty)
    partial.accept(try OrcaReport.decode(packet([done])), now: Date())
    check(partial.merging([]).isEmpty)

    for pause in ["waiting", "blocked"] {
        var test = OrcaSnapshot()
        let waiting = try OrcaReport.decode(packet([row(pause, 110)]))
        let success = try OrcaReport.decode(packet([done]))
        test.accept(waiting, now: Date())
        test.accept(success, now: Date())
        check(test.merging([]).isEmpty)
        for reason in ["cancelled", "failed", "interrupted"] {
            test.accept(full, now: Date())
            test.accept(waiting, now: Date())
            var failed = row("done", 115)
            failed["mainAgent"] = ["state": "done", "outcome": reason, "stateStartedAt": 115]
            if reason == "interrupted" { failed["interrupted"] = true }
            test.accept(try OrcaReport.decode(packet([failed])), now: Date())
            check(test.merging([]).isEmpty)
            test.accept(success, now: Date())
            check(test.merging([]).isEmpty)
        }
        test.accept(full, now: Date())
        test.accept(waiting, now: Date())
        test.accept(success, now: Date())
        let stamp = test.merging([]).first?.changed
        test.accept(success, now: Date().addingTimeInterval(1))
        check(stamp != nil && stamp == test.merging([]).first?.changed)
    }
    print("partialGrace=ok pauseHistory=dark pauseFailures=dark repeatDone=stable")
    print("probeFailures=\(failures)")
    check(failures == 0)
}

private func completionCases(_ prefs: UserDefaults) throws {
    for key in ["glowAttention", "glowWorking", "glowDone", "keyboardAttention", "keyboardWorking", "keyboardDone"] {
        prefs.set(true, forKey: key)
    }
    let origin = Date()
    let job = Session(agent: "Codex", light: .working, changed: origin)
    let blue = Session(agent: "Codex", light: .attention, changed: origin)
    let done = Session(agent: "Orca", light: .done, changed: origin)
    let older = Session(agent: "Codex", light: .done, changed: origin.addingTimeInterval(-6))
    var lights = LightCoordinator()
    func step(_ items: [Session], _ seconds: Double, idle: Double = 0, display: Bool = true, connected: Bool = true) {
        lights.update(items, defaults: prefs, hasScreen: display, hasKeyboard: connected,
                      idleFor: idle, now: origin.addingTimeInterval(seconds))
    }
    func reset(_ screen: Double, _ keyboard: Double) {
        lights = LightCoordinator()
        prefs.set(screen, forKey: "doneScreenDelay")
        prefs.set(keyboard, forKey: "doneKeyboardDelay")
    }
    reset(0, -1)
    lights.baseline([older], now: origin)
    step([older], 0)
    check(lights.menu == .idle && lights.keys == .idle && lights.glow == .idle)
    lights.baseline([done], now: origin.addingTimeInterval(5))
    step([job, done, blue], 5)
    check(lights.menu == .attention && lights.glow == .attention && lights.keys == .attention)
    step([job, done], 6)
    check(lights.menu == .done && lights.glow == .done && lights.keys == .done)
    step([job, done], 60, idle: 80)
    check(lights.glow == .done && lights.keys == .done)
    step([job, done], 61)
    step([job, done], 64)
    check(lights.menu == .done && lights.glow == .working && lights.keys == .done)
    step([job, done], 69)
    check(lights.menu == .working && lights.glow == .working && lights.keys == .working)
    step([done], 70)
    check(lights.menu == .idle && lights.glow == .idle && lights.keys == .idle)
    reset(-1, 30)
    step([done, job], 0)
    step([done, job], 1)
    step([done, job], 10)
    check(lights.glow == .done)
    step([done, job], 31)
    check(lights.menu == .working)
    reset(0, 0)
    prefs.set(false, forKey: "keyboardWorking")
    prefs.set(false, forKey: "glowWorking")
    step([job, done], 0)
    step([job, done], 1)
    check(lights.top == .done && lights.glow == .done)
    step([job, done], 4)
    check(lights.top == .idle && lights.glow == .idle && lights.menu == .working)
    reset(-1, -1)
    step([done], 0)
    lights.dismiss(keyboardOnly: false)
    step([done], 1)
    check(lights.glow == .idle && lights.top == .done && lights.menu == .done)
    step([done], 2, connected: false)
    step([done], 3)
    check(lights.menu == .idle && lights.top == .idle)
    reset(-1, -1)
    step([older, done], 0)
    step([blue, older], 1)
    step([older], 2)
    check(lights.menu == .idle)
    step([], 3)
    step([done], 4)
    check(lights.menu == .idle)
    reset(-1, -1)
    prefs.set(false, forKey: "glowDone")
    prefs.set(false, forKey: "keyboardDone")
    step([done], 0, idle: 500)
    check(lights.menu == .done && lights.glow == .idle && lights.keys == .idle)
    step([done], 7, idle: 500)
    check(lights.menu == .done)
    step([done], 8, idle: 500)
    check(lights.menu == .idle)
    reset(-1, -1)
    prefs.set(true, forKey: "keyboardKeysBreathe")
    step([done], 0, display: false)
    check(lights.menu == .done && lights.top == .idle && lights.keys == .done)
    lights.dismiss(keyboardOnly: true)
    step([done], 1, display: false)
    check(lights.menu == .idle)
    reset(-1, -1)
    prefs.set(true, forKey: "glowDone")
    var snapshot = OrcaSnapshot()
    snapshot.accept(try OrcaReport.decode(packet([row("working", 1)])), now: origin)
    let page = try OrcaReport.decode(packet([row("done", 2)]))
    snapshot.accept(page, now: origin)
    step(snapshot.merging([]), 0)
    check(lights.menu == .done)
    lights.dismiss(keyboardOnly: true)
    snapshot.accept(page, now: origin.addingTimeInterval(4))
    step(snapshot.merging([]), 4)
    check(lights.glow == .done && lights.keys == .idle)
    lights.dismiss(keyboardOnly: false)
    snapshot.accept(page, now: origin.addingTimeInterval(8))
    step(snapshot.merging([]), 8)
    check(lights.menu == .idle)
    print("baseline5/blue/parallel/away/orangeDisabled/delay3+8+30/idle/dismiss/late/disconnect/menuOnly8=ok")
}

private func routingCases() throws {
    let id = UUID().uuidString.lowercased()
    let marker = lumenSessions + "/agy-" + id
    let log = lumenDir + "/lumen.log"
    let pane = ["ORCA_PANE_KEY": "pane"]
    let cli = home + "/.gemini/antigravity-cli"
    func send(_ state: String, _ fields: Object = [:], env: [String: String] = [:],
              args: [String] = [], omitID: Bool = false) throws {
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = args + [hookPath, state, "agy"]
        task.environment = ["HOME": URL(fileURLWithPath: home).path, "PATH": "/usr/bin:/bin"].merging(env) { _, new in new }
        var values = fields
        if !omitID { values["conversationId"] = id }
        values["prompt"] = canary
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: values))
        input.fileHandleForWriting.closeFile()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        check(task.terminationStatus == 0)
        let reply = try JSONSerialization.jsonObject(with: data) as? [String:String]
        if let event = fields["hookEventName"] as? String, ["PreToolUse", "Stop"].contains(event) {
            check(reply == ["decision":"allow"])
        }
    }
    let before = fm.contents(atPath: log)
    for env in [["ORCA_STRUCTURED_SESSION":"1"], ["AGENT_LUMEN_SKIP":"1"],
                ["ORCA_STRUCTURED_SESSION":"1", "ORCA_PANE_KEY":"pane","AGENT_LUMEN_SKIP":"1"]] {
        try send("attention", ["hookEventName":"PreToolUse"], env: env)
        try send("done", ["hookEventName":"Stop"], env: env, omitID: true)
        check(!fm.fileExists(atPath: marker) && fm.contents(atPath: log) == before)
    }
    try send("done", ["hookEventName":"Stop"], omitID: true)
    check(fm.contents(atPath: log) != before)
    func age(_ seconds: Double) throws {
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: marker)
    }
    for variant in ["antigravity-cli","antigravity-acp","antigravity-ide","antigravity"] {
        let root = home + "/.gemini/" + variant
        let db = root + "/conversations/" + id + ".db"
        let lock = root + "/presence/" + id + ".lock"
        let transcript: Object = ["transcriptPath": root + "/transcript", "hookEventName": "Stop"]
        try fm.createDirectory(atPath: root + "/conversations", withIntermediateDirectories: true)
        check(fm.createFile(atPath: db, contents: Data()))
        try send("working", env: pane)
        check(hooks().map(\.light) == [.working])
        try fm.createDirectory(atPath: root + "/presence", withIntermediateDirectories: true)
        try send("done", transcript, env: pane)
        check(!fm.fileExists(atPath: marker))
        try send("working")
        check(!fm.fileExists(atPath: marker))
        check(fm.createFile(atPath: lock, contents: Data()))
        try send("done", ["fullyIdle":false, "hookEventName":"Stop"])
        check(hooks().map(\.light) == [.working])
        try send("done", ["terminationReason":"TERMINAL_STEP_TYPE", "hookEventName":"Stop"])
        check(hooks().isEmpty)
        try send("done", transcript)
        check(hooks().map(\.light) == [.done])
        try fm.removeItem(atPath: lock)
        try age(1)
        check(hooks().count == 1)
        try age(3)
        check(hooks().isEmpty && !fm.fileExists(atPath: marker))
        try fm.removeItem(atPath: db)
        try send("working", transcript)
        check(!fm.fileExists(atPath: marker))
        try fm.removeItem(atPath: root)
    }
    try send("working")
    try age(14)
    check(hooks().count == 1)
    try age(16)
    check(hooks().isEmpty && !fm.fileExists(atPath: marker))
    try send("done")
    try age(16)
    check(hooks().map(\.light) == [.done])
    try send("done", ["terminationReason":"USER_CANCELED", "hookEventName":"Stop"])
    check(hooks().isEmpty)

    // Real Bash ancestors. Keep each wrapper alive until the hook has returned.
    for name in ["pdf2md", "all2md", "agy", "language_server", "ordinary"] {
        let script = """
        if [[ $1 == --app_data_dir ]]; then shift 2; fi
        if [[ $1 == --prompt ]]; then shift 2; fi
        echo $$ > \(name).pid
        /bin/bash "$@"
        exit $?
        """
        try script.write(toFile: name, atomically: true, encoding: .utf8)
    }
    for tool in ["pdf2md","all2md"] {
        try send("working", args: [tool, "agy"])
        check(!fm.fileExists(atPath: marker))
        try send("working")
        try send("done", ["hookEventName":"Stop"], args: [tool, "agy"])
        check(!fm.fileExists(atPath: marker))
    }
    let server = ["language_server", "--app_data_dir", "antigravity", "agy"]
    try send("working", ["transcriptPath":cli + "/x"], args: server)
    check(!fm.fileExists(atPath: marker))
    try send("working", ["transcriptPath":home + "/.gemini/antigravity/x"], args: server)
    let saved = try String(contentsOfFile: marker, encoding: .utf8)
    let inner = try String(contentsOfFile: "agy.pid", encoding: .utf8)
    check(saved == "working\n" + inner)
    check(hooks().isEmpty)
    try send("done", ["hookEventName":"Stop"], env: pane, args: ["ordinary","--prompt","/opt/pdf2md all2md agy","agy"])
    check(hooks().map(\.light) == [.done])
    let logs = try String(contentsOfFile: log, encoding: .utf8)
    check(!logs.contains(canary) && !logs.contains(id) && !logs.contains(home + "/.gemini/"))
    try send("end")
    print("routing/allow/variants=4 lock/absent/ages2+15/stop/ancestry/firstPID/ordinaryCLI/redaction=ok")
}