import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import SwiftUI

/// Favorites + one section per account with its buckets (spec 3.2).
struct SidebarView: View {
    @Bindable var browser: BrowserState
    let model = AppModel.shared
    @State private var collapsed: Set<UUID> = []
    @State private var bucketFilter = ""
    @Environment(\.openSettings) private var openSettings

    private var showsFilter: Bool { model.sessions.values.contains { $0.buckets.count > 20 } }

    var body: some View {
        List(selection: $browser.sidebarSelection) {
            if !model.favorites.isEmpty {
                Section("Favorites") {
                    ForEach(model.favorites) { favorite in
                        Label(favorite.label, systemImage: favorite.location.prefix.isEmpty ? "cylinder" : "folder")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .tag(SidebarSelection.favorite(favorite.id))
                            .locationDropTarget(browser: browser, target: favorite.location,
                                                springLoad: { browser.navigate(to: favorite.location) })
                            .contextMenu {
                                Button("Open in New Tab") { browser.openInNewTab(favorite.location) }
                                Button("Open in New Window") { browser.openInNewWindow(favorite.location) }
                                Divider()
                                Button("Remove from Favorites") { model.removeFavorite(favorite.id) }
                            }
                    }
                    .onMove { model.favorites.move(fromOffsets: $0, toOffset: $1) }
                }
            }
            ForEach(model.accounts) { account in
                if let session = model.sessions[account.id] {
                    Section(isExpanded: Binding(get: { !collapsed.contains(account.id) },
                                                set: { if $0 { collapsed.remove(account.id) } else { collapsed.insert(account.id) } })) {
                        AccountBuckets(session: session, browser: browser, filter: bucketFilter)
                    } header: {
                        AccountHeader(session: session, browser: browser, openAccountSettings: openAccountSettings)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .modifier(BucketFilterModifier(enabled: showsFilter, text: $bucketFilter))
        .navigationSplitViewColumnWidth(min: 200, ideal: 226, max: 320)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Menu {
                    Button("New Bucket…") { browser.sheet = .newBucket(accountID: browser.location?.accountID ?? model.accounts.first?.id) }
                        .disabled(model.accounts.isEmpty)
                    Button("Add Bucket by Name…") {
                        if let id = browser.location?.accountID ?? model.accounts.first?.id { browser.sheet = .addBucketByName(accountID: id) }
                    }
                    .disabled(model.accounts.isEmpty)
                    Divider()
                    Button("Add Account…") { browser.sheet = .addAccount(startWithImport: false) }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Add")
                .help("New Bucket, Add Bucket by Name, Add Account")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onChange(of: browser.sidebarSelection) { _, selection in
            switch selection {
            case .bucket(let ref):
                if browser.location?.bucket != ref.bucket || browser.location?.accountID != ref.accountID {
                    browser.openBucket(ref)
                }
            case .favorite(let id):
                if let favorite = model.favorites.first(where: { $0.id == id }), browser.location != favorite.location {
                    browser.navigate(to: favorite.location)
                }
            case nil:
                break
            }
        }
        .onAppear {
            for session in model.sessions.values { session.refreshBucketsIfNeeded() }
        }
    }

    private func openAccountSettings(_ id: UUID) {
        model.settingsTab = .accounts
        model.settingsAccountSelection = id
        openSettings()
    }
}

private struct BucketFilterModifier: ViewModifier {
    var enabled: Bool
    @Binding var text: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, placement: .sidebar, prompt: Text("Filter Buckets"))
        } else {
            content
        }
    }
}

/// Section header: account name, state glyphs, preset label (spec 3.2, 9.4).
private struct AccountHeader: View {
    let session: AccountSession
    let browser: BrowserState
    let openAccountSettings: (UUID) -> Void
    @State private var showSecurity = false
    @State private var showProblem = false

    var body: some View {
        HStack(spacing: 4) {
            Text(session.account.name).lineLimit(1)
            if case .insecure(let scope) = session.security {
                Button { showSecurity = true } label: {
                    Image(systemName: "lock.open.fill")
                        .foregroundStyle(scope == .remote && session.tunnel == nil ? Color.orange : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Connection not encrypted")
                .help("Connection not encrypted")
                .popover(isPresented: $showSecurity, arrowEdge: .trailing) {
                    InsecurePopover(session: session) { openAccountSettings(session.account.id) }
                }
            }
            if let tunnel = session.tunnel {
                TunnelIndicator(tunnel: tunnel)
            }
            if session.bucketsPhase == .loading, !(session.tunnel?.isBusy ?? false) {
                ProgressView().controlSize(.mini)
            } else if let problem = session.problem, !(problem.kind == .sshTunnel && session.tunnel?.failure != nil) {
                Button { showProblem = true } label: {
                    Image(systemName: problem.kind == .signInRequired ? "person.badge.clock" : "exclamationmark.triangle.fill")
                        .foregroundStyle(problem.kind == .signInRequired ? Color.secondary : Color.orange)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(problem.title)
                .popover(isPresented: $showProblem, arrowEdge: .trailing) {
                    ProblemPopover(problem: problem, session: session, browser: browser,
                                   openAccountSettings: { openAccountSettings(session.account.id) })
                }
            }
            Spacer(minLength: 4)
            // 8 pt from the sidebar edge, readable contrast (review P1-2 item 3, P2-19).
            Text(kindLabel).font(.caption).foregroundStyle(.secondary)
                .padding(.trailing, 8)
        }
        .contextMenu {
            Button("Refresh Buckets") { Task { await session.refreshBuckets() } }
            if let tunnel = session.tunnel {
                Button("Reconnect SSH Tunnel") { tunnel.reconnect() }
            }
            Button("New Bucket…") { browser.sheet = .newBucket(accountID: session.account.id) }
            Button("Add Bucket by Name…") { browser.sheet = .addBucketByName(accountID: session.account.id) }
            Divider()
            Button("Account Settings…") { openAccountSettings(session.account.id) }
        }
    }

    private var kindLabel: String {
        switch session.account.kind {
        case .amazonS3: "AWS"
        case .minio: "MinIO"
        case .otherS3Compatible: "S3"
        }
    }
}

/// Tunnel glyph (spec 9.7): grey when configured / connected, spinner while (re)connecting,
/// red triangle with a popover when failed.
private struct TunnelIndicator: View {
    let tunnel: AccountTunnel
    @State private var showFailure = false

    var body: some View {
        if tunnel.isBusy {
            ProgressView().controlSize(.mini)
                .help(statusText)
                .accessibilityLabel(statusText)
        } else if let failure = tunnel.failure {
            Button { showFailure = true } label: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help(String(localized: "SSH tunnel disconnected"))
            .accessibilityLabel(String(localized: "SSH tunnel disconnected"))
            .popover(isPresented: $showFailure, arrowEdge: .trailing) {
                TunnelFailurePopover(tunnel: tunnel, failure: failure) { showFailure = false }
            }
        } else {
            // Plain `network`: the badged symbol was a blur at section-header size (review N3-6).
            Image(systemName: "network")
                .foregroundStyle(.secondary)
                .imageScale(.small)
                .help(tunnel.accessibilityDescription)
                .accessibilityLabel(tunnel.accessibilityDescription)
        }
    }

    private var statusText: String {
        tunnel.state.subtitle(via: tunnel.viaLabel) ?? tunnel.accessibilityDescription
    }
}

private struct TunnelFailurePopover: View {
    let tunnel: AccountTunnel
    let failure: SSHTunnelFailure
    let dismiss: () -> Void
    @State private var showDetails = false

    var body: some View {
        let error = AppError.fromTunnel(failure.error)
        VStack(alignment: .leading, spacing: 8) {
            Label("SSH Tunnel Disconnected", systemImage: "exclamationmark.triangle.fill").font(.headline)
            Text(error.message).fixedSize(horizontal: false, vertical: true)
            if let host = failure.host ?? failure.hopIndex.map({ tunnel.hops[$0].host }) {
                Text("Failed at \(host)").font(.callout).foregroundStyle(.secondary)
            }
            if showDetails { ErrorDetailsView(details: failure.error.technicalDetails) }
            HStack {
                Button("Reconnect") {
                    tunnel.reconnect()
                    dismiss()
                }
                Button(showDetails ? "Hide Details" : "Show Details") { showDetails.toggle() }
            }
        }
        .padding()
        .frame(width: 320)
    }
}

struct InsecurePopover: View {
    let session: AccountSession
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Connection is not encrypted", systemImage: "lock.open.fill").font(.headline)
            if case .sshThenUnencrypted(let lastHop) = session.routeSecurity {
                Text("Encrypted by SSH up to “\(lastHop)”, unencrypted from there to the endpoint \(session.hostLabel).")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("“\(session.account.name)” uses HTTP. File contents, names and request details can be read or altered by anyone on the network path to \(session.hostLabel). Your secret key itself is not transmitted.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Connection Settings…", action: openSettings)
        }
        .padding()
        .frame(width: 320)
    }
}

private struct ProblemPopover: View {
    let problem: AppError
    let session: AccountSession
    let browser: BrowserState
    let openAccountSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(problem.title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.primary)
                .symbolRenderingMode(.multicolor)
            Text(problem.message)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                switch problem.kind {
                case .needsAccess(let purpose):
                    Button("Grant Access…") { browser.sheet = .grantAccess(purpose) }
                case .untrustedCertificate(let certificate):
                    Button("Review Certificate…") { browser.sheet = .trustCertificate(accountID: session.account.id, certificate) }
                case .credentialsRejected, .missingSecret, .unsupportedProfile:
                    Button("Open Account Settings…", action: openAccountSettings)
                case .localNetworkDenied:
                    Button("Open Local Network Settings…") { LocalNetworkSettings.open() }
                    Button("Try Again") { session.invalidateConnection(); Task { await session.refreshBuckets() } }
                default:
                    Button("Try Again") { Task { await session.refreshBuckets() } }
                }
                if !problem.details.isEmpty {
                    Button("Show Details") { browser.sheet = .errorDetails(problem) }
                }
            }
        }
        .controlSize(.regular)
        .padding()
        .frame(width: 320)
        // The sidebar header styles its text as secondary/caption; the popover must not inherit that.
        .environment(\.font, .body)
    }
}

/// Bucket rows (or the placeholders) of one account.
private struct AccountBuckets: View {
    let session: AccountSession
    let browser: BrowserState
    let filter: String

    var body: some View {
        let buckets = session.buckets.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }
        if case .failed(let error) = session.bucketsPhase, case .needsAccess(let purpose) = error.kind {
            HStack {
                Text("Needs Access").foregroundStyle(.secondary)
                Spacer()
                Button("Grant Access…") { browser.sheet = .grantAccess(purpose) }
                    .controlSize(.small)
                    .accessibilityLabel("Grant access to the .aws folder")
            }
            .selectionDisabled()
        } else if case .failed(let error) = session.bucketsPhase, error.kind == .signInRequired {
            Button("Sign In to Load Buckets…") { browser.sheet = .errorDetails(error) }
                .buttonStyle(.link)
                .selectionDisabled()
        }
        if session.cantListBuckets {
            VStack(alignment: .leading, spacing: 4) {
                Text("Can’t list buckets").foregroundStyle(.secondary)
                Button("Add Bucket by Name…") { browser.sheet = .addBucketByName(accountID: session.account.id) }
                    .buttonStyle(.link)
                    .controlSize(.small)
            }
            .selectionDisabled()
        }
        ForEach(buckets, id: \.self) { bucket in
            BucketRow(session: session, bucket: bucket, browser: browser)
                .tag(SidebarSelection.bucket(BucketRef(accountID: session.account.id, bucket: bucket)))
        }
    }
}

private struct BucketRow: View {
    let session: AccountSession
    let bucket: String
    let browser: BrowserState

    var body: some View {
        let ref = BucketRef(accountID: session.account.id, bucket: bucket)
        let location = Location(accountID: session.account.id, bucket: bucket)
        HStack(spacing: 4) {
            Label {
                Text(bucket).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: "cylinder")
            }
            Spacer(minLength: 2)
            if session.versioning[bucket] == .enabled {
                Image(systemName: "clock.arrow.circlepath")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                    .accessibilityLabel("Versioning enabled")
                    .help("Versioning enabled")
            }
        }
        .help(bucket)
        // Upload / move into the bucket root; hovering opens the bucket (spec 12.1).
        .locationDropTarget(browser: browser, target: location, springLoad: { browser.openBucket(ref) })
        .contextMenu {
            Button("Open in New Tab") { browser.openInNewTab(location) }
            Button("Open in New Window") { browser.openInNewWindow(location) }
            Divider()
            Button("Bucket Settings…") { browser.openBucketSettings(ref) }
            Button("Add to Favorites") { AppModel.shared.addFavorite(location) }
            Button("Copy S3 URI") { browser.writePasteboard("s3://\(bucket)/") }
            Button("Copy Bucket Name") { browser.writePasteboard(bucket) }
            Divider()
            Button("Refresh") {
                AppModel.shared.listings.invalidate(accountID: session.account.id, bucket: bucket)
                Task { await session.loadVersioning(bucket: bucket, force: true) }
                if browser.location?.bucket == bucket { browser.refresh() }
            }
            if session.manualBuckets.contains(bucket) {
                Button("Remove from Sidebar") { session.removeBucketFromSidebar(bucket) }
            }
            Divider()
            Button("Delete Bucket…") { browser.sheet = .deleteBucket(ref) }
        }
    }
}
