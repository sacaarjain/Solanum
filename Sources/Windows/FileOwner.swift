import CCanvas
import Foundation

/// Whose copy of a file a page shows, in a project whose workers have worktrees of their own, as on the Mac: its header is
/// in a worker's color with its name in a pill (the Lead's has the pill alone), and its sub-tab has the worker's square.
/// Looked up again only when some project's places have changed.
final class FileOwner {
    private var seen: (stamp: Int, path: String, place: FilePlace?)?

    /// Whose `path`, on this PC, is; nil in no project with worktrees.
    func place(of path: String) -> FilePlace? {
        ProjectPlaces.settle()
        if let seen, seen.stamp == ProjectPlaces.stamp, seen.path == path { return seen.place }
        let place = ProjectPlaces.place(of: path)
        // (Asked first, which may have moved the stamp on.)
        seen = (ProjectPlaces.stamp, path, place)
        return place
    }

    /// A worker's copy's header, `h`: in its color, so it isn't taken for the Lead's.
    static func wash(_ place: FilePlace?, _ p: PanelPaint, _ h: UIRect) {
        guard let place, !place.isLead else { return }
        p.fill(h, place.tint, TerminalPalette.isDark ? 0.14 : 0.10)
        p.fill(UIRect(x: h.x, y: h.y, width: h.width, height: (2 * p.scale).rounded()), place.tint, 1)
    }

    /// Whose it is, as a pill from `x` in header `h`, as the chat names a worker. How far it reaches (0: no room for it).
    static func pill(_ place: FilePlace, _ p: PanelPaint, x: Float, in h: UIRect, room: Float) -> Float {
        let s = p.scale, tw = p.width(place.name, pixels: 11.5, semibold: true)
        guard tw + 32 * s < room else { return 0 }
        let ph = (18 * s).rounded(), r = UIRect(x: x.rounded(), y: (h.midY - ph / 2).rounded(), width: tw + 29 * s, height: ph)
        p.fill(r, place.tint, 0.26, radius: 9)
        if place.isLead {
            p.icon(0xE735, UIRect(x: r.x + 6 * s, y: r.y, width: 12 * s, height: r.height), pixels: 9.5, color: place.tint)
        } else {
            let side = (8 * s).rounded()
            p.fill(UIRect(x: (r.x + 8 * s).rounded(), y: (r.midY - side / 2).rounded(), width: side, height: side), place.tint, 1, radius: 2.5)
        }
        p.label(place.name, UIRect(x: r.x + 20 * s, y: r.y, width: tw + 2, height: r.height), pixels: 11.5, semibold: true, color: WorkerTint.text(place.tint))
        return r.width + 8 * s
    }
}

extension EditorItem {
    /// The worker's whose copy it is, when it's one's (a page of git's: its repository's).
    var workersCopy: FilePlace? {
        let path: String?
        switch panel {
        case let p as FileEditorPanel: return p.owner.flatMap { $0.isLead ? nil : $0 }
        case let p as MarkdownPreviewPanel: return p.owner.flatMap { $0.isLead ? nil : $0 }
        case let p as GitChangesPanel: path = p.place.onHost ? nil : p.place.dir
        case let p as GitGraphPanel: path = p.place.onHost ? nil : p.place.dir
        case let p as GitCommitPanel: path = p.place.onHost ? nil : p.place.dir
        default: path = nil
        }
        return path.flatMap { whose.place(of: $0) }.flatMap { $0.isLead ? nil : $0 }
    }
}
