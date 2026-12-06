import AppKit

/// Asks “Save / Don’t Save / Cancel” before a Bucket Settings window with an unsaved lifecycle draft
/// closes (⌘W, close button) or the app quits (spec 8.1, review P1-5).
///
/// SwiftUI owns the window delegate, so the guard sits in front of it and forwards everything it
/// doesn’t handle itself to the original delegate.
@MainActor
final class UnsavedChangesGuard: NSObject, NSWindowDelegate {
    private static var guards: [ObjectIdentifier: UnsavedChangesGuard] = [:]

    private weak var window: NSWindow?
    private var original: NSWindowDelegate?
    private let model: LifecycleEditorModel
    private let showLifecycle: () -> Void
    private var isAsking = false

    private init(window: NSWindow, model: LifecycleEditorModel, showLifecycle: @escaping () -> Void) {
        self.window = window
        self.original = window.delegate
        self.model = model
        self.showLifecycle = showLifecycle
        super.init()
    }

    static func install(on window: NSWindow, model: LifecycleEditorModel, showLifecycle: @escaping () -> Void) {
        let key = ObjectIdentifier(window)
        guard guards[key] == nil, !(window.delegate is UnsavedChangesGuard) else { return }
        let guardian = UnsavedChangesGuard(window: window, model: model, showLifecycle: showLifecycle)
        guards[key] = guardian
        window.delegate = guardian
    }

    /// Called from `applicationShouldTerminate`: true when a window with unsaved rules took over (the quit is
    /// cancelled for now and resumed after Save / Don’t Save).
    static func interceptTermination() -> Bool {
        guard let guardian = guards.values.first(where: { $0.model.isDirty && $0.window?.isVisible == true }) else { return false }
        guardian.ask(then: .terminate)
        return true
    }

    // MARK: Forwarding to SwiftUI’s delegate

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original, original.responds(to: aSelector) { return original }
        return super.forwardingTarget(for: aSelector)
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.isDirty {
            ask(then: .close)
            return false
        }
        return original?.windowShouldClose?(sender) ?? true
    }

    func windowWillClose(_ notification: Notification) {
        original?.windowWillClose?(notification)
        if let window { Self.guards[ObjectIdentifier(window)] = nil }
    }

    // MARK: Sheet

    private enum Then { case close, terminate }

    private func ask(then next: Then) {
        guard let window, !isAsking else { return }
        isAsking = true
        window.makeKeyAndOrderFront(nil)
        let alert = NSAlert()
        alert.messageText = String(localized: "Do you want to save the changes to the lifecycle rules of “\(model.ref.bucket)”?")
        alert.informativeText = String(localized: "Your changes will be lost if you don’t save them.")
        alert.addButton(withTitle: String(localized: "Save…"))
        let dontSave = alert.addButton(withTitle: String(localized: "Don’t Save"))
        dontSave.hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAsking = false
                switch response {
                case .alertFirstButtonReturn:
                    // Same path as “Save to Bucket…”: conflict check and summary first.
                    self.model.afterSave = { [weak self] in self?.finish(next) }
                    self.showLifecycle()
                    self.model.saveRequested = true
                case .alertSecondButtonReturn:
                    self.model.revert()
                    self.finish(next)
                default:
                    break
                }
            }
        }
    }

    private func finish(_ next: Then) {
        switch next {
        case .close:
            window?.close()
        case .terminate:
            window?.close()
            NSApp.terminate(nil)
        }
    }
}
