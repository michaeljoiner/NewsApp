import SwiftUI
import AppKit

struct ListIconView: View {
    @Environment(\.sidebarIconScale) private var iconScale
    let name: String
    let iconSystemName: String?
    let iconURL: URL?

    var body: some View {
        if let iconURL = iconURL {
            AdaptiveIconImage(url: iconURL, cornerRadius: nil, fills: true) {
                IconAvatar(text: String(name.prefix(1)))
            }
        } else if let iconSystemName = iconSystemName, !iconSystemName.isEmpty {
            Image(systemName: iconSystemName)
                .font(.system(size: 17 * iconScale, weight: .regular))
                .foregroundStyle(Color.secondary)
                .frame(width: 28 * iconScale, height: 28 * iconScale)
        } else {
            IconAvatar(text: String(name.prefix(1)))
        }
    }
}
