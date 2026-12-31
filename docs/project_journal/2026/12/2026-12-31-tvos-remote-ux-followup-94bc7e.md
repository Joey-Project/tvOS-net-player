---
id: 20261231-94bc7e
title: Apple TV Episode and Folder Follow-up
status: completed
created: 2026-12-31
updated: 2026-12-31
branch: wip/tvos-remote-ux-followup
pr:
supersedes: []
superseded_by:
---

# Apple TV Episode and Folder Follow-up

## Reproduced on tvOS 27.2

- Selecting an episode created one V2 cache task. The result played from Cache, but its numeric episode subject did not match the candidate's display-form ID for automatic fullscreen.
- The first Cache media-folder presentation could be empty. Hardware-style Back could dismiss a dirty folder sheet before its save confirmation appeared.

## Verification

- [x] Cold-open the Cache directory browser, then use the remote to browse the immediately visible list.
- [x] Press Back after adding a folder, cancel and retain the draft, then save and close. Reopen from Settings and confirm the saved folder is present. Discard a second draft from Settings and verify that the server revision and saved directory did not change.
- [x] Select one documentary episode. Verify a single V2 task is created, the native player opens without visiting Cache, and the video advances without a second remote action.

Episode matching preserves typed episode identity and normalizes the result comparison only for season episodes. Fullscreen presentation waits for the previous cover's dismissal callback. tvOS directory settings use an app-owned route so the remote Back event reaches the same confirmation as Done.

Validation: 799 Swift package tests and 11 tvOS native tests passed. The manual tvOS 27.2 remote flows used an isolated Rust cache, synthetic PGC metadata, and silent local media. Physical Apple TV acceptance is separate.
