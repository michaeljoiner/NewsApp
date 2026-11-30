import AppKit
import UniformTypeIdentifiers

/// Queue only: feed discovery and library writes run in the containing app.
@MainActor
final class ShareViewController: NSViewController {
    private var sharedURL: URL?
    private var sharedTitle: String?
    private let status = NSTextField(wrappingLabelWithString: "Loading shared link…")
    private lazy var save = NSButton(title: "Save Article", target: self, action: #selector(saveLink))
    private lazy var subscribe = NSButton(title: "Subscribe", target: self, action: #selector(subscribeFeed))

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        let heading = NSTextField(labelWithString: "News App")
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        let guidance = NSTextField(wrappingLabelWithString: "Saved articles appear in Bookmarks after you open News App.")
        guidance.textColor = .secondaryLabelColor
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelShare))
        let buttons = NSStackView(views: [save, subscribe, cancel])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [heading, status, guidance, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        save.isEnabled = false
        subscribe.isEnabled = false
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        sharedTitle = items.first?.attributedContentText?.string
        guard let provider = items.flatMap({ $0.attachments ?? [] }).first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
        }) else { status.stringValue = "No web link was shared."; return }
        provider.loadItem(forTypeIdentifier: UTType.url.identifier) { [weak self] item, _ in
            let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                      url.host?.isEmpty == false else {
                    status.stringValue = "Only web links can be shared."
                    return
                }
                sharedURL = url
                status.stringValue = url.absoluteString
                save.isEnabled = true
                subscribe.isEnabled = true
            }
        }
    }

    @objc private func saveLink() { enqueue(.save) }
    @objc private func subscribeFeed() { enqueue(.subscribe) }
    @objc private func cancelShare() {
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    private func enqueue(_ kind: PendingShareAction.Kind) {
        guard let sharedURL, let container = AppGroupStorage.containerURL else {
            status.stringValue = "Shared storage is unavailable. Open News App and try again."
            return
        }
        do {
            try ShareActionQueue(container: container).enqueue(
                PendingShareAction(kind: kind, url: sharedURL, title: sharedTitle, queuedAt: Date())
            )
            save.isEnabled = false
            subscribe.isEnabled = false
            extensionContext?.completeRequest(returningItems: nil)
        } catch { status.stringValue = "Couldn’t queue this link. Please try again." }
    }
}
