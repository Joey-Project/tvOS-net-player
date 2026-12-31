---
id: 20261231-65f492
title: Apple TV Local Media Library
status: completed
created: 2026-12-31
updated: 2026-12-31
branch: wip/tvos-local-media-library
pr:
supersedes: []
superseded_by:
---

# Apple TV Local Media Library

## Scope

- Give imported media its own tvOS tab with a native folder and file list. Open a file directly in the existing fullscreen player, without starting a download.
- Move the Cache and Bilibili task controls into a dedicated page in Settings.
- Keep directory editing on the cache server. When descending in the tvOS folder picker, move focus to the first available child folder without scrolling to the Save button.
- Browse only registered read-only roots. Use the existing media IDs and playback API, and retain old-server access through Cache when the new browse capability is absent.

## Verification

- [x] Run Swift and Rust regressions for the new control API, pagination and cache isolation.
- [x] On a muted tvOS simulator connected to an isolated cache server, verify nested folder focus, directory save, native file browsing, direct fullscreen playback and separation from Cache.

SwiftPM passed 811 tests. Rust passed 1,511 tests across the local targets with live Bilibili validation excluded. The five existing tvOS UI cases passed together; the new Local Media case passed a focused rerun of the same application and server after correcting how XCTest observes native list focus. The focused run does not certify the full harness. The interactive simulator pass also verified saving a new directory and returning to the playback row. No physical device or Home LAN deployment was changed.
