import AppKit
import BucketeerAccounts
import SwiftUI

// MARK: - Sandbox folder access (spec 9.8)

@MainActor
enum FolderAccessPanel {
    /// Shows `NSOpenPanel` already pointed at the folder; records the grant. Returns true on success.
    static func run(_ purpose: FolderPurpose, directory: URL? = nil, window: NSWindow? = NSApp.keyWindow) async -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = String(localized: "Grant Access")
        panel.directoryURL = directory ?? FolderAccessStore.suggestedURL(for: purpose)
        switch purpose {
        case .awsProfiles: panel.message = String(localized: "Select the “.aws” folder to let Bucketeer read your AWS profiles.")
        case .sshKeys: panel.message = String(localized: "Select the folder with your SSH keys.")
        case .sshAgentSocket: panel.message = String(localized: "Select the folder that contains the SSH agent socket.")
        case .downloads: panel.message = String(localized: "Select a folder for downloads.")
        }
        while true {
            let response: NSApplication.ModalResponse
            if let window {
                response = await panel.beginSheetModal(for: window)
            } else {
                response = panel.runModal()
            }
            guard response == .OK, let url = panel.url else { return false }
            if purpose == .awsProfiles {
                let fm = FileManager.default
                let ok = fm.fileExists(atPath: url.appending(path: "config").path) || fm.fileExists(atPath: url.appending(path: "credentials").path)
                if !ok {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "This folder doesn’t contain AWS profiles.")
                    alert.informativeText = String(localized: "Choose the “.aws” folder in your home folder. It contains the files “config” and “credentials”.")
                    alert.addButton(withTitle: String(localized: "Choose Again"))
                    alert.addButton(withTitle: String(localized: "Cancel"))
                    if alert.runModal() == .alertFirstButtonReturn { continue }
                    return false
                }
            }
            do {
                try AppModel.shared.grantFolder(url, purpose: purpose)
                return true
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
                return false
            }
        }
    }
}

/// Explains why before showing the open panel (only for “system” folders: .aws, agent socket).
struct GrantAccessSheet: View {
    let purpose: FolderPurpose
    /// Folder to pre-select instead of the purpose's default (e.g. a custom agent socket's folder).
    var directory: URL? = nil
    let onFinish: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield").font(.system(size: 36)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text(explanation).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(points, id: \.text) { point in
                    Label(point.text, systemImage: point.symbol)
                }
            }
            .padding(.leading, 48)
            Text("Remembered until you remove it in Settings ▸ Advanced ▸ Folder Access.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Not Now", role: .cancel) {
                    onFinish(false)
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Choose Folder…") {
                    let window = NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow
                    dismiss()
                    Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        let granted = await FolderAccessPanel.run(purpose, directory: directory, window: window)
                        onFinish(granted)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var title: String {
        switch purpose {
        case .awsProfiles: String(localized: "Allow Bucketeer to read your AWS profiles")
        case .sshAgentSocket: String(localized: "Allow Bucketeer to use your SSH agent")
        case .sshKeys: String(localized: "Allow Bucketeer to read your SSH keys")
        case .downloads: String(localized: "Allow Bucketeer to save downloads")
        }
    }

    private var explanation: String {
        switch purpose {
        case .awsProfiles:
            String(localized: "Bucketeer runs in a sandbox and can’t open the .aws folder by itself. In the next step the folder is already selected — just click Grant Access.")
        case .sshAgentSocket:
            String(localized: "Bucketeer runs in a sandbox and can’t reach the SSH agent’s socket by itself. In the next step the folder that contains it is already selected — just click Grant Access.")
        case .sshKeys:
            String(localized: "Bucketeer runs in a sandbox and can’t open the .ssh folder by itself. In the next step the folder is already selected — just click Grant Access.")
        default:
            String(localized: "Bucketeer runs in a sandbox and can’t open this folder by itself. In the next step the folder is already selected — just click Grant Access.")
        }
    }

    private var points: [(text: String, symbol: String)] {
        switch purpose {
        case .awsProfiles:
            [(String(localized: "Reads config and credentials when a linked account connects"), "doc.text"),
             (String(localized: "Updates the SSO sign-in cache in sso/cache"), "arrow.triangle.2.circlepath"),
             (String(localized: "Never copies your keys or edits your profiles"), "hand.raised")]
        case .sshAgentSocket:
            [(String(localized: "Asks the agent to sign in to SSH hosts of accounts that use it"), "key"),
             (String(localized: "Your private keys never leave the agent"), "hand.raised")]
        default:
            [(String(localized: "Used only to connect the accounts that need it"), "link"),
             (String(localized: "Never copies your keys"), "hand.raised")]
        }
    }
}

// MARK: - Certificate trust (spec 9.5)

struct TrustCertificateSheet: View {
    /// Account to update; nil when the caller handles `onTrust` (Add Account sheet).
    var accountID: UUID?
    let certificate: UntrustedCertificate
    var changed = false
    var onTrust: () -> Void = {}
    var onTrustFingerprint: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(accountID: UUID?, certificate: UntrustedCertificate, changed: Bool = false,
         onTrustFingerprint: ((String) -> Void)? = nil, onTrust: @escaping () -> Void = {}) {
        self.accountID = accountID
        self.certificate = certificate
        self.changed = changed
        self.onTrustFingerprint = onTrustFingerprint
        self.onTrust = onTrust
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.lock.fill").font(.system(size: 36)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Bucketeer can’t verify the identity of “\(certificate.host)”").font(.headline)
                    if changed {
                        Text("The certificate for this server has changed.").fontWeight(.semibold)
                    }
                    Text("The certificate isn’t trusted by this Mac (for example, it’s self-signed). If you expected this — for example it’s your own server — you can trust it for this account only.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Issued to").foregroundStyle(.secondary)
                    Text(certificate.summary)
                }
                GridRow(alignment: .top) {
                    Text("SHA-256").foregroundStyle(.secondary)
                    Text(certificate.formattedFingerprint)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            Text("Only this exact certificate is trusted, and only for this account. Verification isn’t turned off.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Trust for This Account") {
                    if let onTrustFingerprint {
                        onTrustFingerprint(certificate.sha256)
                    } else if let accountID, var account = AppModel.shared.account(accountID) {
                        account.trustedCertificateSHA256 = certificate.sha256
                        try? AppModel.shared.update(account)
                        if let session = AppModel.shared.session(accountID) {
                            AppModel.shared.listings.invalidate(accountID: accountID)
                            Task { await session.refreshBuckets() }
                        }
                    }
                    onTrust()
                    dismiss()
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
