import AppKit
import AVFoundation
import FreefallClient
import FreefallCore

/// `freefall-client connect`: the full client stack without the menu-bar UI.
enum Connect {
    static var session: ClientSession?
    static var overlay: OverlayController?

    static func run(_ args: Args) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var cfg = SessionConfig()
        if let b = args.options["brain"] {
            let s = b.contains("/v1/") ? b : b.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/session"
            guard let u = URL(string: s) else { fail("--brain URL 无效") }
            cfg.brainURL = u
        }
        cfg.mode = args.mode(default: .background)
        cfg.driveConsent = args.flags.contains("drive-consent")
        if cfg.mode == .drive && !cfg.driveConsent { fail("操控模式需要 --drive-consent（它会移动你的真实指针）") }
        cfg.targetApp = args.app
        guard let capture = CaptureMode.resolve(args.options["capture"], targetApp: args.app) else {
            fail("未知 capture '\(args.options["capture"] ?? "")'（screen|app）")
        }
        if capture == .app && args.app == nil { fail("--capture app 需要 --target-app NAME") }
        cfg.captureMode = capture
        if let c = args.options["confirmations"] { cfg.confirmations = (c != "off") }
        cfg.capture.maxFPS = Double(args.options["fps"] ?? "4") ?? 4
        cfg.capture.cropToTarget = !args.flags.contains("full-display")
        cfg.captureEnabled = !args.flags.contains("no-capture")
        if let c = args.options["confirm"] { cfg.autoConfirm = (c == "yes") }
        cfg.flyToTargets = args.flags.contains("overlay")
        if let i = args.options["interrupt-on-input"] { cfg.interruptOnUserInput = (i == "yes") }
        if let t = args.options["pointer-tolerance"] {
            guard let tol = PointerTolerance(rawValue: t) else { fail("--pointer-tolerance 只能是 sensitive、standard 或 assistive") }
            cfg.pointerTolerance = tol
        }
        cfg.speakLive = args.flags.contains("speak")
        // --tts system|openai|off: speak `say` lines (off by default here).
        switch args.options["tts"] {
        case nil, "off": break
        case "system": cfg.speech = SpeechSettings(enabled: true, engine: .system)
        case "openai":
            cfg.speech = SpeechSettings(enabled: true, engine: .openai)
            cfg.speechKey = { ProcessInfo.processInfo.environment["OPENAI_API_KEY"] }
        case let t?: fail("未知 --tts '\(t)'（system|openai|off）")
        }
        if args.flags.contains("overlay") {
            let o = OverlayController()
            o.show()
            overlay = o
        }
        let s = ClientSession(config: cfg, overlay: overlay)
        let t0 = Date()
        func log(_ m: String) { print(String(format: "[%6.2f] ", Date().timeIntervalSince(t0)) + m); fflush(stdout) }
        var frames = 0
        s.events.log = log
        if cfg.captureEnabled {
            log(capture == .screen
                ? "捕获：整个屏幕（每个窗口）都会发送给核心服务及其模型；--capture app --target-app NAME 只发送一个应用"
                : "捕获：私密模式，仅 \(args.app ?? "?") 的窗口")
        }
        s.events.connected = { c in
            log("session.created \(c.session) brain=\(c.brain ?? "?") provider=\(c.provider ?? "?") decider=\(c.decider ?? "?")")
            if let text = args.options["text"] {
                // Give capture a moment so the brain has a frame to plan on.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { log("input.text.append \"\(text)\""); s.sendText(text) }
            }
            if args.flags.contains("live") || args.options["live-provider"] != nil {
                log("live.start \(args.options["live-provider"] ?? "(brain default)")")
                s.startLive(provider: args.options["live-provider"])
            }
        }
        s.events.liveState = { l in log("live \(l.on ? "on" : "off") \(l.provider ?? "")\(l.fps.map { " fps=\($0)" } ?? "")\(l.error.map { " error=\($0)" } ?? "")") }
        s.events.liveTranscript = { t in if t.final == true { log("\(t.role): \"\(t.text)\"") } }
        s.events.axQuery = { _, n, ms in log(String(format: "ax.query -> %d elements in %.0f ms", n, ms)) }
        s.events.disconnected = { why in log("已断开连接：\(why)"); exit(why.contains("1000") ? 0 : 3) }
        s.events.label = { l in log("label \(l.label)\(l.detail.map { " (\($0))" } ?? "")") }
        s.events.say = { log("say \"\($0)\"") }
        s.events.guide = { m in
            func f(_ v: CGFloat) -> String { String(format: "%.1f", Double(v)) }
            var line = "guide \(m.kind)"
            if let p = m.point { line += " at \(f(p.x)),\(f(p.y))" }
            if let r = m.rect { line += " rect \(f(r.minX)),\(f(r.minY)),\(f(r.width)),\(f(r.height))" }
            if let l = m.label { line += " label \"\(l)\"" }
            log(line)
            // With the overlay: where the companion is once the flight lands.
            if m.kind == "point", let o = overlay {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    let tip = o.model.pose.tip
                    let labels = o.model.ink.filter { $0.shape == "label" }.compactMap(\.text)
                    log("overlay landed at \(f(tip.x)),\(f(tip.y)) labels \(labels)")
                }
            }
        }
        s.events.task = { t in log("task \(t.task_id) \(t.state) \"\(t.title)\"") }
        s.events.error = { e in log("error \(e.code): \(e.message)") }
        s.events.clock = { c in
            log("clock \(c.cmd_id) obs=\(fmt(c.obs)) net=\(fmt(c.net)) inf=\(fmt(c.inf)) disp=\(fmt(c.disp)) app=\(fmt(c.app)) fb=\(fmt(c.fb))")
        }
        s.events.safety = { e, done in if done { log("safety \(e.cmd_id) \(e.outcome ?? "?")\(e.reason.map { ": \($0)" } ?? "")") } }
        s.events.frame = { f in
            frames += 1
            if frames == 1 || frames % 20 == 0 { log("frame seq=\(f.seq) \(f.width)x\(f.height) \(f.jpeg.count / 1024) KB") }
        }
        s.events.commandDone = { c, out in
            let obs = out.observed.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            log("cmd \(c.cmd_id) \(out.ok ? "ok" : "FAIL") \(c.line)  via=\(out.via)\(out.error.map { " error=\($0)" } ?? "") \(obs)")
        }
        session = s
        s.start()
        if let once = args.options["once"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + once) {
                log("\(once) 秒后完成；已发送帧 \(s.connection.sentFrames)，已发送事件 \(s.connection.sentEvents)")
                s.close()
                exit(0)
            }
        }
        app.run()
    }

    static func fmt(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "-" }
}

/// `freefall-client doctor`: permissions, displays, keyboard layout. Prompts for nothing.
enum Doctor {
    static func run() {
        func line(_ k: String, _ ok: Bool, _ note: String = "") { print("\(ok ? "ok  " : "MISS") \(k)\(note.isEmpty ? "" : "  (\(note))")") }
        line("屏幕录制", CGPreflightScreenCaptureAccess())
        line("辅助功能", AXPermission.trusted)
        line("发送事件", CGPreflightPostEventAccess())
        line("监听输入", CGPreflightListenEventAccess(), "在你触碰鼠标或键盘时停止所需")
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        line("麦克风", mic == .authorized, mic == .notDetermined ? "尚未请求" : "")
        for d in Displays.all() {
            let m = Displays.mapping(for: d)
            print("     显示器 \(d.id)：\(Int(d.widthPt))x\(Int(d.heightPt)) pt @\(d.scale)x 原点 \(Int(d.x)),\(Int(d.y)) -> 帧 \(m.shotW)x\(m.shotH)")
        }
        print("     键盘布局：\(KeyboardLayout.shared.currentLayoutID)  'a' -> 键 \(KeyboardLayout.shared.keyCode(for: "a").map(String.init) ?? "?")")
    }
}
