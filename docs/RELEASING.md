# Preview Releases

Preview releases are GitHub prereleases named `vN.N.N-preview.N`. They are unsigned build artifacts for inspection and testing, not supported installers or a promise that any release has already been published. Check the repository's GitHub Releases page for actual availability.

## Workflow

The release workflow packages artifacts for pull requests that touch release inputs and for manual runs. A manual run defaults to packaging only. To publish, create a tag matching `vN.N.N-preview.N` on the reviewed commit of the default branch, then dispatch the workflow from that existing tag with `publish=true`. The same run builds and verifies every archive before publishing. A successful packaging run alone is not a release.

The preview workflow uses no signing credentials, Apple certificates, provisioning profiles, notarization credentials, or distribution secrets. Apple artifacts do not carry a distribution signature or notarization ticket. Verify checksums before use and inspect the workflow run and source tag associated with a download.

## Artifacts

Each published preview contains these eight archives and a `SHA256SUMS` file:

| Archive | Intended use |
| --- | --- |
| `MacOSNetPlayer-macos-arm64-unsigned.zip` | Unsigned macOS app build for Apple silicon. |
| `MacOSNetPlayer-macos-x86_64-unsigned.zip` | Unsigned macOS app build for Intel. |
| `TVOSNetPlayer-tvos-device-arm64-unsigned.zip` | tvOS device build only. It is **not directly installable**; build and sign locally from the release tag with the repository's existing `just deploy` workflow. |
| `TVOSNetPlayer-tvos-simulator-arm64-unsigned.zip` | Apple TV simulator build; it does not run on physical Apple TV hardware. |
| `tvos-net-player-cache-server-macos-arm64.tar.gz` | macOS Apple silicon cache server. |
| `tvos-net-player-cache-server-macos-x86_64.tar.gz` | macOS Intel cache server. |
| `tvos-net-player-cache-server-linux-arm64.tar.gz` | Linux ARM64 cache server, built on Ubuntu 24.04 with GNU toolchain. |
| `tvos-net-player-cache-server-linux-x86_64.tar.gz` | Linux x86_64 cache server, built on Ubuntu 24.04 with GNU toolchain. |

`SHA256SUMS` covers the archives. Verify an archive against it before extracting. The server archives do not bundle `ffmpeg`; install it separately for Bilibili and media-processing features. The server is intended for a trusted LAN: configure it locally, keep credentials out of release archives and logs, and do not expose its endpoints to the public internet.

These previews do not claim support for iPad, iOS, or Windows.

## Running macOS Builds

The macOS app archives are unsigned and unnotarized. Prefer building and signing from the reviewed release tag using the documented local setup in the [README](../README.md), including its pinned local signing profile. Verify the source and build before running it. An unsigned preview may be blocked by macOS security checks; this project does not recommend disabling Gatekeeper, SIP, or other platform protections to run it.

For distribution to other Mac users, use a Developer ID certificate, sign the app, enable secure timestamping, and notarize it. The preview archive itself has none of these properties. See Apple's [Developer ID certificate guidance](https://developer.apple.com/help/account/certificates/create-developer-id-certificates).

## Installing on Apple TV

The device archive is a build input, not an installable app. Build and sign from the matching release tag on a Mac with Xcode and a valid Apple development setup, following the repository's existing `just deploy` path. The simulator archive is only for an Apple TV simulator.

Provisioning choices have different limits:

- A free Personal Team is suitable for personal development testing; Apple provisioning for this route expires after 7 days and must be renewed by rebuilding/reinstalling as needed.
- Apple Developer Program tvOS Ad Hoc distribution requires registering each test device and embedding a matching profile. Installation is limited to those devices and the profile's expiry; it is not perpetual. Keep this device-bound build separate from the public GitHub archives.
- TestFlight builds are available to testers for up to 90 days. Upload them through App Store Connect; external testing may require beta review.
- App Store distribution is a separate submission and review process. Choose the distribution option that matches the intended audience and Apple's current requirements.

See Apple's [developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/), [Ad Hoc provisioning profile guide](https://developer.apple.com/help/account/provisioning-profiles/create-an-ad-hoc-provisioning-profile/), and [TestFlight overview](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/) for current limits and procedures.
