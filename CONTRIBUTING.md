# Contributing

Thanks for wanting to help. Bug reports, badly extracted articles, and pull requests are all useful.

## Reporting bugs

Open an issue with the bug template. For reader problems, the single most useful thing is the public URL of an article that extracts badly, plus a sentence on what's wrong (missing text, leftover junk, broken images). Please strip anything personal from screenshots and logs before posting them, including private feed URLs and account names.

Security problems go through private reporting instead. See [SECURITY.md](SECURITY.md).

## Getting set up

You need macOS 14 or later, Xcode 26 or later, and XcodeGen (`brew install xcodegen`).

```bash
git clone https://github.com/michaeljoiner/NewsApp.git
cd NewsApp
swift build
swift test
```

`swift build` and `swift test` are the fast loop and cover nearly all of the code. To run the real app with its widgets and Share extension, use `./scripts/make_app_bundle.sh debug` and `open build/NewsApp.app`, or `xcodegen generate` and open `NewsAppMac.xcodeproj`.

If you sign builds with your own Apple Developer team, put your team ID and bundle ID in `Config/Signing.local.xcconfig` (copy the `.example` file next to it). That file is git-ignored. Don't commit team IDs, bundle IDs, provisioning profiles or certificates.

## Making a change

1. Open an issue first for anything larger than a bug fix, so we can agree on the approach before you put time in.
2. Branch from `main` and keep each pull request to one change.
3. Add or update tests. Parsing and extraction fixes should come with a test that uses the problem HTML or feed as a fixture (trimmed to the part that matters). Tests must not hit the network unless they are opt-in through an environment variable, like the existing live-scrape test.
4. Run `swift build` and `swift test` before you push. CI runs the same, plus an unsigned build of the full app.
5. For UI changes, check light and dark mode and at least one tinted color mood, and attach before/after screenshots to the pull request.

## Code style

- Follow the patterns in the surrounding code. The project uses Swift 6 strict concurrency, so keep UI state on the main actor and mark cross-actor types `Sendable`.
- SwiftUI views stay thin. Parsing, networking and persistence belong in `Services/` and `Stores/`.
- Avoid new third-party dependencies. If you think one is worth it, raise it in an issue first.
- Comments explain why, not what. A short note on a non-obvious workaround (a publisher's odd markup, a WebKit quirk) saves the next person an afternoon.

## Code of conduct

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## License

Contributions are released under the project's [MIT License](LICENSE).
