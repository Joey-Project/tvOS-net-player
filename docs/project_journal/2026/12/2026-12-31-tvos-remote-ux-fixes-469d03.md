---
id: 20261231-469d03
title: Apple TV Search, Playback, and Folder Save
status: completed
created: 2026-12-31
updated: 2026-12-31
branch: codex/tvos-remote-ux-fixes
pr:
supersedes: []
superseded_by:
---

# Apple TV Search, Playback, and Folder Save

## Reported on Apple TV

- [x] Separate the confirmed PGC query from the editable draft. Reopen the native editor with the previous text and submit edited text in the same scope.
- [x] Keep the existing playback-and-cache task and result identity checks. Let the selected episode open fullscreen without waiting for background playback-status requests; cancel the launch intent when the user leaves before readiness.
- [x] Put Save in the tvOS folder list and offer Save Changes on exit. Refresh after a confirmed write, and keep the draft available if saving fails.

## Validation

The reports apply to merged PR #126 revision `5f51111`. The full Swift package suite passed (799 tests), including exact episode result matching and folder save, reload, and failure recovery. Eleven tvOS simulator unit and integration tests passed, including successful and failed fullscreen handoffs. The fixes do not change server permissions or cache-fill behavior. Interactive remote acceptance, Home LAN deployment, and real playback were not part of this validation.
