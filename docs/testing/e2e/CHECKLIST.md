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
- [ ] Linux
- [ ] macOS
- [ ] Windows

### Mobile
- [ ] Android
- [ ] iOS

### Desktop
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
- [ ] [add-and-verify](cli/import/add-and-verify.md)
- [ ] [add-duplicate-content](cli/import/add-duplicate-content.md)
- [ ] [add-mp4](cli/import/add-mp4.md)
- [ ] [add-multiple-files](cli/import/add-multiple-files.md)
- [ ] [add-png](cli/import/add-png.md)
- [ ] [add-same-file-twice](cli/import/add-same-file-twice.md)
- [ ] [add-zip](cli/import/add-zip.md)
- [ ] [no-overwrite-existing-database](cli/import/no-overwrite-existing-database.md)
- [ ] [check-new-files](cli/import/check-new-files.md)

### Inspect
- [ ] [database-summary](cli/inspect/database-summary.md)
- [ ] [export-asset](cli/inspect/export-asset.md)
- [ ] [export-display-and-thumb](cli/inspect/export-display-and-thumb.md)
- [ ] [list-paging](cli/inspect/list-paging.md)

### Verify
- [ ] [detect-deleted-file](cli/verify/detect-deleted-file.md)
- [ ] [detect-modified-file](cli/verify/detect-modified-file.md)
- [ ] [repair-clean-database](cli/verify/repair-clean-database.md)
- [ ] [repair-damaged-database](cli/verify/repair-damaged-database.md)
- [ ] [verify-full](cli/verify/verify-full.md)

### Remove
- [ ] [remove-asset-by-id](cli/remove/remove-asset-by-id.md)

### Compare
- [ ] [compare-after-changes](cli/compare/compare-after-changes.md)
- [ ] [compare-identical](cli/compare/compare-identical.md)

### Sync
- [ ] [sync-copy-to-original](cli/sync/sync-copy-to-original.md)
- [ ] [sync-delete-asset-copy](cli/sync/sync-delete-asset-copy.md)
- [ ] [sync-delete-asset-original](cli/sync/sync-delete-asset-original.md)
- [ ] [sync-edit-field-copy](cli/sync/sync-edit-field-copy.md)
- [ ] [sync-edit-field-original](cli/sync/sync-edit-field-original.md)
- [ ] [sync-original-to-copy](cli/sync/sync-original-to-copy.md)

### Move
- [ ] [move-file-between-databases](cli/move/move-file-between-databases.md)

### Replication
- [ ] [replicate-deleted-asset](cli/replication/replicate-deleted-asset.md)
- [ ] [replicate-full-copy](cli/replication/replicate-full-copy.md)
- [ ] [replicate-incremental-changes](cli/replication/replicate-incremental-changes.md)
- [ ] [replicate-no-changes](cli/replication/replicate-no-changes.md)
- [ ] [replicate-partial-copy](cli/replication/replicate-partial-copy.md)
- [ ] [replicate-unrelated-fails](cli/replication/replicate-unrelated-fails.md)

### Upgrade
- [ ] [add-file-after-upgrade](cli/upgrade/add-file-after-upgrade.md)
- [ ] [upgrade-v2-to-v6](cli/upgrade/upgrade-v2-to-v6.md)
- [ ] [upgrade-v3-to-v6](cli/upgrade/upgrade-v3-to-v6.md)
- [ ] [upgrade-v4-to-v6](cli/upgrade/upgrade-v4-to-v6.md)
- [ ] [upgrade-v5-to-v6](cli/upgrade/upgrade-v5-to-v6.md)
- [ ] [v2-readonly](cli/upgrade/v2-readonly.md)
- [ ] [v2-write-fails](cli/upgrade/v2-write-fails.md)
- [ ] [v6-upgrade-noop](cli/upgrade/v6-upgrade-noop.md)

### Databases (dbs)
- [ ] [add-and-list](cli/dbs/add-and-list.md)
- [ ] [add-duplicate-fails](cli/dbs/add-duplicate-fails.md)
- [ ] [add-via-flags](cli/dbs/add-via-flags.md)
- [ ] [clear](cli/dbs/clear.md)
- [ ] [edit-rename](cli/dbs/edit-rename.md)
- [ ] [list-empty](cli/dbs/list-empty.md)
- [ ] [no-match-fallback](cli/dbs/no-match-fallback.md)
- [ ] [remove](cli/dbs/remove.md)
- [ ] [resolve-by-name](cli/dbs/resolve-by-name.md)
- [ ] [resolve-by-path](cli/dbs/resolve-by-path.md)
- [ ] [view](cli/dbs/view.md)

### Vault (plaintext)
- [ ] [add-duplicate-fails](cli/vault/plaintext/add-duplicate-fails.md)
- [ ] [add-secret](cli/vault/plaintext/add-secret.md)
- [ ] [clear](cli/vault/plaintext/clear.md)
- [ ] [delete-secret](cli/vault/plaintext/delete-secret.md)
- [ ] [edit-secret](cli/vault/plaintext/edit-secret.md)
- [ ] [import-pem](cli/vault/plaintext/import-pem.md)
- [ ] [list-empty](cli/vault/plaintext/list-empty.md)
- [ ] [list-shared](cli/vault/plaintext/list-shared.md)
- [ ] [view-secret](cli/vault/plaintext/view-secret.md)

### Vault (keychain)
- [ ] [add-view-edit-delete](cli/vault/keychain/add-view-edit-delete.md)
- [ ] [list-multiple](cli/vault/keychain/list-multiple.md)

### LAN Share
- [ ] [share-database](cli/lan-share/share-database.md)
- [ ] [share-secret](cli/lan-share/share-secret.md)

### Encryption
- [ ] [encrypt-in-place](cli/encryption/encrypt-in-place.md)
- [ ] [decrypt-in-place](cli/encryption/decrypt-in-place.md)
- [ ] [replicate-encrypted](cli/encryption/replicate-encrypted.md)
- [ ] [sync-encrypted](cli/encryption/sync-encrypted.md)

### S3
- [ ] [s3-database](cli/s3/s3-database.md)
- [ ] [s3-replicate-and-sync](cli/s3/s3-replicate-and-sync.md)

### Origin
- [ ] [set-origin](cli/origin/set-origin.md)
- [ ] [consolidate-new-remote](cli/origin/consolidate-new-remote.md)
- [ ] [consolidate-unrelated-remote](cli/origin/consolidate-unrelated-remote.md)

### MCP
- [ ] [mcp-server](cli/mcp/mcp-server.md)

### Info
- [ ] [info](cli/info/info.md)

### Hash
- [ ] [hash](cli/hash/hash.md)

### Tools
- [ ] [tools](cli/tools/tools.md)

### Version
- [ ] [version](cli/version/version.md)

### News
- [ ] [news](cli/news/news.md)

### Bug
- [ ] [bug](cli/bug/bug.md)

## Onboarding

Run each of these on the mobile app (Android and iOS) and on the desktop app (Linux, macOS and Windows). Tick a test only when it has passed on all of them, and say which platform failed when one does.

- [ ] [onboard-existing-remote](onboarding/onboard-existing-remote.md)
- [ ] [onboard-new-remote](onboarding/onboard-new-remote.md)

## Desktop

### Import
- [ ] [import-directory](desktop/import/import-directory.md)
- [ ] [import-files](desktop/import/import-files.md)
- [ ] [import-video](desktop/import/import-video.md)
- [ ] [import-zip](desktop/import/import-zip.md)

### Move
- [ ] [move-file-between-databases](desktop/move/move-file-between-databases.md)

### Download
- [ ] [download-multiple-assets](desktop/download/download-multiple-assets.md)
- [ ] [download-single-asset](desktop/download/download-single-asset.md)

### Replication
- [ ] [replicate-full-copy](desktop/replication/replicate-full-copy.md)
- [ ] [replicate-partial-copy](desktop/replication/replicate-partial-copy.md)

### Database
- [ ] [edit-database-origin](desktop/database/edit-database-origin.md)
- [ ] [load-50-asset-fixture](desktop/database/load-50-asset-fixture.md)
- [ ] [open-existing-database](desktop/database/open-existing-database.md)
- [ ] [remove-recent-database](desktop/database/remove-recent-database.md)
- [ ] [view-database-details](desktop/database/view-database-details.md)
- [ ] [view-database-secret](desktop/database/view-database-secret.md)

### Secrets
- [ ] [add-duplicate-name](desktop/secrets/add-duplicate-name.md)
- [ ] [add-api-key](desktop/secrets/add-api-key.md)
- [ ] [add-encryption-key](desktop/secrets/add-encryption-key.md)
- [ ] [add-s3-credentials](desktop/secrets/add-s3-credentials.md)
- [ ] [rename-secret](desktop/secrets/rename-secret.md)
- [ ] [view-secret](desktop/secrets/view-secret.md)

### LAN Share
- [ ] [share-database](desktop/lan-share/share-database.md)
- [ ] [share-secret](desktop/lan-share/share-secret.md)

### News
- [ ] [news-notifications](desktop/news/news-notifications.md)

### MCP
- [ ] [mcp-server](desktop/mcp/mcp-server.md)

## Mobile

Run each of these on Android and on iOS. Tick a test only when it has passed on both, and say which platform failed when one does.

### Automatic import
- [ ] [auto-import-new-remote](mobile/auto-import/auto-import-new-remote.md)
- [ ] [auto-import-existing-remote](mobile/auto-import/auto-import-existing-remote.md)
- [ ] [auto-import-no-permission](mobile/auto-import/auto-import-no-permission.md)
- [ ] [auto-import-delete-after-backup](mobile/auto-import/auto-import-delete-after-backup.md)

### Import
- [ ] [import-photo-and-video](mobile/import/import-photo-and-video.md)

### Gallery
- [ ] [view-and-edit-asset](mobile/gallery/view-and-edit-asset.md)
- [ ] [export-asset](mobile/gallery/export-asset.md)

### Download
- [ ] [download-assets](mobile/download/download-assets.md)

### Database
- [ ] [create-and-open-database](mobile/database/create-and-open-database.md)
- [ ] [load-large-database](mobile/database/load-large-database.md)
- [ ] [view-database-details](mobile/database/view-database-details.md)
- [ ] [remove-recent-database](mobile/database/remove-recent-database.md)
- [ ] [open-encrypted-database](mobile/database/open-encrypted-database.md)
- [ ] [edit-database-origin](mobile/database/edit-database-origin.md)

### Sync
- [ ] [sync-with-another-database](mobile/sync/sync-with-another-database.md)

### Move
- [ ] [move-file-between-databases](mobile/move/move-file-between-databases.md)

### Replication
- [ ] [replicate-to-another-database](mobile/replication/replicate-to-another-database.md)
- [ ] [partial-replica-and-prefetch](mobile/replication/partial-replica-and-prefetch.md)

### S3
- [ ] [s3-database](mobile/s3/s3-database.md)

### Secrets
- [ ] [add-and-view-secret](mobile/secrets/add-and-view-secret.md)
- [ ] [add-encryption-key](mobile/secrets/add-encryption-key.md)
- [ ] [add-s3-credentials](mobile/secrets/add-s3-credentials.md)

### LAN Share
- [ ] [mobile-to-mobile](mobile/lan-share/mobile-to-mobile.md)
- [ ] [desktop-to-mobile](mobile/lan-share/desktop-to-mobile.md)
- [ ] [cli-to-mobile](mobile/lan-share/cli-to-mobile.md)

### News
- [~] [news-notifications](mobile/news/news-notifications.md) (skipped)
