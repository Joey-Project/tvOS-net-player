---
id: 20261220-b46422
title: LAN Media Deployment and PGC Browse Plan
status: active
created: 2026-12-20
updated: 2026-12-20
branch:
pr:
supersedes: []
superseded_by:
---

# LAN Media Deployment and PGC Browse Plan

## Delivery Order

1. [PR #120](https://github.com/Joey-Project/tvOS-net-player/pull/120) delivered [read-only LAN media directories](2026-12-20-read-only-media-directories-b46421.md) and common media suffixes. It kept one managed cache, used explicit browse parents, and kept imported originals read-only. The signed LAN server and Apple TV app were refreshed before opening the feature PR.
2. After the media-directory PR merges, start a separate DHCP PR from updated `master`. Keep a stable local hostname for control and media, recover server listeners after a LAN address changes, and advertise the hostname in new media URLs. Preserve the configured ports, LAN exposure boundary, and manual endpoints. Verify hostname resolution and successful gRPC and HTTP Range after an address change.
3. After DHCP merges, open the native PGC browsing PR from updated `master`. The first release includes the anime timetable and a paginated movie index. Fetch typed metadata through the LAN server; clients use shared AppCore state and native lists. Selecting a title reuses the existing episode selection and playback flow. Browsing does not create download or playback tasks.

## PGC Dependency

- BBDown-rust v0.11.5 already exposes the anime timetable and the paginated Movie index, both with season IDs. No dependency bump is needed for the first release. Defer documentaries until a dedicated upstream index is available; the Tv index is not a substitute. Keep regional resolution and credentials in the existing playback path.
- Compatibility remux remains separate. Do not probe or transcode imported files on refresh or browse.

## PGC First Release Contract

- The existing LAN task service serves anonymous, read-only anime timetable and movie index metadata. Browse never creates download or playback tasks. No credentials are required for this browse path; the existing server-side playback path retains its own credential and regional resolution policy.
- tvOS and macOS use native lists backed by shared AppCore state. The timetable is grouped by upstream date. Movies use the upstream next-page marker, and repeated rows and stale responses do not change the visible catalog.
- Selecting a title uses its season identifier to request the existing V2 episode selection. Selecting a title does not autoplay, even when the season has only one episode.
- Verify capability negotiation with older servers, movie pagination, timetable grouping, error and retry states, and explicit episode selection with fixture data. Physical playback and authenticated upstream validation are separate.

## Evidence and Gates

- The home LAN rollout used the tested `c1ecc42` snapshot. The signed server was restarted and its health, hostname access, and directory capability were verified. The matching fixed-certificate Apple TV app was installed and read back. Physical playback of newly imported media was not part of this deployment check.
- Use isolated outputs for development and CI builds. The fixed local signing recipes publish to the operator paths and must not be used as a throwaway build check while those paths serve the home deployment.
- Each PR requires current-head GitHub Codex review, complete required checks, every review conversation resolved, and ordinary protected merge. Update `master` before branching for the next slice.
