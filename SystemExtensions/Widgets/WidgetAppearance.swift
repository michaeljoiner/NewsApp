import SwiftUI

/// The app's newsprint identity, reduced to what widgets need.
enum WidgetInk {
    static let oxblood = Color(red: 0.478, green: 0.180, blue: 0.141)
    static let oxbloodDark = Color(red: 0.816, green: 0.541, blue: 0.467)

    static var accent: Color { oxblood }
}

struct WidgetPaper: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        (scheme == .dark
            ? Color(red: 0.071, green: 0.071, blue: 0.067)
            : Color(red: 0.980, green: 0.973, blue: 0.953))
    }
}

/// Mono-caps metadata line, the app's one label idiom.
struct WidgetMetaCaps: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 9, design: .monospaced).weight(.medium))
            .kerning(0.8)
            .textCase(.uppercase)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}
