---
id: 20261220-b46423
title: tvOS Native Tabs and Fullscreen Playback
status: active
created: 2026-12-20
updated: 2026-12-20
branch: codex/tvos-tabs-fullscreen
pr:
supersedes: []
superseded_by:
---

# tvOS Native Tabs and Fullscreen Playback

## Product Contract

- Replace the side-by-side tvOS browser and player with four native top-level tabs: Anime Timetable, Movies, Cache, and Settings. Use the existing PGC timetable and paginated movie index from [the PGC browse change](https://github.com/Joey-Project/tvOS-net-player/pull/122). Documentaries are out of scope.
- Keep the cache, search, and Bilibili task results reachable in Cache, and keep server connection, Bonjour, Bilibili login, resolver configuration, read-only media directories, and manual stream URLs in Settings. Existing servers that do not advertise PGC browsing and disconnected clients still have navigation and a recovery path. Leave the macOS layout unchanged.
- The season list resolves candidates without autoplay. Selecting a playable episode, cached item, task output, or manual stream opens the existing player in a native fullscreen presentation. A resume source does not expose prematurely rendered video before its saved position has been restored.
- A Siri Remote Back action returns to the originating tab and a usable focus target. It pauses hidden playback and checkpoints the position. Normal native transport controls remain available in fullscreen, including the task-updates reconnect action when needed. Do not add a second player or a custom transport bar.

## Validation and Delivery

- Use the fixture UI suite to verify tab navigation, paginated cache playback, native fullscreen and remote Back/focus recovery, automatic and manual watch recovery, silent reconciliation while playing, and explicit playback restoration after relaunch. Keep the existing playback assertions and time budgets. Local playback tests require verified mute.
- Merge the PGC change first, then branch from its updated `master` for the tvOS UI PR. Both changes need current-head GitHub Codex review, complete CI and UI E2E, and all review conversations resolved before ordinary protected merge.
- Refresh both the Mac mini service and paired Apple TV only from the merged source. Preserve the pinned signing identity, operator paths, directory permissions, listener ports, and local-only credentials. Verify the stable LAN hostname, server capabilities, and installed bundle separately from physical Siri Remote and playback acceptance.
