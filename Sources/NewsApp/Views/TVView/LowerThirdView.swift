import SwiftUI
import CoreImage.CIFilterBuiltins

/// Broadcast-style two-deck lower third: a compact kicker bar (source +
/// category + age) riding on top of a larger headline deck. Follows
/// title-safe guidelines for streaming compatibility. Shows the headline,
/// then transitions to the first paragraph.
struct LowerThirdView: View {
    let article: Article
    let source: String
    let category: String?
    let faviconURL: URL?
    let accentColor: Color
    let isVisible: Bool
    /// Height reserved below the lower third for the persistent ticker and
    /// progress strip, which live in TVView and never animate out.
    var bottomInset: CGFloat = 0
    var onOpenReader: () -> Void = {}

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var feedStore: FeedStore

    // Animation states
    @State private var showBar = false
    @State private var showSource = false
    @State private var showHeadline = false
    @State private var faviconImage: NSImage?
    /// Fallback ticker text pulled from the content store when the article has
    /// no summary — story bodies no longer live on the model.
    @State private var storedBodyText: String?

    // Content transition state
    @State private var showingParagraph = false
    @State private var currentParagraphIndex = 0
    @State private var transitionWorkItem: DispatchWorkItem?

    // Title-safe margins (5% of screen)
    private let titleSafeMargin: CGFloat = 0.05

    // Timing
    private let headlineDisplayDuration: Double = 7.0  // Seconds before switching to paragraph
    private let paragraphDisplayDuration: Double = 8.0  // Seconds per paragraph part

    var body: some View {
        GeometryReader { geometry in
            let safeHorizontal = geometry.size.width * titleSafeMargin
            let safeBottom = geometry.size.height * titleSafeMargin

            VStack(spacing: 0) {
                Spacer()

                // Lower third container
                HStack(alignment: .bottom, spacing: 16) {
                    // Left side: two-deck lower third graphics
                    Button(action: onOpenReader) {
                        VStack(alignment: .leading, spacing: 0) {
                            // Deck 1: kicker bar wipes in from the left
                            kickerBar
                                .opacity(showSource ? 1 : 0)
                                .offset(x: showSource ? 0 : -56)

                            // Deck 2: headline/paragraph deck
                            contentArea
                                .opacity(showHeadline ? 1 : 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open article")
                    .frame(maxWidth: geometry.size.width * 0.65, alignment: .leading)

                    Spacer(minLength: 16)

                    // Right side: Integrated QR + Clock & Weather widget
                    TVInfoWidget(
                        articleURL: settings.tvShowQRCode ? article.link : nil
                    )
                    .opacity(showBar ? 1 : 0)
                }
                .padding(.horizontal, safeHorizontal)
                .offset(y: showBar ? 0 : 80)
                .opacity(showBar ? 1 : 0)

                Spacer()
                    .frame(height: safeBottom + bottomInset)
            }
        }
        .onChange(of: isVisible) { _, visible in
            if visible {
                animateIn()
            } else {
                animateOut()
            }
        }
        .onChange(of: article.id) { _, _ in
            // Reset state when article changes
            resetState()
        }
        .onAppear {
            if isVisible {
                animateIn()
            }
        }
        .onDisappear {
            transitionWorkItem?.cancel()
            transitionWorkItem = nil
        }
        .task(id: faviconURL) {
            // Clear first so the previous source's icon never lingers.
            faviconImage = nil
            await loadFavicon()
        }
        .task(id: article.id) {
            storedBodyText = nil
            // Only needed when there's no summary to run in the ticker.
            guard (article.summary ?? "").isEmpty, article.hasContentText else { return }
            let text = await feedStore.articleContent(for: article.id)?.contentText
            guard !Task.isCancelled else { return }
            storedBodyText = text
        }
    }

    // MARK: - Kicker Bar (Deck 1)

    /// Compact strip riding on top of the headline deck: accent-colored
    /// source block, then category and story age on dark segments. Hugs its
    /// content instead of stretching, per broadcast convention.
    private var kickerBar: some View {
        HStack(spacing: 0) {
            // Source block on the accent color
            HStack(spacing: 8) {
                if let favicon = faviconImage {
                    Image(nsImage: favicon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 18, height: 18)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                Text(source.uppercased())
                    .font(.system(size: 15, weight: .heavy))
                    .tracking(1.4)
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(accentColor)

            // Category segment
            if let category, !category.isEmpty, category.lowercased() != source.lowercased() {
                Text(category.uppercased())
                    .font(.system(size: 12, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(Color.black.opacity(0.72))
            }

            // Story age segment
            if let time = timeAgo {
                Text(time)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(Color.black.opacity(0.5))
            }
        }
        .clipShape(UnevenRoundedRectangle(
            topLeadingRadius: 6,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 6
        ))
    }

    // MARK: - Content Area (Deck 2: Headline or Paragraphs)

    private var contentArea: some View {
        ZStack {
            // Headline view
            headlineView
                .opacity(showingParagraph ? 0 : 1)
                .offset(y: showingParagraph ? -20 : 0)

            // Paragraph views - cycle through parts
            ForEach(Array(paragraphParts.enumerated()), id: \.offset) { index, part in
                paragraphView(part)
                    .opacity(showingParagraph && currentParagraphIndex == index ? 1 : 0)
                    .offset(y: showingParagraph && currentParagraphIndex == index ? 0 : 20)
            }
        }
        .animation(.easeInOut(duration: 0.5), value: showingParagraph)
        .animation(.easeInOut(duration: 0.5), value: currentParagraphIndex)
        // Wipe: text rises into the deck while the bar itself stays put, so
        // a story change reads as a graphics wipe rather than a crossfade.
        .offset(y: showHeadline ? 0 : 44)
        .clipped()
        .background(Color.black.opacity(0.78))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(accentColor)
                .frame(width: 4)
        }
        .clipShape(UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 8,
            bottomTrailingRadius: 8,
            topTrailingRadius: 8
        ))
    }

    private var headlineView: some View {
        Text(article.title)
            .font(.system(size: 36, weight: .bold, design: .default))
            .foregroundStyle(.white)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .lineSpacing(6)
            .shadow(color: .black.opacity(0.8), radius: 4, x: 0, y: 2)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func paragraphView(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 28, weight: .medium, design: .default))
            .foregroundStyle(.white)
            .lineLimit(4)
            .multilineTextAlignment(.leading)
            .lineSpacing(6)
            .shadow(color: .black.opacity(0.7), radius: 3, x: 0, y: 2)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Split content into displayable paragraph parts (max ~200 chars each for readability)
    private var paragraphParts: [String] {
        let text = article.summary ?? storedBodyText ?? ""
        let cleaned = cleanText(text)

        guard !cleaned.isEmpty else { return [] }

        // Collect all sentences first
        var sentences: [String] = []
        var currentSentence = ""

        for char in cleaned {
            currentSentence.append(char)
            if char == "." || char == "!" || char == "?" {
                let trimmed = currentSentence.trimmingCharacters(in: .whitespaces)
                if trimmed.count > 20 {
                    sentences.append(trimmed)
                }
                currentSentence = ""

                // Limit total sentences
                if sentences.count >= 8 {
                    break
                }
            }
        }

        guard !sentences.isEmpty else { return [] }

        // Group sentences into parts (~200 chars each for TV readability)
        var parts: [String] = []
        var currentPart = ""

        for sentence in sentences {
            if currentPart.isEmpty {
                currentPart = sentence
            } else if currentPart.count + sentence.count < 220 {
                currentPart += " " + sentence
            } else {
                parts.append(currentPart)
                currentPart = sentence

                // Max 3 parts
                if parts.count >= 2 {
                    break
                }
            }
        }

        // Add final part
        if !currentPart.isEmpty && parts.count < 3 {
            parts.append(currentPart)
        }

        return parts
    }


    // MARK: - Helpers

    private static let timeAgoFormatter: RelativeDateTimeFormatter = {
        let formatter = StoryRelativeDateFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private var timeAgo: String? {
        guard let date = article.publishedAt else { return nil }
        return Self.timeAgoFormatter.localizedString(for: date, relativeTo: Date())
    }

    private func cleanText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&hellip;", with: "...")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func loadFavicon() async {
        guard let url = faviconURL else { return }
        if let image = await ImagePrefetcher.shared.loadImage(for: url), !Task.isCancelled {
            faviconImage = image
        }
    }

    // MARK: - Animations

    private func animateIn() {
        // Cancel any pending transitions
        transitionWorkItem?.cancel()
        transitionWorkItem = nil

        // Reset states
        showBar = false
        showSource = false
        showHeadline = false
        showingParagraph = false
        currentParagraphIndex = 0

        withAnimation(.easeOut(duration: 0.35)) {
            showBar = true
        }

        withAnimation(.easeOut(duration: 0.3).delay(0.1)) {
            showSource = true
        }

        withAnimation(.easeOut(duration: 0.35).delay(0.2)) {
            showHeadline = true
        }

        // Transition to paragraph after headline display time
        if !paragraphParts.isEmpty {
            scheduleTransitionToParagraph()
        }
    }

    private func animateOut() {
        // Cancel any pending transitions
        transitionWorkItem?.cancel()
        transitionWorkItem = nil

        withAnimation(.easeIn(duration: 0.15)) {
            showHeadline = false
        }

        withAnimation(.easeIn(duration: 0.15).delay(0.05)) {
            showSource = false
        }

        withAnimation(.easeIn(duration: 0.2).delay(0.1)) {
            showBar = false
        }
    }

    private func scheduleTransitionToParagraph() {
        let workItem = DispatchWorkItem { [self] in
            guard isVisible else { return }

            withAnimation(.easeInOut(duration: 0.5)) {
                showingParagraph = true
                currentParagraphIndex = 0
            }

            // Schedule cycling through additional paragraph parts
            if paragraphParts.count > 1 {
                scheduleNextParagraphPart()
            }
        }

        transitionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + headlineDisplayDuration, execute: workItem)
    }

    private func scheduleNextParagraphPart() {
        let workItem = DispatchWorkItem { [self] in
            guard isVisible && showingParagraph else { return }

            let nextIndex = currentParagraphIndex + 1
            if nextIndex < paragraphParts.count {
                withAnimation(.easeInOut(duration: 0.5)) {
                    currentParagraphIndex = nextIndex
                }

                // Schedule next part if there are more
                if nextIndex + 1 < paragraphParts.count {
                    scheduleNextParagraphPart()
                }
            }
        }

        transitionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + paragraphDisplayDuration, execute: workItem)
    }

    private func resetState() {
        // Cancel any pending transitions
        transitionWorkItem?.cancel()
        transitionWorkItem = nil

        showingParagraph = false
        currentParagraphIndex = 0
    }
}

// MARK: - Headline Ticker

/// One crawl entry: the headline plus the story's first sentence, tied back
/// to its article so a click can open the reader.
struct TVTickerItem: Identifiable, Equatable {
    let id: UUID
    let title: String
    let detail: String?
}

/// Cable-style bottom ticker: a fixed lead-in chip on the left and a
/// seamlessly looping marquee of other headlines. The marquee is a
/// TimelineView leaf that only moves an offset transform each frame — the
/// text run itself is laid out once and duplicated, so nothing re-layouts
/// per tick and the paused flag stops all work while the reader is open.
/// Entries are clickable; the crawl holds still under the pointer so a
/// moving headline can actually be hit.
struct TVTickerView: View {
    let items: [TVTickerItem]
    let isPaused: Bool
    var onSelect: (UUID) -> Void = { _ in }

    static let barHeight: CGFloat = 52

    /// Marquee clock, mirroring TVViewModel's pause-aware anchor: elapsed =
    /// elapsedBeforePause + (now - anchor) while running.
    @State private var anchor = Date()
    @State private var elapsedBeforePause: TimeInterval = 0
    @State private var runWidth: CGFloat = 0
    @State private var isHovering = false

    /// Scroll speed in points per second. Broadcast tickers read at roughly
    /// this pace; faster starts to feel like a stock crawl.
    private let speed: CGFloat = 55

    private var effectivelyPaused: Bool { isPaused || isHovering }

    var body: some View {
        HStack(spacing: 0) {
            leadInChip
            marquee
        }
        .frame(height: Self.barHeight)
        .background(Color.black.opacity(0.88))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)
        }
        .onChange(of: effectivelyPaused) { _, paused in
            if paused {
                elapsedBeforePause += Date().timeIntervalSince(anchor)
            } else {
                anchor = Date()
            }
        }
    }

    /// Broadcast-red, deliberately constant: the lead-in chip is channel
    /// identity, not story identity, so it must not follow the lower third's
    /// per-story accent.
    static let chipColor = Color(red: 0.72, green: 0.11, blue: 0.14)

    private var leadInChip: some View {
        Text("LATEST")
            .font(.system(size: 15, weight: .heavy))
            .tracking(2)
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
            .background(Self.chipColor)
    }

    private var marquee: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: effectivelyPaused || runWidth <= 0)) { timeline in
                let elapsed = elapsedBeforePause
                    + (effectivelyPaused ? 0 : timeline.date.timeIntervalSince(anchor))
                let phase = runWidth > 0
                    ? CGFloat(elapsed * Double(speed)).truncatingRemainder(dividingBy: runWidth)
                    : 0
                // Enough copies to cover the visible width past one full
                // run's offset, so the loop never shows a gap.
                let copies = runWidth > 0
                    ? max(2, Int(ceil(geo.size.width / runWidth)) + 1)
                    : 1

                HStack(spacing: 0) {
                    ForEach(0..<copies, id: \.self) { index in
                        if index == 0 {
                            headlineRun
                                .background(
                                    GeometryReader { proxy in
                                        Color.clear
                                            .onAppear { runWidth = proxy.size.width }
                                            .onChange(of: proxy.size.width) { _, width in
                                                runWidth = width
                                            }
                                    }
                                )
                        } else {
                            headlineRun
                        }
                    }
                }
                .frame(height: Self.barHeight)
                .offset(x: -phase)
            }
        }
        .clipped()
        .onHover { isHovering = $0 }
    }

    /// One full pass of the crawl. Duplicated side by side for the loop.
    private var headlineRun: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                Button {
                    onSelect(item.id)
                } label: {
                    HStack(spacing: 10) {
                        Text(item.title.uppercased())
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))

                        // The first sentence rides behind the headline in
                        // sentence case so the two read as separate registers.
                        if let detail = item.detail {
                            Text(detail)
                                .font(.system(size: 18, weight: .regular))
                                .foregroundStyle(.white.opacity(0.62))
                        }
                    }
                    .lineLimit(1)
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open article")

                // Neutral separators: like the chip, the crawl chrome stays
                // constant instead of following the story accent.
                Image(systemName: "diamond.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.white.opacity(0.38))
                    .padding(.horizontal, 20)
            }
        }
        .padding(.leading, 16)
        .fixedSize()
    }
}

// MARK: - Rundown Progress Strip

/// Segment-per-story progress, one thin strip above the ticker. Samples the
/// playback clock inside a TimelineView so the current segment fills
/// smoothly while playing and holds still when paused; tapping a segment
/// jumps to that story.
struct TVRundownProgressStrip: View {
    let playback: TVViewModel
    let totalStories: Int
    let currentIndex: Int
    var onSelectStory: (Int) -> Void = { _ in }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !playback.isPlaying)) { timeline in
            let progress = playback.progress(at: timeline.date)
            HStack(spacing: 3) {
                ForEach(0..<min(totalStories, 25), id: \.self) { index in
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.white.opacity(0.2))

                            if index < currentIndex {
                                // Completed
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(Color.white.opacity(0.7))
                            } else if index == currentIndex {
                                // Current - animated progress
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(Color.white)
                                    .frame(width: geo.size.width * progress)
                            }
                        }
                    }
                    .frame(height: 3)
                    .contentShape(Rectangle())
                    .onTapGesture { onSelectStory(index) }
                }
            }
        }
        .frame(height: 3)
    }
}

// MARK: - Integrated Info Widget (QR + Clock + Weather)

struct TVInfoWidget: View {
    let articleURL: URL?

    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var weather = SharedWeatherService.shared
    @State private var cityIndex = 0
    @State private var cityTimer: Timer?
    @State private var cachedQRImage: NSImage?
    @State private var cachedQRURL: URL?

    /// CIContext is expensive (GPU setup); one serves every QR render.
    private static let qrCIContext = CIContext()

    // Major global cities for cycling when no weather configured
    private let globalCities: [(name: String, timezone: String)] = [
        ("New York", "America/New_York"),
        ("London", "Europe/London"),
        ("Tokyo", "Asia/Tokyo"),
        ("Sydney", "Australia/Sydney"),
        ("Paris", "Europe/Paris"),
        ("Dubai", "Asia/Dubai"),
        ("Hong Kong", "Asia/Hong_Kong"),
        ("Los Angeles", "America/Los_Angeles"),
    ]

    private var hasConfiguredWeather: Bool {
        settings.weatherEnabled && settings.hasWeatherLocation
    }

    var body: some View {
        VStack(alignment: .center, spacing: 10) {
            // QR Code (if URL provided)
            if articleURL != nil, let qrImage = cachedQRImage {
                VStack(spacing: 5) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 90, height: 90)
                        .padding(5)
                        .background(Color.white)
                        .cornerRadius(8)

                    Text("SCAN TO READ")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }

            // Divider if QR shown
            if articleURL != nil {
                Rectangle()
                    .fill(Color.white.opacity(0.2))
                    .frame(height: 1)
            }

            // Time display - broadcast clock: big h:mm with AM/PM and zone.
            // Updates on the minute only; the QR code and weather around it
            // don't re-render.
            TimelineView(.everyMinute) { context in
                clock(at: context.date)
            }

            // Weather or City - bigger for TV
            HStack(spacing: 6) {
                if hasConfiguredWeather, let data = weather.current {
                    Image(systemName: data.icon)
                        .font(.system(size: 16))
                        .foregroundStyle(data.iconColor)

                    Text("\(data.temperature)\(data.units.temperatureSymbol)")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)

                    Text(displayCity)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                } else {
                    Image(systemName: "globe")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.6))

                    Text(currentCityName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 190)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.2), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.4), radius: 12, x: 0, y: 6)
        .task(id: "\(settings.weatherEnabled)|\(settings.weatherDisplayName)|\(settings.weatherLatitude)|\(settings.weatherLongitude)|\(settings.weatherUnits)") {
            WeatherPlaceResolver.resolveIfNeeded(settings: settings)
            if hasConfiguredWeather { configureWeather() }
        }
        .onAppear {
            updateQRCodeIfNeeded()
            startTimers()
            if hasConfiguredWeather {
                configureWeather()
            }
        }
        .onChange(of: articleURL) { _, _ in
            updateQRCodeIfNeeded()
        }
        .onDisappear {
            cityTimer?.invalidate()
            cityTimer = nil
        }
    }

    // MARK: - QR Code Generation

    /// The body re-renders with the clock; the QR only changes with the story.
    private func updateQRCodeIfNeeded() {
        guard cachedQRURL != articleURL || (articleURL != nil && cachedQRImage == nil) else { return }
        cachedQRURL = articleURL
        cachedQRImage = articleURL.flatMap { generateQRCode(from: $0.absoluteString) }
    }

    private func generateQRCode(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()

        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }

        // Scale up for crisp rendering
        let scale = 6.0
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let cgImage = Self.qrCIContext.createCGImage(scaledImage, from: scaledImage.extent) else { return nil }

        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: - Time Formatting

    private func clock(at date: Date) -> some View {
        HStack(spacing: 6) {
            Text(format(date, TVClockFormat.timePattern))
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .monospacedDigit()

            VStack(alignment: .leading, spacing: 1) {
                Text(format(date, TVClockFormat.meridiemPattern))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                Text(format(date, TVClockFormat.zonePattern))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    /// One reused formatter (main thread only); the time zone follows the
    /// cycling world city when no weather location is configured.
    private static let clockFormatter = DateFormatter()

    private func format(_ date: Date, _ pattern: String) -> String {
        let formatter = Self.clockFormatter
        formatter.dateFormat = pattern
        formatter.timeZone = hasConfiguredWeather
            ? .current
            : TimeZone(identifier: globalCities[cityIndex].timezone)
        return formatter.string(from: date)
    }

    private var displayCity: String {
        let full = settings.weatherDisplayName
        if let comma = full.firstIndex(of: ",") {
            return String(full[..<comma])
        }
        return full.isEmpty ? "Local" : full
    }

    private var currentCityName: String {
        globalCities[cityIndex].name
    }

    private func startTimers() {
        // Invalidate any existing timer first
        cityTimer?.invalidate()

        // Cycle cities every 10 seconds if no weather configured
        if !hasConfiguredWeather {
            cityTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { _ in
                Task { @MainActor in
                    withAnimation(.easeInOut(duration: 0.3)) {
                        cityIndex = (cityIndex + 1) % globalCities.count
                    }
                }
            }
        }
    }

    private func configureWeather() {
        weather.configure(
            city: displayCity,
            lat: settings.weatherLatitude,
            lon: settings.weatherLongitude,
            units: settings.weatherUnits
        )
        weather.fetchIfNeeded()
    }
}

/// Date format patterns for the side-panel clock. No seconds on purpose.
enum TVClockFormat {
    static let timePattern = "h:mm"
    static let meridiemPattern = "a"
    static let zonePattern = "zzz"
}

// MARK: - Preview

#Preview {
    ZStack {
        LinearGradient(
            colors: [.blue, .purple],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        LowerThirdView(
            article: Article(
                feedID: UUID(),
                externalID: "test",
                title: "Major Economic Summit Concludes with Historic Climate Agreement",
                summary: "World leaders reach unprecedented consensus on carbon reduction targets. The agreement promises to cut emissions by 50% before 2030, marking a significant milestone in global climate policy.",
                publishedAt: Date().addingTimeInterval(-180),
                isRead: false
            ),
            source: "BBC News",
            category: "World",
            faviconURL: nil,
            accentColor: .red,
            isVisible: true,
            bottomInset: TVTickerView.barHeight,
            onOpenReader: {}
        )
    }
    .frame(width: 1200, height: 700)
    .environmentObject(SettingsStore())
}
