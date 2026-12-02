import SwiftUI
import Observation
import MobileCodeCore

/// A piece of rich output produced by a session: a dev-server preview, a diff, an image, a live terminal…
public struct MediaItem: Identifiable, Equatable {
    public enum Kind: Equatable {
        case webPreview(URL, demoHTML: String? = nil)
        case diff([FileDiff])
        case image(URL)
        case terminal
        case textFile(URL)
    }

    public let id: UUID
    public var kind: Kind
    public var title: String
    public var subtitle: String
    public var sessionID: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), kind: Kind, title: String, subtitle: String = "", sessionID: String?, createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.sessionID = sessionID
        self.createdAt = createdAt
    }

    public var icon: String {
        switch kind {
        case .webPreview: return "globe"
        case .diff: return "plusminus"
        case .image: return "photo"
        case .terminal: return "terminal"
        case .textFile: return "doc.text"
        }
    }

    public var kindLabel: String {
        switch kind {
        case .webPreview: return "preview"
        case .diff: return "diff"
        case .image: return "image"
        case .terminal: return "terminal"
        case .textFile: return "file"
        }
    }

    /// Items with the same key replace each other instead of piling up (e.g. one diff per session).
    var dedupeKey: String {
        let s = sessionID ?? "-"
        switch kind {
        case .webPreview(let url, _): return "web:\(url.absoluteString)"
        case .diff: return "diff:\(s)"
        case .image(let url): return "img:\(url.path)"
        case .terminal: return "term"
        case .textFile(let url): return "file:\(url.path)"
        }
    }
}

/// How much horizontal room we have. Decided purely from the live window width so it follows
/// iPad split view / Stage Manager and iPhone Duo fold/unfold automatically.
public enum LayoutClass: Equatable {
    /// iPhone, folded iPhone Duo, narrow iPad slide-over: media pops up as a card, tap → fullscreen.
    case compact
    /// iPad, unfolded iPhone Duo: media docks into the right half of the window automatically.
    case wide

    /// Points of width at which the right-half media pane still leaves a usable (≥ ~350pt) chat column.
    public static let wideThreshold: CGFloat = 700

    public static func resolve(width: CGFloat, horizontalSizeClass: UserInterfaceSizeClass?) -> LayoutClass {
        if horizontalSizeClass == .compact { return .compact }
        return width >= wideThreshold ? .wide : .compact
    }
}

/// Owns media items and decides how they are presented for the current `LayoutClass`.
@MainActor
@Observable
public final class MediaCenter {
    public private(set) var items: [MediaItem] = []

    // Wide layout: right-half pane
    public var paneItemID: UUID?
    public var isPaneOpen = false

    // Compact layout: floating card + fullscreen cover
    public var cardItemID: UUID?
    public var fullscreenItem: MediaItem?

    public private(set) var layout: LayoutClass = .compact

    /// Set by the memory-slimming delegate when the app goes to background; web views tear down.
    public var webViewsSuspended = false

    public init() {}

    public func item(_ id: UUID?) -> MediaItem? {
        guard let id else { return nil }
        return items.first { $0.id == id }
    }

    public var paneItem: MediaItem? { item(paneItemID) }
    public var cardItem: MediaItem? { item(cardItemID) }

    public func items(for sessionID: String?) -> [MediaItem] {
        items.filter { $0.sessionID == nil || $0.sessionID == sessionID }
    }

    /// Add or refresh an item. With `autoPresent`, it pops up immediately:
    /// a card on compact layouts, the right-half pane on wide layouts.
    public func publish(_ item: MediaItem, autoPresent: Bool = true) {
        var item = item
        if let idx = items.firstIndex(where: { $0.dedupeKey == item.dedupeKey }) {
            item = MediaItem(id: items[idx].id, kind: item.kind, title: item.title, subtitle: item.subtitle,
                             sessionID: item.sessionID, createdAt: item.createdAt)
            items[idx] = item
            if fullscreenItem?.id == item.id { fullscreenItem = item }
        } else {
            items.append(item)
        }
        guard autoPresent else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            switch layout {
            case .wide:
                paneItemID = item.id
                isPaneOpen = true
            case .compact:
                if fullscreenItem == nil { cardItemID = item.id }
            }
        }
    }

    /// User tapped a media card / inline entry.
    public func open(_ item: MediaItem) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            switch layout {
            case .wide:
                paneItemID = item.id
                isPaneOpen = true
            case .compact:
                cardItemID = nil
                fullscreenItem = item
            }
        }
    }

    public func dismissCard() {
        withAnimation(.easeOut(duration: 0.2)) { cardItemID = nil }
    }

    public func closePane() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { isPaneOpen = false }
    }

    public func togglePane() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            if isPaneOpen { isPaneOpen = false }
            else if paneItemID != nil || !items.isEmpty {
                if paneItem == nil { paneItemID = items.last?.id }
                isPaneOpen = true
            }
        }
    }

    public func remove(_ item: MediaItem) {
        items.removeAll { $0.id == item.id }
        if cardItemID == item.id { cardItemID = nil }
        if fullscreenItem?.id == item.id { fullscreenItem = nil }
        if paneItemID == item.id {
            paneItemID = items.last?.id
            if paneItemID == nil { isPaneOpen = false }
        }
    }

    /// Re-home whatever is on screen when the window crosses the wide threshold
    /// (iPad multitasking resize, iPhone Duo unfold / fold, rotation).
    public func layoutChanged(to newLayout: LayoutClass) {
        guard newLayout != layout else { return }
        let old = layout
        layout = newLayout
        switch (old, newLayout) {
        case (.compact, .wide):
            // fullscreen or card → dock into the right half
            if let target = fullscreenItem ?? cardItem {
                paneItemID = target.id
                isPaneOpen = true
            }
            fullscreenItem = nil
            cardItemID = nil
        case (.wide, .compact):
            // docked pane → floating card (user can tap to go fullscreen)
            if isPaneOpen, let item = paneItem { cardItemID = item.id }
            isPaneOpen = false
        default:
            break
        }
    }
}
