import AppKit

// Replying to a part of the chat (ChatQuotes.swift has the text of it, in ChatWorkers.swift): text picked in the conversation,
// or a whole message, goes in the box as a quote to type under. The box's text stays plain ("> fix-login: OK to delete it?");
// here its quoted lines are drawn as quotes, with a bar in the worker's color, and so are those in your sent messages.

// MARK: In the conversation

extension ChatCanvas {
    /// What a reply can be to: a message or a card's words, where it was drawn, and whose it is.
    struct ReplySpot {
        let rect: NSRect
        let id: String
        let text: String
        let worker: String?
        /// The Lead's own message, with Reply at its top right under the pointer.
        let hovers: Bool
    }

    private static let replyFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    /// A message's button fits in the gap over it, so its words are smaller.
    private static let smallReplyFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private static var replyWidth: CGFloat { PageCanvas.textWidth("Reply", replyFont) + 38 }

    /// The one worker the runs from `first` on are about.
    func runsWorker(from first: Int) -> String? {
        guard first < runWorkers.count, let w = runWorkers[first], runWorkers[first...].allSatisfy({ $0 == w }) else { return nil }
        return w
    }

    /// The Reply button of a message under the pointer: at its right, in the gap above it, clear of its first line's end and
    /// of the last words before it.
    private func replyRect(_ s: ReplySpot) -> NSRect {
        let w = PageCanvas.textWidth("Reply", Self.smallReplyFont) + 32
        return NSRect(x: s.rect.maxX - w, y: s.rect.minY - 16.5, width: w, height: 16)
    }

    /// The pointer moved: whose message it's over, with only the button's place drawn again when that changes.
    func replyHover(_ p: NSPoint?) {
        let was = hoveredReply
        let now = p.flatMap { p -> ReplySpot? in
            // On the button itself, the message it's for (it reaches over the one before).
            if let w = was, let s = replySpots.first(where: { $0.id == w.id }), replyRect(s).contains(p) { return s }
            return replySpots.last { $0.hovers && $0.rect.contains(p) }
        }
        guard now?.id != was?.id else { return }
        hoveredReply = now
        for s in [was, now] { if let s { setNeedsDisplay(replyRect(s).insetBy(dx: -2, dy: -2)) } }
    }

    /// The Reply buttons, over everything else: by the end of what's picked, and on the message under the pointer.
    func drawReplies() {
        guard !measuring else { return }
        if let s = hoveredReply.flatMap({ h in replySpots.first { $0.id == h.id } }) {
            replyButton("reply.message", replyRect(s), small: true) { [weak self] in self?.chat?.reply(s.text, worker: s.worker) }
        }
        if !selecting, let end = selectionEnd {
            let w = Self.replyWidth + Self.replyKeyWidth, top = enclosingScrollView?.contentView.bounds.minY ?? 0
            let x = min(max(8, end.maxX - w + 10), bounds.width - w - 8)
            // Above the line, or under it at the very top.
            let y = end.minY - 29 < top ? end.maxY + 5 : end.minY - 29
            replyButton("reply.selection", NSRect(x: x, y: y, width: w, height: 24), key: "⌃R") { [weak self] in self?.replyToSelection() }
        }
    }

    private func replyButton(_ id: String, _ r: NSRect, small: Bool = false, key: String? = nil, _ action: @escaping () -> Void) {
        fill(r, th.background.mix(th.foreground, hover == id ? 0.24 : 0.15).withAlphaComponent(1), radius: 8)
        stroke(r, th.foreground.withAlphaComponent(0.2), radius: 8)
        symbol("arrow.uturn.backward", NSRect(x: r.minX + (small ? 7 : 9), y: r.minY, width: 14, height: r.height), th.foreground, size: small ? 9.5 : 10.5, weight: .semibold)
        text("Reply", small ? Self.smallReplyFont : Self.replyFont, th.foreground, x: r.minX + (small ? 23 : 27), y: r.minY + (r.height - (small ? 14 : 16)) / 2, width: r.width - (small ? 24 : 29))
        if let key { text(key, Self.replyKeyFont, th.foreground.withAlphaComponent(0.55), x: r.maxX - Self.replyKeyWidth - 3, y: r.minY + (r.height - 15) / 2, width: Self.replyKeyWidth) }
        hit(r, id, action)
    }

    private static let replyKeyFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let replyKeyWidth = PageCanvas.textWidth("⌃R", replyKeyFont) + 7

    /// ⌃R with text picked in the conversation: Reply to it, as its button does. Whether it was that.
    func replyKey(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.shift, .command, .option, .control]) == .control, e.charactersIgnoringModifiers?.lowercased() == "r", selectedText != nil else { return false }
        replyToSelection()
        return true
    }

    func replyToSelection() {
        guard let t = selectedText else { return }
        chat?.reply(t, worker: selectedWorker)
    }

    // MARK: Quotes in your messages

    /// A part of a message of yours that quotes something: the quote, or your words.
    struct BubblePart {
        let text: NSAttributedString
        let quoted: Bool
        /// It opens with a worker's pill: sent to that one.
        let tagged: Bool
        let worker: String?
        let bar: NSColor
        /// How wide it'd be on one line.
        let width: CGFloat
        /// Left of a quote's text: its bar and the room after it.
        static let indent: CGFloat = 13
        var inset: CGFloat { quoted ? Self.indent : 0 }
        /// The room above it, after `before`.
        func gap(after before: BubblePart?) -> CGFloat { before == nil ? 0 : quoted ? 10 : 4 }
    }

    /// A message's quotes and words; nil when it quotes nothing and isn't sent to a worker. `shade`: greyed, on its way.
    func bubbleParts(_ t: String, font: NSFont, shade: CGFloat) -> [BubblePart]? {
        guard t.hasPrefix(">") || t.contains("\n>") || ChatFocus.address(t, names: look.names) != nil else { return nil }
        if shade == 1, let p = quotedBubbles[t] { return p }
        let parts = ChatQuotes.parts(t, names: look.names)
        guard parts.contains(where: { $0.quoted || ChatFocus.address($0.text, names: look.names) != nil }) else { return nil }
        let out = parts.map { p -> BubblePart in
            let color = (p.quoted ? th.dimText : th.foreground)
            let to = p.quoted ? nil : ChatFocus.address(p.text, names: look.names)
            var a = MarkdownLite.inline(to?.rest ?? p.text, font: font, color: color.withAlphaComponent(color.alphaComponent * shade))
            if let to, let c = look.colors[to.name] {
                let whole = NSMutableAttributedString(attributedString: ChatThreadText.chip(to.name, (c.color.withAlphaComponent(shade), c.text.withAlphaComponent(shade)), gone: look.gone[to.name] != nil,
                                                                                          like: a.length > 0 ? a.attribute(.paragraphStyle, at: 0, effectiveRange: nil) : nil))
                whole.append(a)
                a = whole
            }
            if p.quoted { a = look.colored(a, colons: true) }
            return BubblePart(text: a, quoted: p.quoted, tagged: to != nil, worker: to?.name ?? p.worker, bar: quoteBar(p.worker).withAlphaComponent(shade), width: ceil(a.size().width))
        }
        if shade == 1 {
            if quotedBubbles.count > 500 { quotedBubbles = [:] }
            quotedBubbles[t] = out
        }
        return out
    }

    /// A quote's bar: its worker's color, gray for anyone else's.
    func quoteBar(_ worker: String?) -> NSColor {
        worker.flatMap { look.colors[$0]?.color } ?? th.background.mix(th.foreground, 0.4).withAlphaComponent(1)
    }
}

// MARK: In the box

extension ChatView {
    /// Quotes `text` at the end of what's in the box, with the caret under it.
    func reply(_ text: String, worker: String?) {
        let now = ChatQuotes.adding(text, worker: worker, to: input.string)
        let all = NSRange(location: 0, length: (input.string as NSString).length)
        guard input.shouldChangeText(in: all, replacementString: now) else { return }
        input.textStorage?.replaceCharacters(in: all, with: now)
        input.didChangeText()
        input.setSelectedRange(NSRange(location: (now as NSString).length, length: 0))
        canvas.clearSelection()
        controller?.focusInput()
        layoutSubtreeIfNeeded()
        input.scrollRangeToVisible(input.selectedRange())
    }

    /// The box's quoted lines drawn as quotes: dim, their ">" unseen (its bar's drawn there) and names in color. (Only how
    /// they look: what's typed stays as it is.)
    func styleQuotes(_ ts: NSTextStorage) {
        let s = ts.string, lines = ChatQuotes.quotedLines(s)
        guard !lines.isEmpty || !input.quotes.isEmpty else { return }
        let th = Config.shared.theme, plain = NSFont.systemFont(ofSize: 14)
        let all = NSRange(location: 0, length: ts.length)
        ts.addAttribute(.font, value: plain, range: all)
        ts.removeAttribute(.paragraphStyle, range: all)
        let para = NSMutableParagraphStyle()
        para.headIndent = ("> " as NSString).size(withAttributes: [.font: plain]).width
        // A little room under a quote, before your words.
        let lastPara = para.mutableCopy() as? NSMutableParagraphStyle ?? para
        lastPara.paragraphSpacing = 4
        let look = canvas.look
        // Lines one after another are one quote, whose is worked out as for a sent message.
        var groups: [[Range<String.Index>]] = []
        for l in lines {
            if let last = groups.last?.last, s.index(after: last.upperBound) == l.lowerBound { groups[groups.count - 1].append(l) } else { groups.append([l]) }
        }
        var owners = ChatQuotes.parts(s, names: look.names).filter(\.quoted).map(\.worker)[...]
        input.quotes = groups.map { g in
            for (i, l) in g.enumerated() {
                let r = NSRange(l, in: s)
                ts.addAttributes([.foregroundColor: th.dimText, .paragraphStyle: i == g.count - 1 ? lastPara : para], range: r)
                let mark = min(2, r.length)
                ts.addAttribute(.foregroundColor, value: NSColor.clear, range: NSRange(location: r.location, length: mark))
                let words = WorkerNames.Piece(text: String(s[l].dropFirst(2)))
                for m in look.names.mentions(in: [words]) {
                    guard let c = look.colors[m.name]?.text else { continue }
                    var n = NSRange(m.range, in: words.text)
                    if m.range.upperBound < words.text.endIndex, words.text[m.range.upperBound] == ":" { n.length += 1 }
                    ts.addAttributes([.foregroundColor: c, .font: ChatThreadLook.semibold(plain)], range: NSRange(location: r.location + mark + n.location, length: n.length))
                }
            }
            let empty = g.allSatisfy { s[$0].dropFirst().allSatisfy(\.isWhitespace) }
            let from = NSRange(g[0], in: s).location, end = NSMaxRange(NSRange(g[g.count - 1], in: s))
            return (NSRange(location: from, length: end - from), canvas.quoteBar(empty ? nil : owners.popFirst() ?? nil))
        }
        input.needsDisplay = true
    }
}

extension ChatInputView {
    /// The bars of the quotes in it, where their ">" is.
    func drawQuotes() {
        guard !quotes.isEmpty, let lm = layoutManager, let tc = textContainer else { return }
        for q in quotes where NSMaxRange(q.range) <= (string as NSString).length {
            let box = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: q.range, actualCharacterRange: nil), in: tc)
            q.bar.setFill()
            NSBezierPath(roundedRect: NSRect(x: textContainerOrigin.x + tc.lineFragmentPadding, y: textContainerOrigin.y + box.minY, width: 3, height: box.height), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}
