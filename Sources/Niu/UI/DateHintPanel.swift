import AppKit
import FalciotDates

typealias DateHintPanel = FalciotDates.DateHintPanel

extension DateHintPanel {
    static let shared = DateHintPanel { moment in
        .init(relative: DateHint.ago(moment.ms), seconds: L("Seconds"), milliseconds: L("Milliseconds"),
              noZone: L("The value has no time zone: read as UTC."), copy: L("Copy"), locale: Localization.locale)
    }
}

/// A place of a view where a date is: the pointer resting there shows the date's card. The view (or its owner) keeps
/// it; `moment` is asked for when the pointer comes, so a reused cell only has to keep it current.
@MainActor
final class DateHover: NSObject {
    private weak var view: NSView?
    private var area: NSTrackingArea?
    private let rect: NSRect?
    var moment: () -> DateHint.Moment?

    /// `rect` nil: all of the view, whatever its size becomes.
    init(view: NSView, rect: NSRect? = nil, moment: @escaping () -> DateHint.Moment? = { nil }) {
        self.view = view
        self.rect = rect
        self.moment = moment
        super.init()
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInKeyWindow]
        if rect == nil { options.insert(.inVisibleRect) }
        let a = NSTrackingArea(rect: rect ?? .zero, options: options, owner: self, userInfo: nil)
        view.addTrackingArea(a)
        area = a
    }

    /// The view is going away with the pointer perhaps still on it (no exit event will come): the card goes.
    func retire() { DateHintPanel.shared.leave(self) }

    func remove() {
        if let area { view?.removeTrackingArea(area) }
        area = nil
        DateHintPanel.shared.leave(self)
    }

    // A tracking area sends its owner `mouseEntered:` and `mouseExited:`: the Objective-C names are given here,
    // since on a class that is not a responder Swift would name these methods `mouseEnteredWith:` and they would
    // never be called.
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { enter() }

    /// The view was just put where the pointer already is (a tracking area added then sends no enter): the card as if
    /// the pointer had come.
    func enterIfInside() {
        guard let view, let window = view.window else { return }
        let p = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if (rect ?? view.visibleRect).contains(p) { enter() }
    }

    private func enter() {
        guard let view, let window = view.window, let m = moment() else { return }
        let r = view.convert(rect ?? view.visibleRect, to: nil)
        DateHintPanel.shared.enter(self, m, at: window.convertToScreen(r))
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) { DateHintPanel.shared.leave(self) }
}
