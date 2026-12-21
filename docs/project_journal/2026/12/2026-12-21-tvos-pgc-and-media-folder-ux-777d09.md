---
id: 20261221-777d09
title: tvOS PGC Viewing and Media Folder UX
status: active
created: 2026-12-21
updated: 2026-12-21
branch: codex/tvos-pgc-and-media-folder-ux
pr:
supersedes: []
superseded_by:
---

# tvOS PGC Viewing and Media Folder UX

## Product Contract

- Keep the four native tabs and fullscreen player. Open a published timetable episode directly when the catalog supplies its specific episode ID. For a season, make episode selection a viewing screen rather than a batch task form; support navigation in both directions and direct episode lookup without confusing position with episode identity. Play an unambiguous single-title film directly. Keep the generic batch download workflow separate.
- Bootstrap the movie index against the current endpoint and distinguish initial loading, successful empty results, and recoverable failure. Keep pagination scoped to the active movie query; use the upstream catalog facets for region, genre, and release date, with movie-native ordering.
- Expose Add Media Folder from Cache. Browse only configured server allowlist roots and their real descendants, select a folder explicitly, and save against the current settings revision. Original content remains read-only. Directory browsing does not broaden which paths the trusted LAN may configure.

## Upstream Boundary

Anonymous searches for Demon Slayer and The Wandering Earth on pinned BBDown-rust 0.11.5 returned ordinary BV/aid rows, as did the Genshin Impact control. The normal video-search adapter exposes no typed media, season, or episode identity. The independent movie index did return season IDs. Do not mix ordinary search hits into PGC results; full title search needs typed PGC search in BBDown-rust. Documentary indexing is out of scope.

The movie-index conditions endpoint returned region, genre, and year options. An anonymous 3-item movie page succeeded, but the 20-item first page at popularity order contained 11 movie, 5 anime, and 4 other entries. The pinned core rejected the mixed page. Surface an invalid-page error rather than an empty catalog; the core must exclude explicitly mismatched rows while preserving the upstream page cursor before normal movie browsing can be accepted live.

## Acceptance

Exercise endpoint changes, query reset and stale response handling, published versus upcoming timetable identities, explicit episode selection versus batch selection, and the server-side folder allowlist. Build the tvOS app and keep simulator and physical remote evidence separate. Deploy only from a merged revision with explicit deployment authorization.

On the local Xcode 27.2 installation, the clean build described the protobuf plugin commands but did not emit their outputs. Running the build's own pinned `protoc` and Swift plugins against the canonical proto in ignored DerivedData allowed the simulator build to proceed. No generated source or build-tool workaround is tracked in this change. Keep this result distinct from a clean automatic Xcode build.
