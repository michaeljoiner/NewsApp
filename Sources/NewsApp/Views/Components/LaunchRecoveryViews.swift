import SwiftUI

struct PersistenceFailureBanner: View {
    @EnvironmentObject private var store: FeedStore
    @State private var retrying = false

    var body: some View {
        if let message = store.persistenceError {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(message).font(.callout)
                Spacer(minLength: 0)
                Button("Retry") {
                    retrying = true
                    Task { await store.flushPendingPersistenceAsync(); retrying = false }
                }
                .disabled(retrying)
            }
            .padding()
            .background(.regularMaterial)
            .accessibilityElement(children: .contain)
        }
    }
}

/// Settings section for links sent from another app's Share menu that are
/// still waiting to be added or need a retry. Shown only when non-empty.
struct ShareInboxSection: View {
    @EnvironmentObject private var store: FeedStore
    @EnvironmentObject private var inbox: ShareInboxStore
    @State private var discarding: ShareInboxStore.Item?

    var body: some View {
        Section {
            ForEach(inbox.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title).font(.headline)
                    if let action = item.action {
                        Text(action.url.absoluteString).font(.caption).textSelection(.enabled)
                    }
                    if let failure = item.failure {
                        Text(failure).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Retry") { Task { await inbox.process(store: store, retry: item) } }
                        Button("Discard", role: .destructive) { discarding = item }
                    }
                    .disabled(inbox.isProcessing)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Shared Links")
        } footer: {
            Text("Links sent from another app's Share menu. Added articles move to Bookmarks; subscriptions appear in the sidebar.")
        }
        .confirmationDialog("Discard this pending link?", isPresented: Binding(
            get: { discarding != nil }, set: { if !$0 { discarding = nil } }
        ), titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                if let discarding { inbox.discard(discarding) }
                discarding = nil
            }
        }
    }
}

struct AccountPersistenceErrorPresenter: ViewModifier {
    @ObservedObject var accounts: AccountsStore
    func body(content: Content) -> some View {
        content.alert("Account Change Not Saved", isPresented: Binding(
            get: { accounts.persistenceError != nil },
            set: { if !$0 { accounts.persistenceError = nil } }
        )) { Button("OK") { accounts.persistenceError = nil } } message: {
            Text(accounts.persistenceError ?? "")
        }
    }
}
