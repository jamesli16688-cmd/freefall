import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// First run: seven screens, one idea each (FreefallCore `OnboardingFlow`
/// holds the order and the gates). 720 x 660, hidden title bar.
///
/// Gates kept from before: nothing is captured or sent before the disclosure
/// is accepted for everyone who would receive data (`AppState.connect()`
/// still refuses on its own), Skip never passes the disclosure or the
/// permissions page, and the only step that can send (a dry run on your own
/// screen) needs the consent at that moment.
struct OnboardingView: View {
    @ObservedObject var state: AppState
    @StateObject var perms = PermissionsModel()
    @StateObject var mic = MicrophonePermission()
    @ViewState var flow: OnboardingFlow
    @ViewState var keyDraft = KeychainDraft()
    @ViewState var apps: [String] = []
    @ViewState var guide: GuidePhase
    @ViewState var guideTask: Task<Void, Never>?
    @ViewState var launchAtLogin = false
    @ViewState var launchNote: String?
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.colorScheme) var scheme
    @Environment(\.onboardingStatic) var isStatic
    @ScaledMetric(relativeTo: .largeTitle) var titleSize: CGFloat = 32
    @ScaledMetric(relativeTo: .title3) var subtitleSize: CGFloat = 16
    /// Screenshots only: Accessibility, Screen Recording, Microphone as shown.
    var previewGrants: [Bool]?
    var finish: () -> Void

    static let size = CGSize(width: 720, height: 700)
    static let heroHeight: CGFloat = 168

    init(state: AppState, flow: OnboardingFlow = OnboardingFlow(), guide: GuidePhase = .idle,
         previewGrants: [Bool]? = nil, finish: @escaping () -> Void = {}) {
        self.state = state
        _flow = State(initialValue: flow)
        _guide = State(initialValue: guide)
        self.previewGrants = previewGrants
        self.finish = finish
    }

    var facts: OnboardingFlow.Facts { OnboardingFlow.Facts(consentCovered: state.disclosureAccepted) }

    var body: some View {
        ZStack {
            OB.surface
            Group {
                if flow.step == .welcome { welcome } else { stepPage }
            }
            .id(flow.step)
            .transition(pageTransition)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .ignoresSafeArea()
        .onAppear {
            perms.poll()
            mic.refresh()
            apps = SettingsView.appChoices(state.privateApp)
            launchAtLogin = state.loginItem.isOn
            launchNote = state.loginItem.note
        }
        .onDisappear {
            perms.stopPolling()
            guideTask?.cancel()
            state.testVoice?.stop()
        }
        // Back from System Settings: pick up a switch turned on there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            mic.refresh()
            perms.refresh()
        }
    }

    var pageTransition: AnyTransition {
        reduceMotion ? .opacity
            : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                          removal: .move(edge: .leading).combined(with: .opacity))
    }

    var pageAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.88)
    }

    // MARK: - Moves

    func move(_ change: (inout OnboardingFlow) -> Bool) {
        var f = flow
        guard change(&f) else { return }
        if f.finished { complete(); return }
        withAnimation(pageAnimation) { flow = f }
    }

    func primary() {
        switch flow.step {
        case .share:
            state.acceptDisclosure()
            move { $0.next(facts) }
        default:
            move { $0.next(facts) }
        }
    }

    func complete() {
        guideTask?.cancel()
        state.testVoice?.stop()
        state.onboarded = true
        finish()
    }

    var primaryTitle: String {
        switch flow.step {
        case .welcome: return "开始使用"
        case .share: return "我知道了"
        case .firstTry: return "完成"
        default: return "继续"
        }
    }

    var primaryEnabled: Bool {
        switch flow.step {
        case .share: return !(state.captureMode == .app && state.sharedApp == nil)
        case .firstTry: return flow.canFinish(facts)
        default: return true
        }
    }

    var primaryHint: String {
        switch flow.step {
        case .share: return "同意发送的内容和接收方，然后前往「权限」。在此之前不会发送任何内容。"
        case .firstTry: return "完成设置。之后可以在设置中更改所有这些内容。"
        default: return "前往\(OnboardingStep(rawValue: flow.step.rawValue + 1)?.name ?? "下一步")"
        }
    }

    // MARK: - Layout

    var welcome: some View {
        ZStack {
            OB.sky(scheme)
            WelcomeArt(reduceMotion: reduceMotion || isStatic).accessibilityHidden(true)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Text("Freefall")
                    .font(.system(size: titleSize * 1.75, weight: .bold)).tracking(-1.5)
                    .foregroundStyle(OB.heroInk)
                    .obLabel("Freefall")
                    .accessibilityAddTraits(.isHeader)
                Text("说出你想做的事。\nFreefall 会查看你的屏幕并完成它。")
                    .font(.system(size: subtitleSize * 1.35, weight: .medium))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(OB.heroInk)
                    .padding(.top, 10)
                    .fixedSize(horizontal: false, vertical: true)
                Button(primaryTitle) { primary() }
                    .buttonStyle(OBPrimaryButton())
                    .keyboardShortcut(.defaultAction)
                    .obControl(primaryTitle, hint: "开始设置：六个简短步骤。按 Return 也可以。")
                    .padding(.top, 28)
                Spacer(minLength: 0)
                Text("六个简短步骤。之后可以在设置中更改任何内容。")
                    .font(.system(.callout, weight: .medium)).foregroundStyle(OB.heroInk)
                    .padding(.bottom, 26)
            }
            .padding(.horizontal, 48)
            .padding(.top, 150)
        }
    }

    /// The model page carries the most; its sky band is shorter.
    var heroHeight: CGFloat { flow.step == .model ? 124 : Self.heroHeight }

    var stepPage: some View {
        VStack(spacing: 0) {
            hero.frame(height: heroHeight).frame(maxWidth: .infinity).clipped().accessibilityHidden(true)
            progress.padding(.horizontal, 40).padding(.top, 16)
            scrolling {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    stepBody.padding(.top, 16)
                }
                .padding(.horizontal, 40)
                .padding(.top, 12)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Rectangle().fill(OB.line).frame(height: 1).accessibilityHidden(true)
            footer.padding(.horizontal, 40).padding(.vertical, 14)
        }
    }

    /// A ScrollView in the app (large text never clips); plain in the PNG
    /// renderer, which cannot draw AppKit-backed views.
    @ViewBuilder func scrolling<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        if isStatic {
            content().frame(minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollView { content() }.frame(maxHeight: .infinity)
        }
    }

    var progress: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                ForEach(OnboardingStep.allCases.dropFirst(), id: \.self) { s in
                    Capsule()
                        .fill(s <= flow.step ? OB.action : OB.line)
                        .frame(width: s == flow.step ? 28 : 14, height: 5)
                }
            }
            Text("第 \(flow.step.rawValue) 步，共 \(OnboardingFlow.count - 1) 步  ·  \(flow.step.name)")
                .font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Spacer()
        }
        .accessibilityElement(children: .ignore)
        .obLabel("第 \(flow.step.rawValue) 步，共 \(OnboardingFlow.count - 1) 步：\(flow.step.name)")
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(copy.title)
                .font(.system(size: titleSize, weight: .bold)).tracking(-0.6)
                .foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
                .obLabel(copy.title)
                .accessibilityAddTraits(.isHeader)
            Text(copy.subtitle)
                .font(.system(size: subtitleSize))
                .foregroundStyle(OB.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var footer: some View {
        HStack(spacing: 14) {
            if flow.canGoBack {
                Button { move { $0.back() } } label: {
                    Label("返回", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                }
                .buttonStyle(OBTextButton())
                .keyboardShortcut(.cancelAction)
                .obControl("返回", hint: "回到上一步。按 Esc 也可以返回。")
            }
            Spacer()
            if let note = footerNote {
                Text(note).font(.system(.callout, weight: .medium)).foregroundStyle(OB.ink2)
            }
            if flow.canSkip {
                Button("跳过") { move { $0.skip(facts) } }
                    .buttonStyle(OBTextButton())
                    .obControl("跳过", hint: skipHint)
            }
            Button(primaryTitle) { primary() }
                .buttonStyle(OBPrimaryButton())
                .keyboardShortcut(.defaultAction)
                .disabled(!primaryEnabled)
                .obControl(primaryTitle, hint: primaryHint + "按 Return 也可以。")
        }
    }

    var skipHint: String {
        if let target = flow.skipTarget(facts) { return "保留默认设置并前往\(target.name)" }
        return "保留默认设置并完成设置"
    }

    var footerNote: String? {
        switch flow.step {
        case .permissions: return "已允许 \(grantedCount) / 3"
        case .firstTry where !flow.canFinish(facts): return "请先同意发送的内容"
        default: return nil
        }
    }

    // MARK: - Copy

    struct Copy { let title, subtitle: String }

    var copy: Copy {
        switch flow.step {
        case .welcome: return Copy(title: "Freefall", subtitle: "")
        case .model: return Copy(title: "选择你的模型", subtitle: "它负责规划每一步。每个选项都会说明谁会收到你的数据。")
        case .share: return Copy(title: "发送什么、发给谁", subtitle: "在你同意之前，没有任何内容离开这台 Mac。")
        case .permissions: return Copy(title: "让 Freefall 查看、聆听和操作", subtitle: "每一项都会打开系统设置中的相应页面。")
        case .voice: return Copy(title: "和它说话", subtitle: "回答会以文字显示在屏幕上。是否朗读由你决定。")
        case .modes: return Copy(title: "它如何与你配合", subtitle: "默认使用后台模式。你可以随时停止它。")
        case .firstTry: return Copy(title: "安全地试一试", subtitle: "就在这里使用练习应用。不会触碰这台 Mac 上的任何内容。")
        }
    }

    @ViewBuilder var stepBody: some View {
        switch flow.step {
        case .welcome: EmptyView()
        case .model: modelStep
        case .share: shareStep
        case .permissions: permissionsStep
        case .voice: voiceStep
        case .modes: modesStep
        case .firstTry: firstTryStep
        }
    }

    // MARK: - 2. Model

    enum ModelKind { case chatgpt, openai, other, local, demo }
    static let otherProviders = ["OpenRouter", "Anthropic", "Gemini"]

    var kind: ModelKind {
        switch state.provider {
        case ChatGPTPlan.providerName: return .chatgpt
        case "OpenAI": return .openai
        case "Local": return .local
        case "Demo": return .demo
        default: return .other
        }
    }

    var chosen: BrainLaunch.Provider { BrainLaunch.provider(named: state.provider) }
    var hasKey: Bool { chosen.keyAccount.map { state.keyIsSaved($0) } ?? true }

    /// Who receives data with this provider, from the same rule as the
    /// disclosure (Live off, as it is during setup).
    func dataLine(_ provider: String) -> String {
        let model = provider == state.provider ? state.model : BrainLaunch.provider(named: provider).defaultModel
        let r = Disclosure.recipients(provider: provider, model: model, liveProvider: nil,
                                      openAIKey: state.keyIsSaved("OPENAI_API_KEY"),
                                      localBaseURL: state.localBaseURL, voiceLocal: state.voiceStaysLocal)
        return r.isEmpty ? "数据保留在这台 Mac 上" : "数据发送给 \(Disclosure.list(r))"
    }

    func pick(_ name: String) {
        let before = state.provider
        state.chooseModel(name)  // restarts a running brain (Run onboarding again)
        if state.provider != before { keyDraft = KeychainDraft() }
    }

    var otherName: String { kind == .other ? state.provider : "OpenRouter" }

    /// Under the Demo model. Not "nothing leaves this Mac": with a saved key,
    /// speech to text and the safety check still go to that company.
    static let demoLine = "Demo 在这台 Mac 上运行，绝不实际操作。它会显示计划以及会在哪里操作。选择一个真正的模型来完成工作。"

    @ViewBuilder var modelStep: some View {
        let cols = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
            OBChoiceCard(icon: "bubble.left.and.text.bubble.right.fill", title: "ChatGPT 套餐",
                         line: state.chatgptSignIn.usable || kind == .chatgpt
                            ? "通过 Codex CLI 使用你的 ChatGPT 订阅。无需 API 密钥。"
                            : state.chatgptSignIn.summary,
                         footnote: dataLine(ChatGPTPlan.providerName), selected: kind == .chatgpt,
                         enabled: kind == .chatgpt || state.chatgptSignIn.usable) { pick(ChatGPTPlan.providerName) }
                .disabled(kind != .chatgpt && !state.chatgptSignIn.usable)
            OBChoiceCard(icon: "key.fill", title: "OpenAI 密钥", line: "你自己的 API 密钥，保存在钥匙串中。",
                         footnote: dataLine("OpenAI"), selected: kind == .openai) { pick("OpenAI") }
            OBChoiceCard(icon: "square.grid.2x2.fill", title: "其他供应商", line: "OpenRouter、Anthropic 或 Gemini，使用你的密钥。",
                         footnote: dataLine(otherName), selected: kind == .other) { pick(otherName) }
            OBChoiceCard(icon: "desktopcomputer", title: "完全本地", line: "在这台 Mac 上使用 Ollama。无需密钥，不用云端。",
                         footnote: dataLine("Local"), selected: kind == .local) { pick("Local") }
        }
        modelDetail.padding(.top, 14)
            // Look for a signed-in Codex CLI only when this page shows (runs `codex login status`).
            .onAppear { if state.chatgptSignIn == .unchecked && !isStatic { state.checkChatGPTPlan() } }
    }

    @ViewBuilder var modelDetail: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch kind {
            case .chatgpt:
                HStack(spacing: 10) {
                    OBStatusTag(on: state.chatgptSignIn.usable, onText: "已登录", offText: "未登录")
                    Text(state.chatgptSignIn.summary).font(.callout).foregroundStyle(OB.ink2)
                    Button("重新检查") { state.checkChatGPTPlan() }.buttonStyle(OBTextButton(accent: true))
                        .obControl("重新检查", hint: "再次询问 Codex CLI 是否已登录")
                }
            case .openai, .other:
                if kind == .other {
                    OBSegments(label: "供应商", options: Self.otherProviders.map { ($0, $0) },
                               selection: Binding(get: { state.provider }, set: { pick($0) }))
                }
                keyRow
            case .local:
                Text("安装 Ollama 并拉取一次模型。Freefall 绝不会替你下载它。")
                    .font(.callout).foregroundStyle(OB.ink2)
            case .demo:
                HStack(spacing: 10) {
                    OBStatusTag(on: true, onText: "Demo 模型")
                    Text(Self.demoLine).font(.callout).foregroundStyle(OB.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                if kind == .openai || kind == .other || kind == .local { modelRow }
                Spacer(minLength: 0)
                if kind != .demo {
                    Button("只是看看？使用 Demo 模型") { pick("Demo") }
                        .buttonStyle(OBTextButton(accent: true))
                        .obControl("只是看看？使用 Demo 模型", hint: "一个脚本模型，无需密钥、不联网，适合先了解一下")
                }
            }
        }
    }

    @ViewBuilder var keyRow: some View {
        if let account = chosen.keyAccount {
            HStack(spacing: 10) {
                if hasKey && !keyDraft.replacing {
                    OBStatusTag(on: true, onText: "密钥已保存在钥匙串中")
                    Button("替换") { keyDraft.beginReplacement() }.buttonStyle(OBTextButton(accent: true))
                        .obControl("替换密钥", hint: "粘贴新的 \(chosen.name) 密钥")
                } else {
                    Group {
                        if isStatic {
                            OBFieldLook(text: "粘贴你的 \(chosen.name) 密钥", placeholder: true)
                        } else {
                            SecureField("粘贴你的 \(chosen.name) 密钥", text: $keyDraft.value)
                                .textFieldStyle(.roundedBorder).font(.body)
                                .onSubmit(saveKey)
                        }
                    }
                    .obControl("\(chosen.name) API 密钥", hint: "保存到登录钥匙串，绝不写入文件。按 Return 保存。")
                    Button("保存密钥", action: saveKey).buttonStyle(OBSecondaryButton()).disabled(!keyDraft.canSave)
                        .obControl("保存密钥", hint: "把密钥保存到登录钥匙串")
                }
            }
            if keyDraft.saveFailed {
                Label("无法保存到钥匙串。请重试。", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(OB.ink)
            }
            Text("可在 \(chosen.keyHint) 获取。以 \(account) 保存在你的登录钥匙串中。")
                .font(.callout).foregroundStyle(OB.ink2)
        }
    }

    var modelRow: some View {
        HStack(spacing: 10) {
            Text("模型").font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Group {
                if isStatic {
                    OBFieldLook(text: state.model, mono: true).frame(width: 220)
                } else {
                    TextField("模型", text: $state.model).font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                        .onSubmit { state.applyBrainSettings() }  // as in Settings: a running brain picks it up
                }
            }
            .obControl("模型名称", hint: "\(chosen.name) 的模型 ID。使用默认值即可。")
        }
    }

    func saveKey() {
        guard let account = chosen.keyAccount else { return }
        if keyDraft.save(using: { KeychainStore.save($0, account: account) }) {
            state.keySaved(account: account)
        }
    }

    // MARK: - 3. What is sent

    @ViewBuilder var shareStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The disclosure itself, word for word (Disclosure.firstRun).
            Text(state.disclosureText)
                .font(.system(.title3, weight: .medium)).foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .obLabel(state.disclosureText)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14).fill(OB.card))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(OB.action).frame(width: 4).padding(.vertical, 14)
                        .accessibilityHidden(true)
                }
            if let new = state.disclosureNewLine {
                Label(new, systemImage: "exclamationmark.circle.fill")
                    .font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
            }
            HStack(spacing: 12) {
                Text("共享").font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
                OBSegments(label: "共享", options: [(CaptureMode.screen, "整个屏幕"), (CaptureMode.app, "私密模式：一个应用")],
                           selection: $state.captureMode)
            }
            if state.captureMode == .app {
                privateAppRow
                Text(state.sendingText + "。").font(.callout).foregroundStyle(OB.ink2)
            } else {
                Text(Disclosure.privateModeHint + "可在此开启，也可稍后在「设置 > 隐私」中开启。")
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var privateAppRow: some View {
        HStack(spacing: 10) {
            Text("要共享的应用").font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Group {
                if isStatic {
                    OBFieldLook(text: state.privateApp.isEmpty ? "选择一个应用" : state.privateApp, placeholder: state.privateApp.isEmpty,
                                menu: true).frame(width: 220)
                } else {
                    Picker("要共享的应用", selection: $state.privateApp) {
                        Text("选择一个应用").tag("")
                        ForEach(apps, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 220)
                }
            }
            .obControl("私密模式下要共享的应用", hint: "只发送此应用的窗口，其余内容会被遮黑。")
        }
    }

    // MARK: - 4. Permissions

    var axGranted: Bool { previewGrants?[0] ?? perms.accessibility }
    var screenGranted: Bool { previewGrants?[1] ?? perms.screen }
    var micGranted: Bool { previewGrants?[2] ?? (mic.status == .authorized) }
    var grantedCount: Int { [axGranted, screenGranted, micGranted].filter { $0 }.count }

    @ViewBuilder var permissionsStep: some View {
        VStack(spacing: 10) {
            permissionRow(icon: "hand.tap.fill", name: "辅助功能",
                          why: "为你按下按钮并输入内容。你一触碰鼠标就会立即停止。",
                          granted: axGranted, button: "打开设置") {
                PermissionsModel.open("Privacy_Accessibility")
            }
            permissionRow(icon: "rectangle.dashed.badge.record", name: "屏幕录制",
                          why: "查看你的屏幕，以便知道在哪里点击。",
                          granted: screenGranted, button: "打开设置") {
                PermissionsModel.open("Privacy_ScreenCapture")
            }
            permissionRow(icon: "mic.fill", name: "麦克风",
                          why: "在你按住说话键时听你说话。",
                          note: micNote,
                          granted: micGranted, button: mic.status == .notDetermined ? "允许" : "打开设置") {
                Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
            }
            .disabled(mic.requesting)
        }
        Text("现在不开启？可以先继续，稍后在「设置 > 隐私」中开启。")
            .font(.callout).foregroundStyle(OB.ink2).padding(.top, 12)
    }

    var micNote: String? {
        switch mic.status {
        case .denied: return "请在「隐私与安全性」>「麦克风」中开启 Freefall。"
        case .restricted: return "你的 Mac 限制了麦克风访问。"
        default: return nil
        }
    }

    func permissionRow(icon: String, name: String, why: String, note: String? = nil, granted: Bool, button: String,
                       action: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(OB.ink)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(OB.surface))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
                Text(why).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                if let note { Text(note).font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink) }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            OBStatusTag(on: granted, onText: "已允许", offText: "尚未允许")
                .accessibilityElement(children: .ignore)
                .obLabel("\(name)：\(granted ? "已允许" : "尚未允许")")
            if !granted {
                Button(button, action: action).buttonStyle(OBSecondaryButton())
                    .obControl(button == "允许" ? "允许\(name)" : "为\(name)打开系统设置",
                               hint: button == "允许" ? "macOS 会询问你一次" : "打开「隐私与安全性」>「\(name)」，在那里开启 Freefall。")
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(OB.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(granted ? OB.ok : OB.line, lineWidth: granted ? 1.5 : 1))
    }

    // MARK: - 5. Voice

    @ViewBuilder var voiceStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Text("按住").font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
                if state.companion.talk == .defaultTalk {
                    OBKeycap(text: "⌃ Control")
                    Text("+").font(.title3).foregroundStyle(OB.ink2)
                    OBKeycap(text: "空格")
                } else {
                    OBKeycap(text: state.companion.talk.display)
                }
                Text("即可在任何应用中说话。").font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
            }
            .accessibilityElement(children: .ignore)
            .obLabel("在任何应用中按住 \(state.companion.talk.words) 即可说话。可在「设置 > 快捷键」中更改。")

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Text("语音转文字").font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink).frame(width: 130, alignment: .leading)
                    OBSegments(label: "语音转文字", options: [(true, "在这台 Mac 上"), (false, "云端")],
                               selection: Binding(get: { state.voiceLocal }, set: { state.setVoiceLocal($0) }))
                }
                Text(state.voiceLocal
                     ? "这台 Mac 上的 Whisper 会把语音转成文字。只需设置一次（README：Voice that stays on your Mac）。Live 保持关闭。"
                     : "你的语音会随请求一起发送给上一页列出的公司。")
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                OBSwitch(title: "同时朗读回复", detail: "默认关闭。回答始终会显示在屏幕上；开启后还会朗读出来。",
                         isOn: $state.voiceOn, hint: "开启或关闭语音回复。无论哪种方式，回答都会显示在屏幕上。")
                if state.voiceOn {
                    HStack(spacing: 12) {
                        Text("声音").font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink).frame(width: 130, alignment: .leading)
                        OBSegments(label: "回复声音", options: [(SpeechSettings.Engine.system, "在这台 Mac 上"), (.openai, "OpenAI")],
                                   selection: Binding(get: { state.voiceEngine }, set: { e in
                                       state.voiceEngine = e
                                       state.voiceName = ""
                                   }))
                    }
                    HStack(spacing: 12) {
                        Button { state.playTestReply() } label: {
                            Label("播放测试回复", systemImage: "speaker.wave.2.fill").labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(OBSecondaryButton())
                        .obControl("播放测试回复", hint: "用所选声音朗读一句示例。无需麦克风。")
                        Text(voiceNote).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    var voiceNote: String {
        if state.voiceEngine == .system { return "在这台 Mac 上朗读。没有任何内容离开它。" }
        return state.keyIsSaved("OPENAI_API_KEY")
            ? "每条回复的文字都会发送给 OpenAI。" : "需要 OpenAI 密钥。在此之前会在这台 Mac 上朗读。"
    }

    // MARK: - 6. Modes

    @ViewBuilder var modesStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                OBChoiceCard(icon: "sparkles", title: "后台",
                             line: "在你的应用中操作，你可以继续工作，指针不会移动。",
                             footnote: "默认", selected: state.mode == .background) { state.mode = .background }
                OBChoiceCard(icon: "hand.point.up.left.fill", title: "引导",
                             line: "讲解、指点和绘图。由你来点击。",
                             footnote: "绝不自行操作", selected: state.mode == .guide) { state.mode = .guide }
            }
            .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                OBSwitch(title: "私密模式", detail: "共享你选择的一个应用，其他内容都会被遮黑。",
                         isOn: Binding(get: { state.captureMode == .app }, set: { state.captureMode = $0 ? .app : .screen }),
                         hint: "只发送一个应用的窗口，而不是整个屏幕")
                if state.captureMode == .app { privateAppRow }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(OB.card))
            VStack(alignment: .leading, spacing: 10) {
                safetyRow(lead: HStack(spacing: 6) { OBKeycap(text: "esc"); OBKeycap(text: "esc") },
                          text: "随时连按两次 Esc 即可停止一切。",
                          spoken: "随时连按两次 Escape 键即可停止一切。")
                safetyRow(lead: Image(systemName: "hand.raised.fill").font(.system(size: 20, weight: .semibold)).foregroundStyle(OB.ink),
                          text: state.confirmRisky
                            ? "它只会在发送、删除、购买、付款和输入密码前先询问。"
                            : "「先询问」已关闭。可在「设置 > 安全」中开启。")
            }
        }
    }

    func safetyRow<Lead: View>(lead: Lead, text: String, spoken: String? = nil) -> some View {
        HStack(spacing: 14) {
            lead.frame(width: 108).accessibilityHidden(true)
            Text(text).font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .obLabel(spoken ?? text)
    }

    // MARK: - 7. First try

    @ViewBuilder var firstTryStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Button { runGuide() } label: {
                    Label(guide == .idle ? "演示给我看" : "再次运行", systemImage: "play.fill").labelStyle(.titleAndIcon)
                }
                .buttonStyle(OBSecondaryButton())
                .disabled(guide.running)
                .obControl(guide == .idle ? "演示给我看" : "再次运行",
                           hint: "Freefall 会在上图中的练习名录里搜索。不会触碰这台 Mac 上的任何内容。")
                Text(guide.caption).font(.system(.body, weight: .medium)).foregroundStyle(OB.ink2)
                    .obLabel("练习：\(guide.caption)")
            }
            HStack(spacing: 10) {
                Button(hasKey ? "或者在你自己的屏幕上试一次演练" : "或者在你的屏幕上试试 \u{201C}\(AppState.instantDemoText)\u{201D}") {
                    hasKey ? state.runDemo() : state.runInstantDemo()
                }
                .buttonStyle(OBTextButton(accent: true))
                .disabled(!flow.maySend(facts) || state.demo == .running)
                .obControl(hasKey ? "在你自己的屏幕上试一次演练" : "在你的屏幕上试试 \(AppState.instantDemoText)",
                           hint: "演练：Freefall 会在你的真实屏幕上查看并规划，但不点击任何内容。使用你选择的模型。")
                if let line = demoLine { Text(line).font(.callout).foregroundStyle(OB.ink2).lineLimit(2) }
            }
            VStack(spacing: 12) {
                OBSwitch(title: "登录时打开 Freefall", detail: launchNote,
                         isOn: Binding(get: { launchAtLogin }, set: { on in
                             state.loginItem.set(on)
                             launchAtLogin = state.loginItem.isOn
                             launchNote = state.loginItem.note
                         }), hint: "登录时启动 Freefall")
                OBSwitch(title: "记住我最近的任务", detail: "保存在这台 Mac 上。每次请求都会附带一份简短摘要。",
                         isOn: $state.companion.memoryEnabled, hint: "记住你最近的任务和你说明的偏好")
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(OB.card))
            openLine
            Label("你可以在设置中更改所有这些内容。", systemImage: "gearshape.fill")
                .font(.system(.body, weight: .medium)).foregroundStyle(OB.ink2)
        }
    }

    /// How to open the command box later, also when the menu-bar icon hides behind the notch.
    /// Only a shortcut that works on this Mac is offered; a clash is said plainly.
    var openLine: some View {
        let open = state.workingOpenShortcut
        let fallback = "随时可以从菜单栏图标打开 Freefall，或从 Finder 再次打开该应用。"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let open { OBKeycap(text: open.display) }
                Text(open == nil ? fallback : "可在任何应用中打开 Freefall，即使菜单栏图标被隐藏。")
                    .font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = state.openShortcutNote {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .obLabel((open.map { "按 \($0.words) 可在任何应用中打开 Freefall，即使菜单栏图标被隐藏。" }
                  ?? fallback) + (state.openShortcutNote.map { " " + $0 } ?? ""))
    }

    var demoLine: String? {
        switch state.demo {
        case .idle: return nil
        case .running: return state.brainNote ?? "正在你的屏幕上规划"
        case .done(let n, _): return state.demoInstant ? "已即时运行。演练模式，没有任何内容移动。" : "已规划 \(n) 步。没有点击任何内容。"
        case .failed(let why): return why
        }
    }

    func runGuide() {
        guideTask?.cancel()
        guideTask = Task { @MainActor in
            for phase in GuidePhase.script {
                withAnimation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.8)) { guide = phase }
                AccessibilityNotification.Announcement(phase.caption).post()
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 700 : 1100)) } catch { return }
            }
            if state.voiceOn { state.playTestReply("找到一个结果：Jev Lindqvist。") }
        }
    }

    // MARK: - Hero art

    @ViewBuilder var hero: some View {
        ZStack {
            OB.sky(scheme)
            switch flow.step {
            case .welcome: EmptyView()
            case .model: ModelArt(selected: state.provider)
            case .share: ShareArt(recipients: state.shownRecipients, privateApp: state.captureMode == .app ? (state.sharedApp ?? "一个应用") : nil)
            case .permissions: PermissionsArt(granted: [axGranted, screenGranted, micGranted])
            case .voice: VoiceArt()
            case .modes: ModesArt()
            case .firstTry: PracticeStage(phase: guide)
            }
        }
    }
}

// MARK: - The practice run

/// The scripted first try: Background mode on a practice directory drawn in
/// the window. No model, no capture, no event is posted.
enum GuidePhase: Int, CaseIterable {
    case idle, asked, clickField, typing, pressSearch, done

    static let script: [GuidePhase] = [.asked, .clickField, .typing, .pressSearch, .done]

    var running: Bool { self != .idle && self != .done }

    var caption: String {
        switch self {
        case .idle: return "看它搜索一个练习应用。"
        case .asked: return "你说：在名录中搜索 Jev。"
        case .clickField: return "正在点击搜索框"
        case .typing: return "正在输入 Jev"
        case .pressSearch: return "正在按下搜索"
        case .done: return "完成。你的指针从未移动。"
        }
    }
}

// MARK: - Environment

private struct OnboardingStaticKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while rendering onboarding to PNG: AppKit-backed controls are
    /// drawn as lookalikes, which ImageRenderer can draw.
    var onboardingStatic: Bool {
        get { self[OnboardingStaticKey.self] }
        set { self[OnboardingStaticKey.self] = newValue }
    }
}

/// A text field or menu drawn in SwiftUI (PNG renderer only).
struct OBFieldLook: View {
    let text: String
    var placeholder = false
    var mono = false
    var menu = false
    var body: some View {
        HStack {
            Text(text).font(mono ? .system(.body, design: .monospaced) : .body)
                .foregroundStyle(placeholder ? OB.ink2 : OB.ink).lineLimit(1)
            Spacer(minLength: 4)
            if menu { Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(OB.ink2) }
        }
        .padding(.horizontal, 8).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(OB.surface))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(OB.line, lineWidth: 1))
    }
}
