import SwiftUI

struct IconAvatar: View {
    @Environment(\.sidebarIconScale) private var iconScale
    let text: String

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 28 * iconScale, height: 28 * iconScale)
            Text(text.uppercased())
                .font(.system(size: 12 * iconScale, weight: .bold))
                .foregroundStyle(.white)
        }
    }

    private var gradientColors: [Color] {
        let colors: [Color] = [.blue, .teal, .orange, .pink, .mint, .indigo]
        let index = abs(text.hashValue) % colors.count
        let second = (index + 2) % colors.count
        return [colors[index], colors[second]]
    }
}
