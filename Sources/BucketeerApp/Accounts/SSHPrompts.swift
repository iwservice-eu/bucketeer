import AppKit
import BucketeerAccounts
import BucketeerSSH
import SwiftUI

/// Presents a SwiftUI view as a document-modal sheet on the frontmost window (or a window of its own when
/// none is open) and waits for its answer. Prompts are shown one after another — in a jump host chain
/// the host-key sheets appear in order (spec 9.7).
@MainActor
enum SheetPresenter {
    private static var busy = false
    private static var queue: [CheckedContinuation<Void, Never>] = []

    static func present<Result: Sendable, Content: View>(
        fallback: Result,
        @ViewBuilder content: @escaping @MainActor (_ finish: @escaping @MainActor (Result) -> Void) -> Content
    ) async -> Result {
        await acquire()
        defer { release() }
        return await show(content: content)
    }

    private static func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { queue.append($0) }
    }

    private static func release() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    private static func show<Result: Sendable, Content: View>(
        content: @escaping @MainActor (_ finish: @escaping @MainActor (Result) -> Void) -> Content
    ) async -> Result {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result, Never>) in
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200),
                                styleMask: [.titled, .docModalWindow], backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            let parent = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
            let state = FinishState()
            let finish: @MainActor (Result) -> Void = { result in
                guard !state.finished else { return }
                state.finished = true
                if let sheetParent = panel.sheetParent { sheetParent.endSheet(panel) } else { panel.orderOut(nil) }
                continuation.resume(returning: result)
            }
            SheetSizing.host(content(finish), in: panel)
            if let parent {
                parent.beginSheet(panel)
            } else {
                panel.center()
                NSApp.activate()
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    @MainActor private final class FinishState {
        var finished = false
    }
}

/// Shared sizing for the AppKit-hosted SwiftUI sheets (SSH prompts and transfer prompts, review N2-1). The window
/// follows the content's real (wrapped) height: `fittingSize` measured `Grid`s with wrapping text ~30 pt short,
/// which squeezed the 20 pt padding. The content reports its height and the sheet resizes, also when it grows
/// (`Show Details`).
@MainActor
enum SheetSizing {
    static func host<Content: View>(_ content: Content, in window: NSWindow) {
        let box = WindowBox()
        box.window = window
        let hosting = NSHostingController(rootView: SelfSizingContent(content: content, box: box))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        let width = hosting.sizeThatFits(in: NSSize(width: 10_000, height: 10_000)).width
        let size = hosting.sizeThatFits(in: NSSize(width: width, height: 10_000))
        window.setContentSize(size)
    }

    @MainActor final class WindowBox {
        weak var window: NSWindow?

        func resize(to size: CGSize) {
            guard let window, size.height > 0 else { return }
            let current = window.contentRect(forFrameRect: window.frame).size
            guard abs(current.height - size.height) > 0.5 || abs(current.width - size.width) > 0.5 else { return }
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            // Keep the top edge where it is (sheets hang from the parent's title bar).
            frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
            let animate = window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            window.setFrame(frame, display: true, animate: animate)
        }
    }

    private struct SelfSizingContent<Inner: View>: View {
        let content: Inner
        let box: WindowBox

        var body: some View {
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { box.resize(to: $0) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
        }
    }
}

// MARK: - First connection: trust the host key?

enum HostKeyTrustPrompt {
    static func ask(_ request: SSHHostKeyTrustRequest, accountName: String?) async -> Bool {
        await SheetPresenter.present(fallback: false) { finish in
            HostKeyTrustSheet(request: request, onDecision: finish)
        }
    }
}

/// “Connect to “bastion.example.com” for the first time?” (spec 9.7, mockup 10). No default button:
/// Return doesn't trust anything.
struct HostKeyTrustSheet: View {
    let request: SSHHostKeyTrustRequest
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 34)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Connect to “\(request.host)” for the first time?").font(.headline)
                    if request.hopCount > 1 {
                        Text(chainNote).font(.callout).foregroundStyle(.secondary)
                    }
                    Text("Bucketeer hasn’t seen this SSH host before. Compare the fingerprint with one you got from your administrator before continuing.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Host").foregroundStyle(.secondary)
                    Text(verbatim: "\(request.host):\(request.port)").textSelection(.enabled)
                }
                GridRow {
                    Text("Key type").foregroundStyle(.secondary)
                    Text(request.key.displayType)
                }
                GridRow(alignment: .top) {
                    Text("SHA256").foregroundStyle(.secondary)
                    Text(fingerprintBody)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Fingerprint \(request.key.fingerprintSHA256)")
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            Text("The key is remembered for this account. You’ll be warned if it ever changes.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Copy Fingerprint") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(request.key.fingerprintSHA256, forType: .string)
                }
                Spacer()
                Button("Cancel", role: .cancel) { onDecision(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Trust and Connect") { onDecision(true) }
            }
        }
        .padding(20)
        .frame(width: 480)
        #if DEBUG
        .task {
            if let delay = SSHDebugHooks.autoTrustDelay {
                try? await Task.sleep(for: .seconds(delay))
                onDecision(true)
            }
        }
        #endif
    }

    private var fingerprintBody: String {
        let value = request.key.fingerprintSHA256
        return value.hasPrefix("SHA256:") ? String(value.dropFirst("SHA256:".count)) : value
    }

    private var chainNote: String {
        if let through = request.reachedThrough {
            return String(localized: "Jump host \(request.hopIndex + 1) of \(request.hopCount), reached through \(through)")
        }
        return String(localized: "Jump host \(request.hopIndex + 1) of \(request.hopCount)")
    }
}

// MARK: - Changed host key

enum HostKeyChangedDecision: Sendable, Equatable { case stayDisconnected, replace }

enum HostKeyChangedPrompt {
    static func ask(host: String, port: Int, accountName: String, expected: SSHTrustedHostKey,
                    received: SSHHostKeyInfo) async -> HostKeyChangedDecision {
        await SheetPresenter.present(fallback: .stayDisconnected) { finish in
            HostKeyChangedSheet(host: host, port: port, expected: expected, received: received, onDecision: finish)
        }
    }
}

/// The “host key has changed” sheet in the critical-alert style (HIG): caution symbol, plain sheet background,
/// fingerprints in a tinted box. `Stay Disconnected` is the default and Esc stays disconnected too.
/// (A custom red border was clipped by the sheet’s rounded corners on macOS 26 — removed.)
struct HostKeyChangedSheet: View {
    let host: String
    let port: Int
    let expected: SSHTrustedHostKey
    let received: SSHHostKeyInfo
    let onDecision: (HostKeyChangedDecision) -> Void
    @State private var showDetails = false
    @State private var confirmReplace = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.system(size: 34))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("The SSH host key for “\(host)” has changed").font(.headline)
                    Text("Someone may be intercepting this connection, or the server was reinstalled. Bucketeer has disconnected this account. Don’t continue unless you know why the key changed.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow(alignment: .top) {
                    Text("Expected").foregroundStyle(.secondary)
                    fingerprint("\(SSHKeyAlgorithm(wireName: expected.algorithm)?.displayName ?? expected.algorithm) \(expected.fingerprintSHA256)")
                }
                GridRow(alignment: .top) {
                    Text("Received").foregroundStyle(.secondary)
                    fingerprint("\(received.displayType) \(received.fingerprintSHA256)")
                }
                GridRow {
                    Text("Trusted on").foregroundStyle(.secondary)
                    Text(expected.trustedAt.formatted(date: .abbreviated, time: .omitted))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.35), lineWidth: 1))
            if showDetails {
                ErrorDetailsView(details: """
                    Host: \(host):\(port)
                    Expected: \(expected.algorithm) \(expected.fingerprintSHA256)
                    Received: \(received.openSSHPublicKey)
                    Received fingerprint: \(received.fingerprintSHA256)
                    """)
            }
            HStack {
                Button("Replace Trusted Key…", role: .destructive) { confirmReplace = true }
                Spacer()
                Button(showDetails ? "Hide Details" : "Show Details") { showDetails.toggle() }
                Button("Stay Disconnected") { onDecision(.stayDisconnected) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onExitCommand { onDecision(.stayDisconnected) }
        #if DEBUG
        .task {
            // `BUCKETEER_DEBUG_HOSTKEY_SHEET=details` opens Show Details after a moment (checks that the sheet grows).
            guard SSHDebugHooks.environment["BUCKETEER_DEBUG_HOSTKEY_SHEET"] == "details" else { return }
            try? await Task.sleep(for: .seconds(3))
            showDetails = true
        }
        #endif
        .alert("Replace the trusted key for “\(host)”?", isPresented: $confirmReplace) {
            Button("Replace Key", role: .destructive) { onDecision(.replace) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only do this if your administrator confirmed the new fingerprint \(received.fingerprintSHA256). Bucketeer will connect and trust the new key for this account.")
        }
    }

    private func fingerprint(_ text: String) -> some View {
        Text(text)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Key passphrase

enum PassphrasePrompt {
    static func ask(_ prompt: SSHPassphrasePrompt) async -> SSHPassphraseAnswer? {
        await SheetPresenter.present(fallback: nil) { finish in
            PassphraseSheet(prompt: prompt, onFinish: finish)
        }
    }
}

struct PassphraseSheet: View {
    let prompt: SSHPassphrasePrompt
    let onFinish: (SSHPassphraseAnswer?) -> Void
    @State private var passphrase = ""
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "key.fill").font(.system(size: 30)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Enter the passphrase for “\((prompt.keyPath as NSString).lastPathComponent)”").font(.headline)
                    Text("Needed to sign in to \(prompt.host). Without Remember in Keychain, Bucketeer asks once per session.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            SecureField("Passphrase", text: $passphrase)
                .onSubmit { if !passphrase.isEmpty { onFinish(SSHPassphraseAnswer(passphrase: passphrase, remember: remember)) } }
            Toggle("Remember in Keychain", isOn: $remember)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onFinish(nil) }.keyboardShortcut(.cancelAction)
                Button("Connect") { onFinish(SSHPassphraseAnswer(passphrase: passphrase, remember: remember)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(passphrase.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
