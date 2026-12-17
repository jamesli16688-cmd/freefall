import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

// MARK: - Contrast (WCAG 2.1 AA)

@Test func onboardingTextMeetsAAContrastInLightAndDark() {
    #expect(abs(OB.contrast(0x000000, 0xFFFFFF) - 21) < 0.01)
    for p in OB.textPairs {
        let light = OB.contrast(p.text.light, p.on.light)
        let dark = OB.contrast(p.text.dark, p.on.dark)
        #expect(light >= 4.5, "\(p.name), light: \(light)")
        #expect(dark >= 4.5, "\(p.name), dark: \(dark)")
    }
}

@Test func heroTextAndControlsStandOut() {
    // The welcome's words sit on the sky; every stop of it passes AA.
    for stop in OB.skyLight { #expect(OB.contrast(OB.heroInkHex.light, stop) >= 4.5) }
    for stop in OB.skyDark { #expect(OB.contrast(OB.heroInkHex.dark, stop) >= 4.5) }
    // Buttons and selected borders against the page: 3:1 for non-text (WCAG 1.4.11).
    #expect(OB.contrast(OB.actionHex.light, OB.surfaceHex.light) >= 3)
    #expect(OB.contrast(OB.actionHex.dark, OB.surfaceHex.dark) >= 3)
    #expect(OB.contrast(OB.okHex.light, OB.cardHex.light) >= 3)
    #expect(OB.contrast(OB.okHex.dark, OB.cardHex.dark) >= 3)
}

// MARK: - VoiceOver labels on every screen
//
// SwiftUI builds its AppKit accessibility tree only for a connected
// accessibility client, so a test process sees an empty tree. Instead every
// onboarding control sets its label and hint through `obControl` (and every
// heading or status through `obLabel`), which records what it set while the
// real view body runs. Each screen is rendered once and the record checked.

@MainActor
func onboardingState() -> AppState {
    KeychainStore.service = "ai.freefall.onboarding-tests"  // never the real keys
    let suite = "ai.freefall.app.onboarding-tests"
    let store = UserDefaults(suiteName: suite)!  // never the real settings
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store)
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .missing  // no `codex` process in tests
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.voiceOn = true
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
    return s
}

/// Renders one screen and returns what it gave VoiceOver. Yields the main
/// actor first, so tests in other suites waiting on the main queue keep running.
@MainActor
func spoken(_ step: OnboardingStep, _ state: AppState) async -> [OBAccessibilityLog.Entry] {
    try? await Task.sleep(nanoseconds: 2_000_000)
    _ = NSApplication.shared
    OBAccessibilityLog.entries = []
    OBAccessibilityLog.recording = true
    defer { OBAccessibilityLog.recording = false }
    let r = ImageRenderer(content: OnboardingView(state: state, flow: .walked(to: step)).environment(\.onboardingStatic, true))
    r.scale = 0.25  // only the view bodies matter here, not the pixels
    let image = r.cgImage
    #expect(image != nil, "\(step.name): did not render")
    return OBAccessibilityLog.entries
}

/// What each screen must give VoiceOver, controls and text.
let expectedLabels: [OnboardingStep: [String]] = [
    .welcome: ["Freefall", "开始使用"],
    .model: ["第 1 步，共 6 步：模型", "选择你的模型", "ChatGPT 套餐", "OpenAI 密钥", "其他供应商", "完全本地",
             "OpenAI API 密钥", "保存密钥", "模型名称", "只是看看？使用 Demo 模型", "返回", "跳过", "继续"],
    .share: ["第 2 步，共 6 步：发送内容", "发送什么、发给谁", "Freefall 运行时会把你的屏幕",
             "共享：整个屏幕", "共享：私密模式：一个应用", "返回", "我知道了"],
    .permissions: ["让 Freefall 查看、聆听和操作", "辅助功能：", "屏幕录制：", "麦克风：", "返回", "继续"],
    .voice: ["和它说话", "在任何应用中按住", "语音转文字：在这台 Mac 上", "语音转文字：云端",
             "同时朗读回复", "回复声音：在这台 Mac 上", "回复声音：OpenAI", "播放测试回复", "跳过", "继续"],
    .modes: ["它如何与你配合", "后台", "引导", "私密模式", "连按两次 Escape",
             "先询问", "跳过", "继续"],
    .firstTry: ["安全地试一试", "演示给我看", "练习：", "在你的屏幕上试试", "可在任何应用中打开 Freefall", "登录时打开 Freefall",
                "记住我最近的任务", "返回", "完成"],
]

@MainActor
@Test func everyOnboardingScreenGivesVoiceOverLabelsAndHints() async {
    let state = onboardingState()
    for step in OnboardingStep.allCases {
        let entries = await spoken(step, state)
        let labels = entries.map(\.label)
        #expect(entries.contains { $0.control }, "\(step.name): no controls")
        for want in expectedLabels[step] ?? [] {
            #expect(labels.contains { $0.contains(want) }, "\(step.name): nothing labelled \"\(want)\"")
        }
        for e in entries {
            #expect(!e.label.isEmpty, "\(step.name): an element with no label")
            if e.control { #expect(!(e.hint ?? "").isEmpty, "\(step.name): \"\(e.label)\" has no hint") }
        }
    }
}

@MainActor
@Test func skipIsNeverOfferedOnTheDisclosureOrPermissions() async {
    let state = onboardingState()
    for step in OnboardingStep.allCases {
        let offersSkip = await spoken(step, state).contains { $0.control && $0.label == "跳过" }
        #expect(offersSkip == OnboardingFlow.walked(to: step).canSkip, "\(step.name)")
        if step == .share || step == .permissions { #expect(!offersSkip, "\(step.name) offers Skip") }
    }
}

@MainActor
@Test func theDisclosureShownIsTheDisclosureTextWordForWord() async {
    let state = onboardingState()
    let entries = await spoken(.share, state)
    #expect(entries.contains { $0.label == state.disclosureText })
}
