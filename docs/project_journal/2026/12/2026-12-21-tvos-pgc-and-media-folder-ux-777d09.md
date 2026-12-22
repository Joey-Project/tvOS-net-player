---
id: 20261221-777d09
title: tvOS PGC Viewing and Media Folder UX
status: active
created: 2026-12-21
updated: 2026-12-22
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

## Upstream Resolution (`BBDown-rust` `v0.12.1`)

- Fixed mixed-page handling in `bbdown-core` (`pgc_index`, [PR #142](https://github.com/Joey-Project/BBDown-rust/pull/142)): explicitly mismatched `season_type` rows are excluded while preserving the upstream page cursor (`page`, `page_size`, `has_next`, `next_page`, `total`) and strict validation of kept rows.
- Extended `PgcIndexKind`, `PgcIndexOrder`, and `PgcIndexFilterSelection` in `bbdown-core` to cover Anime (`season_type=1`, including `StartDate` order `5` and all 9 upstream filter facets), Documentary (`season_type=3`, including `producer_id` and `Danmaku`/`ReleaseDate` orders), and Guochuang (`season_type=4`).
- Added typed anonymous WBI-signed PGC search (`BiliClient::search_pgc` for `media_bangumi` and `media_ft`) returning typed `season_id`, `media_id`, `season_type`, cleaned titles, scores, and episode stubs without mixing ordinary `video` hits.
- Fixed empty PGC index deserialization when upstream omits `data.list` or returns `null` ([PR #144](https://github.com/Joey-Project/BBDown-rust/pull/144), released in `v0.12.1` [PR #145](https://github.com/Joey-Project/BBDown-rust/pull/145), pinned at `0b6e78fa77251a5e37c7ceda28a0cde7a9dac8d3`).

## Acceptance

- Verified `RustCacheServer` `cargo clippy --all-targets -- -D warnings`, PGC browse/gRPC capability tests, and season episode stub filtering (skipping `epid == 0 || cid == 0` non-playable section stubs such as `ss28747`'s commentary section and deduplicating by `epid`).
- Verified Swift `TVOSNetPlayerCoreTests` and `TVOSNetPlayerCacheClientTests`, and isolated Xcode builds for both `MacOSNetPlayer` and `TVOSNetPlayer` (tvOS Simulator).
- Verified macOS Computer Use end-to-end against an isolated local cache server (zero playback tasks created, Home LAN untouched): 5 sidebar PGC entries, 20-item Movie mixed-page regression + filters, Anime empty combination filter (`2025 + 热血 + 开播时间`) & reset, Documentary filters (`央视 + 美食 + 弹幕数量`) & reset, typed PGC search (`ss28747`, `ss95645`, `ss48706`, `ss2533`, `ss1733`), scope-switch stale-result clearing, stale resolution-error clearing, and full-row filter choice hit targets.
- Deploy only from a merged revision with explicit deployment authorization.
