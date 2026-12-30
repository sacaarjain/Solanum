import AppKit

// The Mac's part of Claude's code boxes: putting one on the pasteboard, and reading transcripts off the main thread.
// Finding the boxes (CodeBox, ClaudeTranscript, LineSnapshot) is shared with Windows, in Core/CodeBoxFinder.swift.

extension CodeBox {
    /// Puts the box on a pasteboard. A table goes on as HTML and RTF too, so Word, Google Docs, Teams, Outlook
    /// and spreadsheets paste a real table; plain-text apps (terminals, editors, Slack) get the markdown.
    func copy(to pb: NSPasteboard = .general) {
        pb.clearContents()
        guard let html else {
            pb.setString(copyText, forType: .string)
            return
        }
        pb.declareTypes([.html, .rtf, .string], owner: nil)
        pb.setString(html, forType: .html)
        if let data = html.data(using: .utf8),
           let attr = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                    .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil),
           let rtf = try? attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            pb.setData(rtf, forType: .rtf)
        }
        pb.setString(copyText, forType: .string)
    }
}

extension ClaudeTranscript {
    private static let queue = DispatchQueue(label: "solanum.transcripts", qos: .utility)

    /// As `codeBlocks(cwd:home:)`, read off the main thread; `done` runs on the main queue.
    static func codeBlocks(cwd: String, _ done: @escaping ([String], String) -> Void) {
        queue.async {
            let found = codeBlocks(cwd: cwd, home: NSHomeDirectory())
            DispatchQueue.main.async { done(found.blocks, found.signature) }
        }
    }
}

/// One incremental reader per pane. Only the background queue accesses the index.
final class CodexCodeSource {
    private var index = CodexCodeIndex()
    private var reading = false

    // Called on the same serial queue as read(), including when a screen
    // scan is still in flight as the background notification is scheduled.
    func lastExchange(_ conversation: (id: String, files: CodexFiles)) -> (prompt: String?, reply: String?)? {
        dispatchPrecondition(condition: .onQueue(LineSnapshot.scanQueue))
        return update(conversation) ? index.lastExchange : nil
    }

    private func update(_ conversation: (id: String, files: CodexFiles)) -> Bool {
        guard let path = conversation.files.path(conversation.id) else { return false }
        index.update(conversation.files, path: path)
        return index.path == path
    }

    func read(_ conversation: (id: String, files: CodexFiles), done: @escaping ([String], String, [CodexLimit]) -> Void) {
        guard !reading else { return }
        reading = true
        LineSnapshot.scanQueue.async { [self] in
            guard update(conversation) else {
                DispatchQueue.main.async { self.reading = false }
                return
            }
            let blocks = index.blocks, signature = index.signature
            let limits = index.limits.filter { ($0.reset ?? .distantFuture) > Date() }
            DispatchQueue.main.async {
                self.reading = false
                done(blocks, signature, limits)
            }
        }
    }
}
