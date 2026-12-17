import Foundation
import FreefallClient
import FreefallCore
import SwiftUI

/// The on-device speech models: asks the brain's `speech-model` command to
/// check, download or remove them, one at a time, and follows its output.
final class SpeechModels: ObservableObject {
    @Published var states: [String: SpeechModelState] = [:]
    @Published var available = true
    @Published var needsRuntime = false  // this brain has no local-stt extra: nothing to download into
    @Published private(set) var working: String?  // the model being downloaded or removed
    @Published private(set) var removalErrors: [String: String] = [:]  // why the last remove failed, by model
    private var process: Process?

    func state(_ id: String) -> SpeechModelState { states[id] ?? .checking }

    func refresh() {
        needsRuntime = false
        run(["status"]) { [weak self] line in
            if line == "unavailable" { self?.available = false }
            if line == "needs-runtime" { self?.needsRuntime = true }
            if let s = LocalSpeechModel.status(line: line) { self?.available = true; self?.states[s.id] = s.state }
        } end: { _ in }
    }

    func install(_ id: String, then done: @escaping () -> Void) {
        guard process == nil else { return }
        working = id
        removalErrors[id] = nil
        states[id] = .downloading(0)
        run(["install", id]) { [weak self] line in
            guard let s = SpeechModelState(line: line) else { return }
            self?.states[id] = s
        } end: { [weak self] _ in
            self?.working = nil
            switch self?.state(id) {
            case .downloading: self?.states[id] = .failed("下载已停止。请重试。")
            case .ready:
                done()
            default: break
            }
        }
    }

    func remove(_ id: String) {
        guard process == nil else { return }
        working = id
        removalErrors[id] = nil
        var output: [String] = []
        run(["remove", id]) { output.append($0) } end: { [weak self] ok in
            self?.working = nil
            if let why = SpeechModelState.removalError(succeeded: ok, output: output) {
                // Files may remain: show why, and re-read what is really on disk.
                self?.removalErrors[id] = why
                self?.refresh()
            } else {
                self?.states[id] = .missing
            }
        }
    }

    func cancel() {
        let id = working
        process?.terminate()
        process = nil
        working = nil
        if let id { states[id] = .missing }
    }

    /// Runs the tool off the main thread; `line` and `end` come on it, and
    /// not at all once cancelled.
    private func run(_ action: [String], line: @escaping (String) -> Void, end: @escaping (Bool) -> Void) {
        guard process == nil else { return }
        guard let cmd = try? BrainProcess.tool(["speech-model"] + action) else {
            available = false
            return end(false)
        }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: cmd.executable)
        p.arguments = cmd.arguments
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        process = p
        func onMain(_ f: @escaping () -> Void) {
            DispatchQueue.main.async { [weak self] in if self?.process === p { f() } }
        }
        DispatchQueue.global().async {
            var ok = false
            if (try? p.run()) != nil {
                var buffer = Data()
                while case let d = out.fileHandleForReading.availableData, !d.isEmpty {
                    buffer.append(d)
                    while let nl = buffer.firstIndex(of: 10) {
                        let text = String(decoding: buffer[..<nl], as: UTF8.self)
                        buffer.removeSubrange(...nl)
                        onMain { line(text) }
                    }
                }
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            }
            onMain { [weak self] in
                self?.process = nil
                end(ok)
            }
        }
    }
}

/// Settings > Voice: who turns speech into text.
struct SpeechRecognitionSection: View {
    @ObservedObject var state: AppState
    @StateObject private var models = SpeechModels()

    var body: some View {
        Section(header: FormHeader("语音识别")) {
            Picker("语音识别方式", selection: $state.speechModel) {
                Text("云端").tag("")
                ForEach(LocalSpeechModel.all.filter { models.state($0.id) == .ready || $0.id == state.speechModel }) {
                    Text($0.name + "（在这台 Mac 上）").tag($0.id)
                }
            }
            Text(note).font(T.callout).foregroundStyle(P.ink2)
        }
        .onAppear { models.refresh() }
        Section(header: FormHeader("这台 Mac 上的模型")) {
            if models.available {
                if models.needsRuntime {
                    Text("本地语音识别不包含在这个核心服务中。Freefall.dmg 中包含该功能；如果是使用 Python 3.12 或 3.13 的源码安装，请在 Freefall 文件夹中运行：make app")
                        .font(T.callout).foregroundStyle(P.ink2)
                }
                ForEach(LocalSpeechModel.all) { row($0) }
            } else {
                Text("本地语音识别需要 Python 3.12 或 3.13。请安装 Python 3.13，删除 Freefall 文件夹中的 .venv 文件夹，然后运行：make app")
                    .font(T.callout).foregroundStyle(P.ink2)
            }
        }
    }

    func row(_ m: LocalSpeechModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(m.name)
                Text(m.size).font(T.caption).foregroundStyle(P.ink3)
                Spacer()
                switch models.state(m.id) {
                case .checking, .unavailable: ProgressView().controlSize(.small)
                case .missing, .failed:
                    Button("下载") { models.install(m.id) { state.speechModel = m.id } }
                        .disabled(models.working != nil || models.needsRuntime)
                case .downloading(let p):
                    ProgressView(value: p).frame(width: 110)
                    Text("\(Int(p * 100)) %").font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
                    Button("取消") { models.cancel() }
                case .ready:
                    if state.speechModel == m.id { Text("使用中").font(T.caption).foregroundStyle(P.landed) }
                    Button("移除") {
                        if state.speechModel == m.id { state.speechModel = "" }
                        models.remove(m.id)
                    }
                    .disabled(models.working != nil)
                }
            }
            Text(m.note).font(T.callout).foregroundStyle(P.ink2)
            if case .failed(let why) = models.state(m.id) { Text(why).font(T.callout).foregroundStyle(.red) }
            if let why = models.removalErrors[m.id] { Text(why).font(T.callout).foregroundStyle(.red) }
        }
    }

    var note: String {
        state.speechModel.isEmpty
            ? "你的语音会发送到云端服务。下载下方模型（来自 Hugging Face）后，可改为在这台 Mac 上转写，无需密钥。"
            : "用于说话键。你的语音保留在这台 Mac 上；你所说内容的文字仍会发送给你的模型。使用此处的模型期间，Live 模式保持关闭，因为它会把你的语音流式发送给其模型。"
    }
}
