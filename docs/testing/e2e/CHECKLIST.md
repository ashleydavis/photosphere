# E2E Test Checklist

**Do not skip steps.** Every test linked below is run in full, every step, in the order it is written. An agent taking someone through a test is not authorized to skip, reorder, defer, or merge steps, or to decide a step is not worth running. Only the human can ask for that.

**Do not skip prep.** Every command in a test's Prep section is run, from every code block in it. A skipped prep command makes a test fail for no reason, so when a test fails, first check that every prep command ran.

**An unexpected error fails the test.** Read the app's errors log (`bun run app:log -- --platform <p> --errors`) before and after every step. A new `[ERROR]` line, or an error shown on screen, that the test does not expect fails the test. As soon as one is seen, note the error word for word in [CHECKLIST-NOTES.md](CHECKLIST-NOTES.md) and mark the test `- [-]`.

Work through these manual tests and check them off as they pass.

Markers:
- `[ ]` not run yet
- `[x]` passed
- `[-]` failed
- `[~]` skipped

**Only an entry that links a test file is a test.** An entry that links no file has no steps: it is checked by hand and ticked, never walked like a test.

Upcoming version: 0.0.9

## Platforms

Run a basic manual test of the CLI and desktop app on each platform.

### CLI
- [x] Linux
- [ ] macOS
- [ ] Windows

### Mobile
- [x] Android
- [ ] iOS

### Desktop
- [x] Linux (local)
- [ ] Linux (.deb installer)
- [ ] Linux (.zip portable)
- [ ] macOS (.dmg installer)
- [ ] macOS (.zip portable) - there is none for x86 yet.
- [ ] Windows (.msi installer)
- [ ] Windows (.zip portable)

### UI stories

Run the story player and check every story cycles through without failures, then review the generated screenshot index for pages that look wrong or do not fit the screen. `bun run stories:ziggy` (desktop), `bun run stories:ziggy:and`, `bun run stories:ziggy:ios`. See [the stories README](../../../packages/user-interface/src/stories/README.md).

- [ ] Linux
- [ ] macOS
- [ ] Windows
- [ ] Android
- [ ] iOS

## CLI

### Import
- [x] [add-and-verify](cli/import/add-and-verify.md)
- [x] [add-duplicate-content](cli/import/add-duplicate-content.md)
- [x] [add-mp4](cli/import/add-mp4.md)
- [x] [add-multiple-files](cli/import/add-multiple-files.md)
- [x] [add-png](cli/import/add-png.md)
- [x] [add-same-file-twice](cli/import/add-same-file-twice.md)
- [x] [add-zip](cli/import/add-zip.md)
- [x] [no-overwrite-existing-database](cli/import/no-overwrite-existing-database.md)
- [x] [check-new-files](cli/import/check-new-files.md)

### Inspect
- [x] [database-summary](cli/inspect/database-summary.md)
- [x] [export-asset](cli/inspect/export-asset.md)
- [x] [export-display-and-thumb](cli/inspect/export-display-and-thumb.md)
- [x] [list-paging](cli/inspect/list-paging.md)

### Verify
- [x] [detect-deleted-file](cli/verify/detect-deleted-file.md)
- [x] [detect-modified-file](cli/verify/detect-modified-file.md)
- [x] [repair-clean-database](cli/verify/repair-clean-database.md)
- [x] [repair-damaged-database](cli/verify/repair-damaged-database.md)
- [x] [verify-full](cli/verify/verify-full.md)

### Remove
- [x] [remove-asset-by-id](cli/remove/remove-asset-by-id.md)

### Compare
- [x] [compare-after-changes](cli/compare/compare-after-changes.md)
- [x] [compare-identical](cli/compare/compare-identical.md)

### Sync
- [x] [sync-copy-to-original](cli/sync/sync-copy-to-original.md)
- [x] [sync-delete-asset-copy](cli/sync/sync-delete-asset-copy.md)
- [x] [sync-delete-asset-original](cli/sync/sync-delete-asset-original.md)
- [x] [sync-edit-field-copy](cli/sync/sync-edit-field-copy.md)
- [x] [sync-edit-field-original](cli/sync/sync-edit-field-original.md)
- [x] [sync-original-to-copy](cli/sync/sync-original-to-copy.md)

### Move
- [x] [move-file-between-databases](cli/move/move-file-between-databases.md)

### Replication
- [x] [replicate-deleted-asset](cli/replication/replicate-deleted-asset.md)
- [x] [replicate-full-copy](cli/replication/replicate-full-copy.md)
- [x] [replicate-incremental-changes](cli/replication/replicate-incremental-changes.md)
- [x] [replicate-no-changes](cli/replication/replicate-no-changes.md)
- [x] [replicate-partial-copy](cli/replication/replicate-partial-copy.md)
- [x] [replicate-unrelated-fails](cli/replication/replicate-unrelated-fails.md)

### Upgrade
- [x] [add-file-after-upgrade](cli/upgrade/add-file-after-upgrade.md)
- [x] [upgrade-v2-to-v6](cli/upgrade/upgrade-v2-to-v6.md)
- [x] [upgrade-v3-to-v6](cli/upgrade/upgrade-v3-to-v6.md)
- [x] [upgrade-v4-to-v6](cli/upgrade/upgrade-v4-to-v6.md)
- [x] [upgrade-v5-to-v6](cli/upgrade/upgrade-v5-to-v6.md)
- [x] [v2-readonly](cli/upgrade/v2-readonly.md)
- [x] [v2-write-fails](cli/upgrade/v2-write-fails.md)
- [x] [v6-upgrade-noop](cli/upgrade/v6-upgrade-noop.md)

### Databases (dbs)
- [x] [add-and-list](cli/dbs/add-and-list.md)
- [x] [add-duplicate-fails](cli/dbs/add-duplicate-fails.md)
- [x] [add-via-flags](cli/dbs/add-via-flags.md)
- [x] [clear](cli/dbs/clear.md)
- [x] [edit-rename](cli/dbs/edit-rename.md)
- [x] [list-empty](cli/dbs/list-empty.md)
- [x] [no-match-fallback](cli/dbs/no-match-fallback.md)
- [x] [remove](cli/dbs/remove.md)
- [x] [resolve-by-name](cli/dbs/resolve-by-name.md)
- [x] [resolve-by-path](cli/dbs/resolve-by-path.md)
- [x] [view](cli/dbs/view.md)

### Vault (plaintext)
- [x] [add-duplicate-fails](cli/vault/plaintext/add-duplicate-fails.md)
- [x] [add-secret](cli/vault/plaintext/add-secret.md)
- [x] [clear](cli/vault/plaintext/clear.md)
- [x] [delete-secret](cli/vault/plaintext/delete-secret.md)
- [x] [edit-secret](cli/vault/plaintext/edit-secret.md)
- [x] [import-pem](cli/vault/plaintext/import-pem.md)
- [x] [list-empty](cli/vault/plaintext/list-empty.md)
- [x] [list-shared](cli/vault/plaintext/list-shared.md)
- [x] [view-secret](cli/vault/plaintext/view-secret.md)

### Vault (keychain)
- [ ] [add-view-edit-delete](cli/vault/keychain/add-view-edit-delete.md)
- [ ] [list-multiple](cli/vault/keychain/list-multiple.md)

### LAN Share
- [x] [share-database](cli/lan-share/share-database.md)
- [x] [share-secret](cli/lan-share/share-secret.md)

### Encryption
- [x] [encrypt-in-place](cli/encryption/encrypt-in-place.md)
- [x] [decrypt-in-place](cli/encryption/decrypt-in-place.md)
- [x] [replicate-encrypted](cli/encryption/replicate-encrypted.md)
- [x] [sync-encrypted](cli/encryption/sync-encrypted.md)

### S3
- [x] [s3-database](cli/s3/s3-database.md)
- [x] [s3-replicate-and-sync](cli/s3/s3-replicate-and-sync.md)

### Origin
- [x] [set-origin](cli/origin/set-origin.md)
- [x] [consolidate-new-remote](cli/origin/consolidate-new-remote.md)
- [x] [consolidate-unrelated-remote](cli/origin/consolidate-unrelated-remote.md)

### MCP
- [x] [mcp-server](cli/mcp/mcp-server.md)

### Info
- [x] [info](cli/info/info.md)

### Hash
- [x] [hash](cli/hash/hash.md)

### Tools
- [x] [tools](cli/tools/tools.md)

### Version
- [x] [version](cli/version/version.md)

### News
- [x] [news](cli/news/news.md)

### Bug
- [x] [bug](cli/bug/bug.md)

## Onboarding

Run each of these on the mobile app (Android and iOS) and on the desktop app (Linux, macOS and Windows). Tick a test only when it has passed on all of them, and say which platform failed when one does.

- [x] [onboard-existing-remote](onboarding/onboard-existing-remote.md)
- [x] [onboard-new-remote](onboarding/onboard-new-remote.md)

## Desktop

### Import
- [x] [import-directory](desktop/import/import-directory.md)
- [x] [import-files](desktop/import/import-files.md)
- [x] [import-video](desktop/import/import-video.md)
- [x] [import-zip](desktop/import/import-zip.md)

### Move
- [x] [move-file-between-databases](desktop/move/move-file-between-databases.md)

### Download
- [x] [download-multiple-assets](desktop/download/download-multiple-assets.md)
- [x] [download-single-asset](desktop/download/download-single-asset.md)

### Replication
- [x] [replicate-full-copy](desktop/replication/replicate-full-copy.md)
- [x] [replicate-partial-copy](desktop/replication/replicate-partial-copy.md)

### Database
- [x] [edit-database-origin](desktop/database/edit-database-origin.md)
- [x] [load-50-asset-fixture](desktop/database/load-50-asset-fixture.md)
- [x] [open-existing-database](desktop/database/open-existing-database.md)
- [x] [remove-recent-database](desktop/database/remove-recent-database.md)
- [x] [view-database-details](desktop/database/view-database-details.md)
- [x] [view-database-secret](desktop/database/view-database-secret.md)

### Secrets
- [x] [add-duplicate-name](desktop/secrets/add-duplicate-name.md)
- [x] [add-api-key](desktop/secrets/add-api-key.md)
- [x] [add-encryption-key](desktop/secrets/add-encryption-key.md)
- [x] [add-s3-credentials](desktop/secrets/add-s3-credentials.md)
- [x] [rename-secret](desktop/secrets/rename-secret.md)
- [x] [view-secret](desktop/secrets/view-secret.md)

### LAN Share
- [x] [share-database](desktop/lan-share/share-database.md)
- [x] [share-secret](desktop/lan-share/share-secret.md)

### News
- [x] [news-notifications](desktop/news/news-notifications.md)

### MCP
- [x] [mcp-server](desktop/mcp/mcp-server.md)

## Mobile

Run each of these on Android and on iOS. Tick a test only when it has passed on both, and say which platform failed when one does.

### Automatic import
- [x] [auto-import-new-remote](mobile/auto-import/auto-import-new-remote.md)
- [x] [auto-import-existing-remote](mobile/auto-import/auto-import-existing-remote.md)
- [x] [auto-import-no-permission](mobile/auto-import/auto-import-no-permission.md)
- [x] [auto-import-delete-after-backup](mobile/auto-import/auto-import-delete-after-backup.md)

### Import
- [x] [import-photo-and-video](mobile/import/import-photo-and-video.md)

### Gallery
- [x] [view-and-edit-asset](mobile/gallery/view-and-edit-asset.md)
- [x] [export-asset](mobile/gallery/export-asset.md)

### Download
- [x] [download-assets](mobile/download/download-assets.md)

### Database
- [x] [create-and-open-database](mobile/database/create-and-open-database.md)
- [x] [load-large-database](mobile/database/load-large-database.md)
- [x] [view-database-details](mobile/database/view-database-details.md)
- [x] [remove-recent-database](mobile/database/remove-recent-database.md)
- [x] [open-encrypted-database](mobile/database/open-encrypted-database.md)
- [x] [edit-database-origin](mobile/database/edit-database-origin.md)

### Sync
- [x] [sync-with-another-database](mobile/sync/sync-with-another-database.md)

### Move
- [x] [move-file-between-databases](mobile/move/move-file-between-databases.md)

### Replication
- [x] [replicate-to-another-database](mobile/replication/replicate-to-another-database.md)
- [x] [partial-replica-and-prefetch](mobile/replication/partial-replica-and-prefetch.md)

### S3
- [x] [s3-database](mobile/s3/s3-database.md)

### Secrets
- [x] [add-and-view-secret](mobile/secrets/add-and-view-secret.md)
- [x] [add-encryption-key](mobile/secrets/add-encryption-key.md)
- [x] [add-s3-credentials](mobile/secrets/add-s3-credentials.md)

### LAN Share
- [x] [mobile-to-mobile](mobile/lan-share/mobile-to-mobile.md)
- [x] [desktop-to-mobile](mobile/lan-share/desktop-to-mobile.md)
- [x] [cli-to-mobile](mobile/lan-share/cli-to-mobile.md)

### News
- [~] [news-notifications](mobile/news/news-notifications.md) (skipped)
