import FreefallClient
import FreefallCore
import SwiftUI

/// Settings: 700 x 520, sidebar + grouped forms.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", voice = "Voice", models = "Models", safety = "Safety", shortcuts = "Shortcuts", privacy = "Privacy", about = "About"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "通用"
            case .voice: return "语音"
            case .models: return "模型"
            case .safety: return "安全"
            case .shortcuts: return "快捷键"
            case .privacy: return "隐私"
            case .about: return "关于"
            }
        }
        var icon: (String, Color) {
            switch self {
            case .general: return ("gearshape.fill", .gray)
            case .voice: return ("mic.fill", P.canopy)
            case .models: return ("cpu", P.sky)
            case .safety: return ("shield.fill", P.hold)
            case .shortcuts: return ("command", .gray)
            case .privacy: return ("lock.fill", P.landed)
            case .about: return ("info", .gray)
            }
        }
    }

    @ObservedObject var state: AppState
    @ViewState var pane: Pane? = .general
    @StateObject var mic = MicrophonePermission()
    @StateObject var appNotes = AppNotesModel()
    @ViewState var noteApp = ""
    @ViewState var noteText = ""
    /// The app whose notes Remove is about to delete (asks first).
    @ViewState var removeNotesApp: String?

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $pane) { p in
                Label {
                    Text(p.title).font(T.body)
                } icon: {
                    Image(systemName: p.icon.0).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(p.icon.1.opacity(0.85)))
                }
                .tag(p)
            }
            .navigationSplitViewColumnWidth(170)
        } detail: {
            Group {
                switch pane ?? .general {
                case .general: general
                case .models: models
                case .safety: safety
                case .privacy: privacy
                case .shortcuts: shortcuts
                case .voice: voice
                case .about: about
                }
            }
            .formStyle(.grouped)
            .toggleStyle(CanopySwitch())
            .safeAreaInset(edge: .top, spacing: 0) {
                Text((pane ?? .general).title).font(T.title).foregroundStyle(P.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 14)
            }
        }
        .tint(P.canopy)
        .frame(width: 700, height: 520)
    }

    var general: some View {
        Form {
            Section(header: FormHeader("行为")) {
                LabeledContent("输入模式") {
                    ModeSegments(mode: $state.mode, driveAllowed: state.driveConsent).frame(width: 320)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("速度")
                        Spacer()
                        Text("谨慎").font(T.caption).foregroundStyle(P.ink3)
                        Slider(value: $state.speed, in: 0...1, step: 0.5).frame(width: 150)
                        Text("快速").font(T.caption).foregroundStyle(P.ink3)
                    }
                    Text("「谨慎」会在每一步后等待屏幕稳定下来。").font(T.callout).foregroundStyle(P.ink2)
                }
                Toggle("显示小伙伴", isOn: $state.showBuddy)
                Toggle("空闲时跟随我的光标", isOn: $state.followCursor)
            }
            Section(header: FormHeader("屏幕绘图")) {
                Toggle(isOn: $state.drawingOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许 Freefall 在我的屏幕上绘图")
                        Text("方框、箭头、编号步骤、注释和书面回答。按 Esc 可清除；点按任意一处可将其关闭。")
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Toggle(isOn: $state.drawingsVisible) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许模型看到自己的绘图")
                        Text("开启时：绘图会出现在截图中，模型可以检查自己画的位置。私密模式从不包含绘图。")
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Picker("指针速度", selection: $state.cursorSpeed) {
                    Text("慢").tag(Theme.Buddy.Speed.slow)
                    Text("正常").tag(Theme.Buddy.Speed.normal)
                    Text("快").tag(Theme.Buddy.Speed.fast)
                }
                .pickerStyle(.segmented)
            }
            startupSection
            safetySection
            brainSection
            Section(header: FormHeader("设置")) {
                LabeledContent("首次设置") {
                    Button("重新运行首次设置") { state.runOnboarding() }
                        .accessibilityHint("从头打开首次设置。你的设置和同意状态保持不变。")
                }
            }
        }
    }

    var safetySection: some View {
        Section(header: FormHeader("安全")) {
            Toggle(isOn: $state.confirmRisky) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("发送、删除、付款或输入密码前先询问")
                    Text("其他操作不会询问。关闭后，Freefall 从不询问。").font(T.callout).foregroundStyle(P.ink2)
                }
            }
            Stepper(value: $state.countdown, in: 1...10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text("倒计时"); Spacer(); Text("\(state.countdown) 秒").font(T.mono.monospacedDigit()).foregroundStyle(P.ink2) }
                    Text("确认等待的时长。如果你不选择「立即」，Freefall 就不会执行。").font(T.callout).foregroundStyle(P.ink2)
                }
            }
            Toggle(isOn: $state.driveConsent) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("允许操控模式")
                    Text("操控模式使用你真正的鼠标和键盘。连按两次 Esc 停止。").font(T.callout).foregroundStyle(P.ink2)
                }
            }
            LabeledContent("停止") { Text("连按两次 Esc，始终有效").foregroundStyle(P.ink2) }
            VStack(alignment: .leading, spacing: 4) {
                Picker("指针容差", selection: $state.pointerTolerance) {
                    ForEach(PointerTolerance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(state.pointerTolerance.note + "用于操控和演练模式。").font(T.callout).foregroundStyle(P.ink2)
            }
        }
    }

    var brainSection: some View {
        Section(header: FormHeader("核心服务")) {
            LabeledContent("核心服务") {
                HStack(spacing: 8) {
                    statusDot
                    TextField("", text: $state.brainURL).font(T.mono).textFieldStyle(.roundedBorder).frame(width: 230)
                    if case .unreachable = state.status { Button("重试") { state.connect() } }
                }
            }
            if let note = state.brainNote {
                Text(note).font(T.callout).foregroundStyle(P.ink2).textSelection(.enabled)
            }
            Toggle(isOn: $state.autoStartBrain) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动启动核心服务")
                    Text("当本地核心服务地址无响应时，Freefall 会用你的模型和密钥启动一个。")
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
            LabeledContent("供应商和模型") {
                HStack {
                    Picker("", selection: Binding(get: { state.provider }, set: { name in
                        state.provider = name
                        state.model = BrainLaunch.provider(named: name).defaultModel
                        state.brainSettingsChanged()
                    })) {
                        ForEach(BrainLaunch.providers, id: \.name) { Text($0.name).tag($0.name) }
                    }.labelsHidden().frame(width: 110)
                    TextField("", text: $state.model).font(T.mono).textFieldStyle(.roundedBorder).frame(width: 130)
                        .onSubmit { state.brainSettingsChanged() }
                }
            }
            ChatGPTPlanRow(state: state)
        }
    }

    var statusDot: some View {
        let (text, color): (String, Color) = {
            switch state.status {
            case .connected: return ("已连接", P.landed)
            case .connecting: return ("正在连接", P.hold)
            case .unreachable: return ("无法连接", P.cutaway)
            case .off: return ("未连接", P.ink3)
            }
        }()
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(T.caption).foregroundStyle(P.ink2)
        }
    }

    @ViewState var keyDraft = KeychainDraft()
    @ViewState var keyAccount = "OPENAI_API_KEY"

    var models: some View {
        Form {
            brainSection
            Section(header: FormHeader("API 密钥")) {
                Picker("密钥", selection: $keyAccount) {
                    ForEach(BrainLaunch.keyAccounts, id: \.self) { Text($0).font(T.mono) }
                }
                .onChange(of: keyAccount) { _, _ in
                    keyDraft = KeychainDraft()
                }
                if KeychainStore.has(account: keyAccount) && !keyDraft.replacing {
                    LabeledContent("已保存在钥匙串中") {
                        Button("替换") { keyDraft.beginReplacement() }
                    }
                } else {
                    HStack {
                        SecureField("粘贴密钥", text: $keyDraft.value)
                        Button("保存") {
                            if keyDraft.save(using: { KeychainStore.save($0, account: keyAccount) }) {
                                state.keySaved(account: keyAccount)
                            }
                        }.disabled(!keyDraft.canSave)
                    }
                }
                if keyDraft.saveFailed { Text("无法保存到钥匙串。请重试。").foregroundStyle(.red) }
                Text("密钥保留在你的登录钥匙串中。Freefall 只把所选模型的密钥（以及用于语音的 OpenAI 密钥）作为环境变量交给它在这台 Mac 上启动的核心服务：绝不通过网络发送，绝不写入文件或日志。保存密钥或更换模型会重启该核心服务。你自行启动的或远程的核心服务使用其自身的环境变量。")
                    .font(T.callout).foregroundStyle(P.ink2)
            }
        }
    }

    var safety: some View { Form { safetySection } }

    var privacy: some View {
        Form {
            Section(header: FormHeader("离开这台 Mac 的内容")) {
                Picker("共享", selection: $state.captureMode) {
                    Text("整个屏幕").tag(CaptureMode.screen)
                    Text("私密模式：一个应用").tag(CaptureMode.app)
                }
                if state.captureMode == .app {
                    Picker("要共享的应用", selection: $state.privateApp) {
                        Text("选择一个应用").tag("")
                        ForEach(Self.appChoices(state.privateApp), id: \.self) { Text($0).tag($0) }
                    }
                }
                Text(state.sendingText + "。").font(T.callout).foregroundStyle(P.ink2)
                Text(state.captureMode == .screen
                     ? "Freefall 运行期间，你正在使用的显示器上的每个窗口都会流式发送给模型，你的语音和正在使用的应用的文字也会发送。"
                     : "只发送该应用的窗口；其他内容都会被遮黑，Freefall 也只在该应用中读取和操作。")
                    .font(T.callout).foregroundStyle(P.ink2)
                if state.companion.memoryEnabled {
                    Text(state.shownRecipients.isEmpty ? Disclosure.memoryLocal : Disclosure.memorySent)
                        .font(T.callout).foregroundStyle(P.ink2)
                }
                if appNotes.answer.enabled, !appNotes.answer.apps.isEmpty {
                    Text(Disclosure.appNotesLine(recipient: state.notesRecipient))
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
            Section(header: FormHeader("模型能看到什么")) {
                Toggle("允许模型看到 Freefall", isOn: $state.letModelSeeFreefall)
                Text("关闭时：小伙伴、悬浮提示和弹出窗口不会出现在屏幕捕获中。").font(T.callout).foregroundStyle(P.ink2)
            }
            memorySection
            appNotesSection
            Section(header: FormHeader("权限")) {
                permissionRow("屏幕录制", CGPreflightScreenCaptureAccess()) {
                    PermissionsModel.open("Privacy_ScreenCapture")
                }
                permissionRow("辅助功能", AXIsProcessTrusted()) {
                    PermissionsModel.open("Privacy_Accessibility")
                }
                permissionRow("麦克风", mic.status == .authorized,
                              button: mic.status == .notDetermined ? "允许" : "打开") {
                    Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
                }
                .disabled(mic.requesting)
                .onAppear { mic.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    mic.refresh()
                }
            }
        }
    }

    /// Running apps for the Private mode picker, keeping the saved one listed.
    static func appChoices(_ saved: String) -> [String] {
        var apps = AppState.shareableApps()
        if !saved.isEmpty, !apps.contains(saved) { apps.insert(saved, at: 0) }
        return apps
    }

    func permissionRow(_ name: String, _ ok: Bool, button: String = "打开", action: @escaping () -> Void) -> some View {
        LabeledContent(name) {
            HStack {
                Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? P.landed : P.ink3)
                Button(button, action: action)
            }
        }
    }

    var shortcuts: some View {
        Form {
            Section(header: FormHeader("按键")) {
                LabeledContent("按住说话") {
                    ShortcutRecorder(current: state.companion.talk, others: [state.companion.stop, state.companion.open],
                                     clearable: false) { s in
                        if let s { state.companion.talk = s }
                    }
                }
                LabeledContent("打开命令框") {
                    ShortcutRecorder(current: state.companion.open, others: [state.companion.talk, state.companion.stop],
                                     clearable: true) { s in
                        state.companion.open = s
                    }
                }
                if let note = state.openShortcutNote { Text(note).font(T.callout).foregroundStyle(P.cutaway) }
                LabeledContent("停止一切") { Keycap(text: "Esc Esc") }
                LabeledContent("也可用来停止") {
                    ShortcutRecorder(current: state.companion.stop, others: [state.companion.talk, state.companion.open],
                                     clearable: true) { s in
                        state.companion.stop = s
                    }
                }
                LabeledContent("确认 / 取消") { HStack { Keycap(text: "Return"); Keycap(text: "Esc") } }
                if let note = state.shortcutNote { Text(note).font(T.callout).foregroundStyle(P.cutaway) }
                Text("连按两次 Esc 始终停止一切，且无法更改。macOS 已占用的快捷键（Spotlight、截屏、切换应用等）会被拒绝。")
                    .font(T.callout).foregroundStyle(P.ink2)
                if state.companion.talk != .defaultTalk {
                    Button("恢复 ⌃Space") { state.companion.talk = .defaultTalk }.buttonStyle(LinkButton())
                }
            }
        }
    }

    @ViewState var microphoneList: [AudioInputDevice] = []

    var voice: some View {
        Form {
            Section(header: FormHeader("语音")) {
                Picker("麦克风", selection: Binding(get: { state.companion.microphoneUID ?? "" },
                                                        set: { state.companion.microphoneUID = $0.isEmpty ? nil : $0 })) {
                    Text("系统默认").tag("")
                    ForEach(microphoneList) { Text($0.name).tag($0.uid) }
                    if let uid = state.companion.microphoneUID, MicrophoneChoice.resolve(uid: uid, in: microphoneList) == nil {
                        Text("未连接（系统默认）").tag(uid)
                    }
                }
                LabeledContent("格式") { Text("24 kHz 单声道，40 ms 分片").font(T.mono).foregroundStyle(P.ink2) }
                Text("按住说话键期间麦克风开启，Live 开启期间保持开启。所选麦克风被拔出时，会回退到系统默认。")
                    .font(T.callout).foregroundStyle(P.ink2)
            }
            Section(header: FormHeader("语音转文字")) {
                Toggle(isOn: Binding(get: { state.voiceLocal }, set: { on in state.setVoiceLocal(on) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("语音保留在这台 Mac 上")
                        Text("你的语音由这台 Mac 上的 Whisper 服务器（\(BrainLaunch.Voice.localURL)）转成文字，绝不发送到云端服务。你的请求文字仍会发送给所选模型。此项开启期间，Live 模式保持关闭，因为它会把你的语音流式发送给其模型。服务器只需设置一次：见 README 的 “Voice that stays on your Mac” 一节。")
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Picker("语言", selection: Binding(get: { state.voiceLanguage }, set: { code in
                    state.voiceLanguage = code
                    state.brainSettingsChanged()
                })) {
                    ForEach(BrainLaunch.Voice.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                Text("你说话的语言。它会传给语音转文字，并告诉模型如何理解你的请求。适用于 Freefall 启动的核心服务。")
                    .font(T.callout).foregroundStyle(P.ink2)
            }
            SpeechRecognitionSection(state: state)
            Section(header: FormHeader("语音回复")) {
                Toggle(isOn: $state.voiceOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("朗读回复")
                        Text("默认关闭。回答始终会显示在屏幕上；开启后还会朗读出来。")
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Picker("语音引擎", selection: $state.voiceEngine) {
                    Text("在这台 Mac 上").tag(SpeechSettings.Engine.system)
                    Text("OpenAI（云端）").tag(SpeechSettings.Engine.openai)
                }
                .disabled(!state.voiceOn)
                .onChange(of: state.voiceEngine) { _, _ in state.voiceName = "" }
                Picker("声音", selection: $state.voiceName) {
                    Text("默认").tag("")
                    if state.voiceEngine == .system {
                        ForEach(SystemSpeech.voices, id: \.id) { v in Text(v.name).tag(v.id) }
                    } else {
                        ForEach(SpeechSettings.cloudVoices, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                .disabled(!state.voiceOn)
                HStack {
                    Text("语速")
                    Spacer()
                    Text("慢").font(T.caption).foregroundStyle(P.ink3)
                    Slider(value: $state.voiceRate, in: 0...1).frame(width: 150)
                    Text("快速").font(T.caption).foregroundStyle(P.ink3)
                }
                .disabled(!state.voiceOn)
                LabeledContent("测试") {
                    Button("播放测试回复") { state.playTestReply() }
                        .accessibilityHint("用所选声音朗读一句示例。无需麦克风。")
                }
                .disabled(!state.voiceOn)
                Text(state.voiceEngine == .system
                     ? "在这台 Mac 上朗读：无需密钥，没有内容离开你的电脑。按说话键或 Esc 可立即停止。"
                     : (KeychainStore.has(account: "OPENAI_API_KEY")
                        ? "每条回复的文字会使用你的 OpenAI 密钥发送给 OpenAI，并边接收边播放。按说话键或 Esc 可立即停止。"
                        : "需要 OpenAI 密钥（设置 > 模型）。在此之前，回复在这台 Mac 上朗读。"))
                    .font(T.callout).foregroundStyle(P.ink2)
            }
        }
        .onAppear { microphoneList = state.microphones.inputDevices() }
    }

    @ViewState var launchAtLogin = false
    @ViewState var launchNote: String?

    var startupSection: some View {
        Section(header: FormHeader("启动")) {
            Toggle("登录时打开 Freefall", isOn: Binding(get: { launchAtLogin }, set: { on in
                state.loginItem.set(on)
                launchAtLogin = state.loginItem.isOn
                launchNote = state.loginItem.note
            }))
            if let launchNote { Text(launchNote).font(T.callout).foregroundStyle(P.ink2) }
            Toggle(isOn: $state.updateDaily) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("每天检查一次更新")
                    Text("向 GitHub 查询是否有更新的已签名版本，只会通知你；未经你同意不会下载任何内容。关闭时：Freefall 只在你从菜单栏图标的右键菜单中选择「检查更新」时才检查。")
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
        }
        .onAppear {
            launchAtLogin = state.loginItem.isOn
            launchNote = state.loginItem.note
        }
    }

    @ViewState var memoryContents = MemoryStore.Contents()

    var memorySection: some View {
        Section(header: FormHeader("记忆")) {
            Toggle(isOn: $state.companion.memoryEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("记住我最近的任务和偏好")
                    Text("只保存在这台 Mac 的 ~/.freefall/memory.json 中（仅你可读）。每次请求时，一份简短摘要会发送给所选模型，以便它结合你的上下文做规划。其他内容不会离开这台 Mac。")
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
            if memoryContents.isEmpty {
                Text("尚未记住任何内容。").font(T.callout).foregroundStyle(P.ink3)
            } else {
                ForEach(memoryContents.preferences) { e in
                    LabeledContent("偏好") { Text(e.text).font(T.callout).lineLimit(2).textSelection(.enabled) }
                }
                ForEach(memoryContents.tasks) { e in
                    LabeledContent("任务") { Text(e.text).font(T.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                }
            }
            Button("清除记忆") {
                state.clearMemory()
                memoryContents = state.memory.load()
            }
            .disabled(memoryContents.isEmpty)
        }
        .onAppear { memoryContents = state.memory.load() }
    }

    /// Per-app notes (#143): the brain keeps them and sends an app's notes
    /// only while that app is the one Freefall works in or the one in front.
    var appNotesSection: some View {
        Section(header: FormHeader("单个应用的注释")) {
            Text("模型只在一个应用中遵循的指示，例如在邮件应用中如何签署邮件。某个应用的注释只会在 Freefall 正在该应用中工作、或该应用位于最前时随请求发送，绝不用于其他应用。注释绝不会关闭确认。")
                .font(T.callout).foregroundStyle(P.ink2)
            Text(Disclosure.appNotesLine(recipient: state.notesRecipient)).font(T.callout).foregroundStyle(P.ink2)
            if !appNotes.answer.enabled {
                Text("核心服务配置中已关闭注释（app_notes = false），因此不会发送任何注释。")
                    .font(T.callout).foregroundStyle(P.ink3)
            }
            ForEach(appNotes.answer.appNames, id: \.self) { app in
                LabeledContent(app) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            // Keyed by position, never by the text: two equal notes
                            // would make SwiftUI log a fault that quotes them.
                            ForEach(Array((appNotes.answer.apps[app] ?? []).enumerated()), id: \.offset) { _, line in
                                Text(line).font(T.callout).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        Button("移除") { removeNotesApp = app }
                            .disabled(appNotes.working)
                    }
                }
            }
            Picker("应用", selection: $noteApp) {
                Text("选择一个正在运行的应用").tag("")
                ForEach(appNotes.choices, id: \.self) { Text($0).tag($0) }
            }
            TextField("注释", text: $noteText, prompt: Text("一行，最多 200 个字符"))
            Button("添加注释") {
                appNotes.add(app: noteApp, note: noteText) { ok in if ok { noteText = "" } }
            }
            .disabled(appNotes.working || noteApp.isEmpty || noteText.trimmingCharacters(in: .whitespaces).isEmpty)
            if let why = appNotes.error { Text(why).font(T.callout).foregroundStyle(.red) }
        }
        .confirmationDialog(
            "移除 \(removeNotesApp ?? "此应用") 的全部注释？",
            isPresented: Binding(get: { removeNotesApp != nil }, set: { if !$0 { removeNotesApp = nil } }),
            titleVisibility: .visible
        ) {
            Button("移除全部注释", role: .destructive) {
                if let app = removeNotesApp { appNotes.remove(app: app) }
                removeNotesApp = nil
            }
            Button("取消", role: .cancel) { removeNotesApp = nil }
        } message: {
            Text("此应用的每条注释都会被删除，且无法撤销。")
        }
        .onAppear {
            appNotes.refreshChoices()
            appNotes.refresh()
        }
    }

    var about: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    DropMark(size: 36)
                    VStack(alignment: .leading) {
                        Text("Freefall").font(T.title)
                        Text("版本 \(Freefall.version)。开源，不绑定特定模型。").font(T.callout).foregroundStyle(P.ink2)
                    }
                }
            }
        }
    }
}
