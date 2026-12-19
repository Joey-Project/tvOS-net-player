---
id: 20261219-preview-release-docs-b46420
title: Preview Release Packaging
status: active
created: 2026-12-19
updated: 2026-12-19
branch: wip/github-preview-release
pr:
supersedes: []
superseded_by:
---

# Preview Release Packaging

## Summary
- Provide unsigned GitHub preview packages for the macOS and tvOS apps and the macOS and Linux cache server, without using local development credentials.

## Current State
- `docs/RELEASING.md` describes the `vN.N.N-preview.N` GitHub prerelease flow, eight named archives, checksum file, unsigned status, and local installation/distribution choices.
- The Chinese README links to the release guide and clarifies that availability depends on an actual GitHub Release and that the tvOS device archive is not directly installable.
- `.github/workflows/release.yml` builds eight packages without publication rights. The explicitly dispatched tag-only publisher validates the default-branch source commit, the archive inventory and checksums, then verifies a draft's uploaded assets before publication.
- The project does not put Apple signing material, local provisioning profiles, or Bilibili credentials into preview packages.

## Next Steps
- Validate the full package matrix on the hosted runners, then publish the first preview from a reviewed default-branch commit.
- Keep paid Apple device distribution and notarized macOS signing distinct from the unsigned preview channel.

## Evidence
- Base: `34450a82d291d008e6c626f749be310de9d6abe1`.
- Local package-helper regression tests cover valid archive layout, relative output, unsupported targets and rejection of provisioning material.
- Apple distribution references are linked from `docs/RELEASING.md`.
