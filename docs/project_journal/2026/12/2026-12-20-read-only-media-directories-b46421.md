---
id: 20261220-b46421
title: Read-Only LAN Media Directories
status: completed
created: 2026-12-20
updated: 2026-12-20
branch: codex/read-only-media-libraries
pr:
supersedes: []
superseded_by:
---

# Read-Only LAN Media Directories

## Decision
- Keep one writable cache root. Add explicit, repeatable server startup options for additional read-only directories, including volumes already mounted by the operator.
- Opt in to LAN directory configuration by declaring browse parents on the server. The client can persist selections under those parents but cannot expand the allowlist. Do not expose these unauthenticated settings through a public reverse proxy.
- Use the existing library and media endpoints. Filter imported files by supported audio/video extensions; do not probe file contents or follow symlinks from inside a cache root.
- Include common containers and audio formats by default, including `.mkv`, `.ts2`, and `.mp3`. An explicit extension filter can narrow imports. Keep managed cache defaults unchanged and do not imply that listed files are natively decodable.
- Keep original files outside download, deletion, and eviction ownership. A missing imported directory must not prevent browsing other roots when its mount is absent.

## Acceptance
- Preserve managed item IDs and ordinary cache behavior without extra configuration.
- Cover duplicate filenames across roots, pagination, search, playback source and HTTP byte ranges, missing mounts, folder settings and restart, rejected deletion, and exclusion of non-media extensions.
- Keep deployment and physical Apple TV acceptance separate from local test evidence.

## Validation
- Rust: 1,474 tests passed, 5 ignored; workspace formatting and Clippy with warnings denied passed.
- Swift: 760 tests passed; strict Swift formatting passed.
- Generic macOS and tvOS Simulator builds passed, including both native settings entry points. Neither client nor server was deployed for this validation.
- Extension expansion: 1,475 Rust tests passed, 5 ignored. The new integration case checks uppercase filenames, Range responses and media types for MKV, TS2, and MP3, and explicit import narrowing.

## Playback Compatibility Follow-Up
- Start compatibility work only when the user requests playback. Library refresh and import must neither probe codecs nor start FFmpeg jobs.
- Prefer direct playback, then on-demand remux when the selected codecs already fit the client, and transcode only incompatible tracks when necessary. Serve compatible output over the existing HTTP/HLS path, with generated output in managed cache storage and the original kept read-only.
