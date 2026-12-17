import AppKit
import FreefallClient
import FreefallCore

// freefall-client: headless Freefall client. Same stack as the app, no menu-bar UI.
//
//   freefall-client connect [--brain URL] [--mode background|dry-run|drive|guide] [--target-app NAME] [--capture screen|app]
//               [--confirmations on|off] [--fps 4] [--text "task"] [--overlay] [--drive-consent] [--once SECONDS]
//               [--tts system|openai|off]
//               [--live [--live-provider gemini-live:gemini-4-live] [--speak]]
//   freefall-client act [--mode ...] [--target-app NAME] LINE...      run lines locally (no brain)
//   freefall-client ax --app NAME [--depth N]                         print the AX tree
//   freefall-client locate --app NAME --id IDENT [--in-app-frame] [--rect]   element center (or x y w h) in frame pixels
//   freefall-client read --app NAME --id IDENT                        element value or title
//   freefall-client elements --app NAME [--mode ...] [LINE...]        the element table; run `press #N` lines on it
//   freefall-client overlay-demo [--seconds N] [--state all|...]      show the overlay states
//   freefall-client draw-shots --fixture PNG [--fixture-dark PNG] --out DIR   render every drawing offscreen
//   freefall-client doctor                                            permissions and displays
//   freefall-client update check|install|brain|rollback --app APP [--profile DIR] [--python PY]   built-in updates, no UI

struct Args {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ argv: [String]) {
        var i = 0
        let flagNames: Set<String> = ["overlay", "drive-consent", "json", "no-capture", "help", "no-ax", "sheet", "in-app-frame", "full-display", "live", "speak", "rect"]
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if let eq = key.firstIndex(of: "=") {
                    options[String(key[..<eq])] = String(key[key.index(after: eq)...])
                } else if flagNames.contains(key) {
                    flags.insert(key)
                } else if i + 1 < argv.count {
                    options[key] = argv[i + 1]
                    i += 1
                } else {
                    flags.insert(key)
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func mode(default d: InputMode = .dryRun) -> InputMode {
        guard let m = options["mode"] else { return d }
        guard let mode = InputMode(rawValue: m) else { fail("未知模式 '\(m)'（dry-run|background|drive|guide）") }
        return mode
    }

    var app: String? { options["app"] ?? options["target-app"] }
}

let usage = """
用法：freefall-client <命令> [选项]
  connect       连接到核心服务并执行它的命令
  act           在本地运行命令（无需核心服务）
  ax            打印某个应用的辅助功能树
  locate        以帧像素打印某个元素的中心位置
  read          打印某个元素的值
  elements      打印客户端发送的元素表；可按 id 对其操作
  overlay-demo  展示浮层状态（伙伴、气泡、状态胶囊、墨迹）
  draw-shots    在 FixtureApp 上离屏渲染每种绘图（PNG 文件）
  doctor        检查权限和显示器
  update        检查、下载、安装或回滚更新
"""

var argv = Array(CommandLine.arguments.dropFirst())
guard let sub = argv.first else {
    print(usage)
    exit(2)
}
argv.removeFirst()
let args = Args(argv)

switch sub {
case "ax":
    guard let app = args.app else { fail("ax 需要 --app") }
    Probe.dump(app: app, depth: Int(args.options["depth"] ?? "12") ?? 12)
case "locate":
    guard let app = args.app, let id = args.options["id"] else { fail("locate 需要 --app 和 --id") }
    let appFrame = args.flags.contains("in-app-frame")
    if args.flags.contains("rect") {
        let r = Probe.locateRect(app: app, id: id, appFrame: appFrame)
        print("\(r.x) \(r.y) \(r.w) \(r.h)")
    } else {
        let r = Probe.locate(app: app, id: id, appFrame: appFrame)
        print("\(r.x) \(r.y)")
    }
case "read":
    guard let app = args.app, let id = args.options["id"] else { fail("read 需要 --app 和 --id") }
    print(Probe.read(app: app, id: id))
case "act":
    if args.positional.isEmpty { fail("act 至少需要一条命令") }
    let mode = args.mode()
    if mode == .drive { fail("act 拒绝操控模式；请在明确同意后使用应用") }
    Probe.act(lines: args.positional, mode: mode, app: args.app, preferAX: !args.flags.contains("no-ax"))
case "hit":
    // freefall-client hit --app NAME X Y (frame pixels): what AX sees at a point.
    guard let app = args.app, args.positional.count == 2, let x = Double(args.positional[0]), let y = Double(args.positional[1]) else {
        fail("hit 需要 --app NAME X Y")
    }
    let root = AXNode.application(pid: Probe.app(app).processIdentifier)
    let g = Displays.mapping(for: Displays.main).toGlobal(x, y)
    let p = CGPoint(x: g.x, y: g.y)
    print("全局坐标 \(Probe.fmt(p))")
    print("命中测试：\(root.element(at: p)?.description ?? "nil")")
    if let n = root.elementOrDeepest(at: p) {
        print("细化结果：\(n.description) actions=\(n.actions) focusSettable=\(n.isSettable(kAXFocusedAttribute))")
    }
case "elements":
    // freefall-client elements --app NAME [--mode dry-run|background] ['press #2' ...]
    guard let app = args.app else { fail("elements 需要 --app") }
    let mode = args.mode()
    if mode == .drive { fail("elements 拒绝操控模式") }
    Probe.elements(app: app, lines: args.positional, mode: mode)
case "doctor":
    Doctor.run()
case "connect":
    Connect.run(args)
case "overlay-demo":
    OverlayDemo.run(args)
case "draw-shots":
    DrawShotsCommand.run(args)
case "update":
    UpdateCommand.run(args)
case "-h", "--help", "help":
    print(usage)
default:
    print(usage)
    exit(2)
}
