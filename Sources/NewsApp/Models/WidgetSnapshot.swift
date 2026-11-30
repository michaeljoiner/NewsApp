import Foundation

struct WidgetSnapshot: Codable {
    struct Headline: Codable, Identifiable {
        var id: UUID
        var title: String
        var feedName: String?
    }

    var generatedAt: Date
    var unreadCount: Int
    var headlines: [Headline]
    var continueReading: Headline?

    static func load() -> WidgetSnapshot? {
        guard !AppGroupStorage.identifier.isEmpty,
              let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppGroupStorage.identifier
        ) else { return nil }
        let url = container.appendingPathComponent("widget_snapshot.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    static let empty = WidgetSnapshot(
        generatedAt: Date(), unreadCount: 0, headlines: [], continueReading: nil
    )

    static let placeholder = WidgetSnapshot(
        generatedAt: Date(),
        unreadCount: 12,
        headlines: [
            Headline(id: UUID(), title: "Markets steady as earnings season opens", feedName: "The Wire"),
            Headline(id: UUID(), title: "City council approves new transit plan", feedName: "Local Desk"),
            Headline(id: UUID(), title: "Review: the year's most useful gadget", feedName: "Tech Review"),
            Headline(id: UUID(), title: "Storm system moves east over the weekend", feedName: "Weather Watch"),
            Headline(id: UUID(), title: "The quiet comeback of the neighborhood bakery", feedName: "Food & Culture"),
            Headline(id: UUID(), title: "What the new privacy rules mean for you", feedName: "Explainers"),
        ],
        continueReading: Headline(id: UUID(), title: "The long road back: a season in review", feedName: "Sports Desk")
    )
}

