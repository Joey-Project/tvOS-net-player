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

- Provide five native tvOS tabs (`Anime`, `Movies`, `Documentaries`, `Cache`, `Settings`) and the native fullscreen player. Open a published timetable episode directly when the catalog supplies its specific episode ID. For a season, make episode selection a viewing screen rather than a batch task form; support navigation in both directions and direct episode lookup without confusing position with episode identity. Play an unambiguous single-title film directly. Keep the generic batch download workflow separate.
- Support native upstream-driven filtering and sorting across Anime (`Timetable` + `Catalog` modes in the `Anime` tab), Movies, and Documentaries, plus typed PGC title search (`media_bangumi` and `media_ft`) that never mixes ordinary BV/aid search hits into PGC results. Keep legacy movie/timetable RPCs backward compatible and negotiate new catalog/search capabilities cleanly.
- Expose Add Media Folder from Cache. Browse only configured server allowlist roots and their real descendants, select a folder explicitly, and save against the current settings revision. Original content remains read-only. Directory browsing does not broaden which paths the trusted LAN may configure.

## Upstream Resolution (`BBDown-rust` `v0.12.0`)

- Fixed mixed-page handling in `bbdown-core` (`pgc_index`): explicitly mismatched `season_type` rows are excluded while preserving the upstream page cursor (`page`, `page_size`, `has_next`, `next_page`, `total`) and strict validation of kept rows. Live anonymous verification of the 20-item Movie first page now returns 11 movie items with `next_page = 2`.
- Extended `PgcIndexKind`, `PgcIndexOrder`, and `PgcIndexFilterSelection` in `bbdown-core` to cover Anime (`season_type=1`, including `StartDate` order `5` and all 9 upstream filter facets), Documentary (`season_type=3`, including `producer_id` and `Danmaku`/`ReleaseDate` orders), and Guochuang (`season_type=4`).
- Added typed anonymous WBI-signed PGC search (`BiliClient::search_pgc` for `media_bangumi` and `media_ft`) returning typed `season_id`, `media_id`, `season_type`, cleaned titles, scores, and episode stubs without mixing ordinary `video` hits.

## Acceptance

- Verified `BBDown-rust` [PR #142](https://github.com/Joey-Project/BBDown-rust/pull/142) merged cleanly into `master` and opened `v0.12.0` release prep [PR #143](https://github.com/Joey-Project/BBDown-rust/pull/143).
- Verified `RustCacheServer` `cargo clippy --all-targets -- -D warnings` and PGC/gRPC capability unit tests, Swift `TVOSNetPlayerCoreTests` and `TVOSNetPlayerCacheClientTests`, and isolated Xcode builds for both `MacOSNetPlayer` and `TVOSNetPlayer` (tvOS Simulator).
- Once `BBDown-rust` `v0.12.0` is merged/released, pin `CacheServer/RustCacheServer/Cargo.toml` to the released revision before opening the `tvOS-net-player` PR. Deploy only from a merged revision with explicit deployment authorization.
