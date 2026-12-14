import AppKit
import AgentStatusCore

/// Opens a local Codex chat in ChatGPT, or activates the app when the chat
/// identity is unavailable or macOS cannot deliver its deep link.
@MainActor
public final class CodexSessionOpener {
    public typealias Completion = @MainActor (Bool) -> Void
    public typealias Open = @MainActor (URL?, @escaping Completion) -> Void
    private let open: Open

    public init(open: @escaping Open = CodexSessionOpener.openInChatGPT) {
        self.open = open
    }

    public func openSession(_ session: AgentSession, completion: @escaping Completion) {
        guard session.host == .codexDesktop else {
            completion(false)
            return
        }
        guard let url = session.codexConversationURL else {
            open(nil, completion)
            return
        }
        open(url) { [open] success in
            if success {
                completion(true)
            } else {
                open(nil, completion)
            }
        }
    }

    public static func openInChatGPT(_ url: URL?, completion: @escaping Completion) {
        let workspace = NSWorkspace.shared
        // ChatGPT.app retains the Codex bundle identifier across its rename.
        guard let application = workspace.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            completion(false)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let url {
            workspace.open([url], withApplicationAt: application, configuration: configuration) { app, error in
                Task { @MainActor in completion(app != nil && error == nil) }
            }
        } else {
            workspace.openApplication(at: application, configuration: configuration) { app, error in
                Task { @MainActor in completion(app != nil && error == nil) }
            }
        }
    }
}
