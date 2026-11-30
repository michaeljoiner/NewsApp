# Security Policy

## Supported versions

Security fixes go into the latest release on the Mac App Store and the `main` branch. Older versions don't get backports.

## Reporting a vulnerability

Please don't open a public issue for security problems.

Report them privately through GitHub: open the repository's **Security** tab and choose **Report a vulnerability**. That sends a private advisory to the maintainer.

Include what you can of:

- the version (Settings > About) or commit you tested
- steps to reproduce, or a proof of concept
- what an attacker could do with it

You should hear back within a week. If the report is confirmed, the fix ships in the next release and you'll be credited in the advisory unless you'd rather not be.

## Scope

Things that matter most here:

- the reader view and web preview (HTML from feeds is untrusted input)
- feed, OPML and sync-service parsing
- storage of sync-service credentials (Keychain)
- the share extension and widgets, which read the shared app group container

Bugs in third-party feeds or services the app talks to (GDELT, Polymarket, Reddit, YouTube, Feedbin, NewsBlur, radio streams) should go to those projects.
