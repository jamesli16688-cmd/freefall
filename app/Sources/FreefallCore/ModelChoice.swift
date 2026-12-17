import Foundation

/// Pure logic for "is the selected model able to do real work, and if not,
/// what do we tell the user and what do we offer". The Demo model plans and
/// never acts; a user who lands on it (or on a provider with no key) must be
/// told so in plain words, with a one-click way to a model that works.
public enum ModelChoice {
    /// Shown wherever the Demo model is selected.
    public static let demoNotice =
        "这是 Demo 模型。它只是一个脚本演示：会展示计划和它本打算操作的位置，但从不真正点击或输入。请选择一个真实模型来完成工作。"

    /// What the popover offers when the selected model cannot do real work.
    public struct Offer: Equatable, Sendable {
        /// The provider to switch to, nil when there is none ready: open Settings > Models.
        public var provider: String?
        /// The button.
        public var title: String
        /// One plain sentence above the button.
        public var note: String
        public init(provider: String?, title: String, note: String) {
            self.provider = provider
            self.title = title
            self.note = note
        }
    }

    /// True when the selected provider cannot do real work as it stands:
    /// the Demo model, or a provider whose key is not saved.
    public static func needsRealModel(provider name: String, keySaved: (String) -> Bool) -> Bool {
        let p = BrainLaunch.provider(named: name)
        if p.scripted { return true }
        if let account = p.keyAccount { return !keySaved(account) }
        return false
    }

    /// The offer for the selected provider, nil when it can already work.
    /// A Codex CLI signed in with ChatGPT comes first (no key to paste), then
    /// a provider whose key is already saved, then Settings.
    public static func offer(provider name: String, chatgpt: ChatGPTPlan.SignIn,
                             keySaved: (String) -> Bool) -> Offer? {
        guard needsRealModel(provider: name, keySaved: keySaved) else { return nil }
        let p = BrainLaunch.provider(named: name)
        let why = p.scripted ? demoNotice : "\(p.name) 需要先填入密钥才能工作。"
        if chatgpt.usable {
            return Offer(provider: ChatGPTPlan.providerName, title: "使用我的 ChatGPT 套餐",
                         note: why + " 你已在 Codex CLI 中登录 ChatGPT，因此 Freefall 可以使用该套餐，无需 API 密钥。")
        }
        if let ready = BrainLaunch.providers.first(where: { q in q.keyAccount.map(keySaved) ?? false }) {
            return Offer(provider: ready.name, title: "使用 \(ready.name)",
                         note: why + " 你的 \(ready.name) 密钥已经保存。")
        }
        return Offer(provider: nil, title: "选择一个真实模型",
                     note: why + (p.scripted ? "" : " 请在「设置 > 模型」中粘贴密钥，或选择其他模型。"))
    }

    /// Saving a key while the Demo model is selected selects that key's
    /// provider: Demo never silently stays on after the user set up a real
    /// model. Any other selection is the user's own choice and is kept.
    public static func providerAfterSavingKey(current name: String, account: String) -> String? {
        guard BrainLaunch.provider(named: name).scripted else { return nil }
        return BrainLaunch.providers.first { $0.keyAccount == account }?.name
    }

    /// Turning "Use my ChatGPT plan" off restores the provider from before,
    /// but never the Demo model (the user already chose a real one).
    public static func providerAfterChatGPTOff(previous: String?) -> String {
        guard let previous, BrainLaunch.providers.contains(where: { $0.name == previous }),
              !BrainLaunch.provider(named: previous).scripted, previous != ChatGPTPlan.providerName
        else { return "OpenAI" }
        return previous
    }
}
