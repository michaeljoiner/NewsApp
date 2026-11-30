import SwiftUI

// MARK: - Accounts tab

/// The Accounts tab of Manage Sources (PRD §5.1): the configured accounts —
/// local always first — with feed count, last sync, and a status dot, plus
/// the Add Account flow and per-account detail.
struct AccountsManagementView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var accountsStore: AccountsStore
    @State private var showAddPicker = false
    @State private var providerToAdd: AccountProvider?
    @State private var accountDetail: Account?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(accountCountLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ManagerHelpButton(title: "Accounts", items: [
                    ("desktopcomputer", "On My Mac",
                     "Your local library. Feeds you add here live on this Mac. Turn on iCloud sync in Settings to share them with your other devices."),
                    ("arrow.triangle.2.circlepath", "Sync accounts",
                     "Add a service like Feedbin or NewsBlur and it owns those subscriptions. Reading, starring, renames and folder moves sync both ways, and offline changes send on the next sync."),
                    ("sidebar.left", "In the sidebar",
                     "Each account gets its own section in the sidebar and in the Library tab."),
                    ("trash", "Removing an account",
                     "Removing an account only deletes its copies on this Mac. Nothing changes on the service."),
                ])
                Spacer()
                Button {
                    showAddPicker = true
                } label: {
                    Label("Add Account", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)

            Divider()

            List {
                ForEach(accountsStore.allAccounts) { account in
                    AccountRow(
                        account: account,
                        feedCount: feedStore.feedCount(forAccount: account.id),
                        status: account.isLocal ? nil : accountsStore.status(for: account.id),
                        onOpen: { accountDetail = account }
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { accountDetail = account }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 24, bottom: 4, trailing: 24))
                .managerRowSeparators()
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showAddPicker) {
            AddAccountPickerSheet { provider in
                showAddPicker = false
                providerToAdd = provider
            }
        }
        .sheet(item: $providerToAdd) { provider in
            AccountCredentialFormSheet(provider: provider)
        }
        .sheet(item: $accountDetail) { account in
            AccountDetailSheet(accountID: account.id)
        }
    }

    private var accountCountLabel: String {
        let count = accountsStore.allAccounts.count
        return count == 1 ? "1 Account" : "\(count) Accounts"
    }
}

private struct AccountRow: View {
    let account: Account
    let feedCount: Int
    /// nil for the local account (no sync lifecycle, no dot).
    let status: AccountsStore.SyncStatus?
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: account.isLocal ? "desktopcomputer" : "cloud")
                .font(.system(size: 16))
                .frame(width: 32, height: 32)
                .background(Color.secondary.opacity(0.12))
                .foregroundStyle(.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(account.label)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(feedCount == 1 ? "1 feed" : "\(feedCount) feeds")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let subtitle = statusSubtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()

            if let status {
                StatusDot(status: status)
            }

            Button("Details", action: onOpen)
                .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
    }

    private var statusSubtitle: String? {
        guard !account.isLocal else { return nil }
        switch status {
        case .syncing:
            return "Syncing…"
        case .paused(let until):
            return SyncEngineError.pausedDescription(until: until)
        case .error(let message):
            return message
        case .unavailable(let message):
            return message
        default:
            if let last = account.lastSyncedAt {
                return "Synced \(last.formatted(.relative(presentation: .named)))"
            }
            return "Not synced yet"
        }
    }
}

/// The PRD's ok / syncing / failed status dot, from the account's SyncStatus.
private struct StatusDot: View {
    let status: AccountsStore.SyncStatus

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(help)
    }

    private var color: Color {
        switch status {
        case .idle, .unavailable: return .secondary.opacity(0.5)
        case .syncing: return .orange
        // Paused is informational (a rate-limit window), never red.
        case .paused: return .yellow
        case .error: return .red
        case .synced: return .green
        }
    }

    private var help: String {
        switch status {
        case .idle: return "Idle"
        case .syncing: return "Syncing"
        case .unavailable(let message): return message
        case .paused(let until): return SyncEngineError.pausedDescription(until: until)
        case .error(let message): return message
        case .synced(let date): return "Synced \(date.formatted(.relative(presentation: .named)))"
        }
    }
}

// MARK: - Add Account picker

/// Grouped provider picker: Local (present, not removable, so not addable),
/// Web services, and Self-hosted (PRD §5.1). A one-line explanation under
/// the title and a help popover carry the "what is an account" story without
/// bloating the sheet.
private struct AddAccountPickerSheet: View {
    @EnvironmentObject private var accountsStore: AccountsStore
    @Environment(\.dismiss) private var dismiss
    @State private var showHelp = false
    let onPick: (AccountProvider) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Add Account")
                        .font(.title3.bold())
                    Text("An account syncs subscriptions and read state with a service. Your local library stays on this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button {
                    showHelp = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("About sync accounts")
                .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                    Text("With a sync account, the service owns your subscriptions and read state. NewsApp pulls its feeds and recent stories, and changes flow both ways: reading, starring, renames, and folder moves made here push back to the service, and changes from other apps show up here. Actions taken offline queue up and send on the next sync. Removing an account only removes its local copies; nothing changes on the service. NewsApp-only features like topics, radio, and prediction markets stay on this Mac.")
                        .font(.callout)
                        .frame(width: 320)
                        .padding()
                }
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            List {
                Section("Local") {
                    HStack(spacing: 10) {
                        Image(systemName: "desktopcomputer")
                            .frame(width: 24)
                        Text("On My Mac")
                        Spacer()
                        Text("Already added")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                }

                Section("Web") {
                    ForEach(AccountProvider.allCases.filter { !$0.isSelfHosted }) { provider in
                        providerRow(provider)
                    }
                }

                Section("Self-hosted") {
                    ForEach(AccountProvider.allCases.filter(\.isSelfHosted)) { provider in
                        providerRow(provider)
                    }
                }
            }
            .listStyle(.inset)
        }
        .frame(width: 400, height: 520)
    }

    @ViewBuilder
    private func providerRow(_ provider: AccountProvider) -> some View {
        let available = accountsStore.engineRegistry.engine(for: provider.kind) != nil
        Button {
            onPick(provider)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: provider.iconSystemName)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(provider.displayName)
                    Text(provider.blurb)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !available {
                    Text("Coming soon")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Credential form

/// Per-service credential form (PRD §5.1). The Add button validates through
/// the provider's engine (`authenticate`) before the account is kept; with
/// no engine registered for the kind, the form renders but Add stays
/// disabled with a coming-soon note.
///
/// Native-Mac shape, matching the app's other sheets: glyph + service name
/// header, a grouped Form with left-aligned labels, return-key flow through
/// the fields, and inline validation progress and error text — no alerts.
private struct AccountCredentialFormSheet: View {
    private enum Field: Hashable {
        case server, username, secret
    }

    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var accountsStore: AccountsStore
    @Environment(\.dismiss) private var dismiss
    let provider: AccountProvider
    /// When set, the sheet updates this account's stored secret instead of
    /// creating a new account: identity fields are fixed, only the secret is
    /// editable, and success re-validates before anything persists.
    var existingAccount: Account? = nil

    @State private var serverURLText = ""
    @State private var username = ""
    @State private var secret = ""
    @State private var isValidating = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private var isUpdate: Bool { existingAccount != nil }

    private var engine: (any SyncEngine)? {
        accountsStore.engineRegistry.engine(for: provider.kind)
    }

    private var canSubmit: Bool {
        guard engine != nil, !isValidating else { return false }
        if provider.asksForServerURL && normalizedServerURL == nil { return false }
        return !username.trimmingCharacters(in: .whitespaces).isEmpty && !secret.isEmpty
    }

    private var normalizedServerURL: URL? {
        AccountProvider.normalizedServerURL(serverURLText)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: provider.iconSystemName)
                    .font(.system(size: 16))
                    .frame(width: 32, height: 32)
                    .background(Color.secondary.opacity(0.12))
                    .foregroundStyle(.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName)
                        .font(.title3.bold())
                    Text(provider.blurb)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .disabled(isValidating)
            }
            .padding()

            Divider()

            Form {
                if provider.asksForServerURL {
                    Section {
                        TextField("Server URL", text: $serverURLText, prompt: Text("https://rss.example.com"))
                            .textContentType(.URL)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .server)
                            .onSubmit { focusedField = .username }
                            .disabled(isUpdate)
                    }
                }
                Section {
                    TextField(provider.usernameLabel, text: $username)
                        .textContentType(.username)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .username)
                        .onSubmit { focusedField = .secret }
                        .disabled(isUpdate)
                    SecureField(provider.secretLabel, text: $secret)
                        .textContentType(.password)
                        .focused($focusedField, equals: .secret)
                        .onSubmit {
                            if canSubmit { submit() }
                        }
                } footer: {
                    if let footnote = provider.credentialFootnote {
                        Text(footnote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if engine == nil {
                    Text("\(provider.displayName) sync is coming soon.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if isValidating {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking with \(provider.displayName)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button(isUpdate ? "Save" : "Add Account") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
            .padding()
        }
        .frame(width: 440)
        .onAppear {
            if let existingAccount {
                serverURLText = existingAccount.serverURL?.absoluteString ?? ""
                username = existingAccount.username ?? ""
                focusedField = .secret
            } else {
                focusedField = provider.asksForServerURL ? .server : .username
            }
        }
    }

    private func submit() {
        if let existingAccount {
            submitUpdate(for: existingAccount)
        } else {
            submitAdd()
        }
    }

    /// Same validate-then-keep contract as adding: the new secret goes into
    /// the Keychain first (engines read secrets from there), `authenticate`
    /// proves it, and on failure the previous credential comes back so a
    /// typo can't break a working account.
    private func submitUpdate(for account: Account) {
        guard engine != nil else { return }
        isValidating = true
        errorMessage = nil
        let credential = AccountCredential(password: secret)
        Task {
            do {
                try await accountsStore.updateCredential(for: account, credential: credential)
                isValidating = false
                dismiss()
                // A user-initiated sync re-arms a paused queue and replaces
                // any "Sign in again" status with a live result.
                await feedStore.syncAccountNow(account.id)
            } catch {
                isValidating = false
                errorMessage = Self.validationMessage(for: error, provider: provider)
            }
        }
    }

    /// Validate-then-keep: the account and its credential only persist once
    /// `authenticate` succeeds, so a typo never leaves a broken account
    /// behind. The credential is written before the call because engines
    /// read secrets from the Keychain, and deleted again on failure.
    private func submitAdd() {
        guard engine != nil else { return }
        isValidating = true
        errorMessage = nil
        let serverURL = provider.fixedServerURL ?? normalizedServerURL
        let cleanUsername = username.trimmingCharacters(in: .whitespaces)
        let host = serverURL?.host
        let label = "\(provider.displayName) (\(provider.asksForServerURL ? (host ?? cleanUsername) : cleanUsername))"
        let draft = Account(
            kind: provider.kind,
            label: label,
            serverURL: serverURL,
            username: cleanUsername
        )
        let credential = AccountCredential(password: secret)
        Task {
            do {
                let added = try await accountsStore.addAuthenticatedAccount(draft, credential: credential)
                isValidating = false
                dismiss()
                // Kick the initial sync (subscriptions + recent entries)
                // right away rather than waiting for the next refresh cycle.
                await feedStore.syncAccountNow(added.id)
            } catch {
                isValidating = false
                errorMessage = Self.validationMessage(for: error, provider: provider)
            }
        }
    }

    /// Specific inline messages: a rejected password reads differently from
    /// an unreachable server or a non-Reader endpoint, because the fixes
    /// differ (retype vs. check the address).
    static func validationMessage(for error: Error, provider: AccountProvider) -> String {
        AccountProvider.validationMessage(for: error, provider: provider)
    }

}

// MARK: - Account detail

/// Rename, sync now, and remove (PRD §5.1). Looked up live from the store by
/// id so status and last-sync reflect a sync pass finishing while the sheet
/// is open. The local account gets the info subset: no sync, no removal.
private struct AccountDetailSheet: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var accountsStore: AccountsStore
    @Environment(\.dismiss) private var dismiss
    let accountID: UUID

    @State private var label = ""
    @State private var showRemoveConfirmation = false
    @State private var showCredentialUpdate = false

    private var account: Account? {
        accountsStore.account(for: accountID)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(account?.isLocal == true ? "Local Account" : "Account")
                    .font(.title3.bold())
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            if let account {
                Form {
                    Section {
                        if account.isLocal {
                            LabeledContent("Name") {
                                Text(account.label)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            TextField("Name", text: $label)
                        }
                        LabeledContent("Feeds") {
                            Text("\(feedStore.feedCount(forAccount: account.id))")
                                .foregroundStyle(.secondary)
                        }
                        if let username = account.username {
                            LabeledContent("User") {
                                Text(username)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let serverURL = account.serverURL {
                            LabeledContent("Server") {
                                Text(serverURL.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .truncationMode(.middle)
                            }
                        }
                    }

                    if !account.isLocal {
                        Section {
                            LabeledContent("Last Sync") {
                                if let last = account.lastSyncedAt {
                                    Text(last, style: .relative)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Never")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let error = account.lastSyncError {
                                LabeledContent("Status") {
                                    Text(error)
                                        .foregroundStyle(.red)
                                }
                            }
                            Button("Sync Now") {
                                Task { await feedStore.syncAccountNow(account.id) }
                            }
                            .disabled(accountsStore.status(for: account.id) == .syncing)
                            // Password changed on the service, or the account
                            // is stuck on "Sign in again" — re-enter the
                            // secret without removing and re-adding.
                            if AccountProvider.matching(account) != nil {
                                Button("Update Credentials…") {
                                    showCredentialUpdate = true
                                }
                            }
                            if let link = AccountProvider.matching(account)?.accessManagementLink {
                                Link(link.label, destination: link.url)
                            }
                        }

                        Section {
                            Button(role: .destructive) {
                                showRemoveConfirmation = true
                            } label: {
                                HStack {
                                    Image(systemName: "trash")
                                    Text("Remove Account")
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }

            Divider()

            HStack {
                Spacer()
                if account?.isLocal == true {
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Cancel") { dismiss() }
                    Button("Save") {
                        accountsStore.renameAccount(id: accountID, label: label)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding()
        }
        .frame(width: 420, height: account?.isLocal == true ? 320 : 480)
        .onAppear { label = account?.label ?? "" }
        .sheet(isPresented: $showCredentialUpdate) {
            if let account, let provider = AccountProvider.matching(account) {
                AccountCredentialFormSheet(provider: provider, existingAccount: account)
            }
        }
        .confirmationDialog("Remove Account?", isPresented: $showRemoveConfirmation, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                feedStore.removeAccount(id: accountID)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing this account deletes its feeds and their locally stored articles from this Mac. Nothing changes on the service itself; your subscriptions there stay intact.")
        }
    }
}
