# sync-partial-tree-root-cause.sh

Reproduces the partial-target sync root cause and reports whether it is still present. It builds nothing: it runs the `psi` binary in the checkout.

## Usage

```bash
bash docs/sync-partial-tree-root-cause.sh
```

It needs `psi` built at `zig-out/bin/psi` in the checkout. Set `PSI` to run a different binary.

## What it does

1. Creates a temporary origin database with two photos.
2. Makes a partial replica of it, and checks the two compare as equal.
3. Adds a third photo to the origin and syncs it to the partial replica.
4. Compares the two again.

Every temporary database goes under `tmp/sync-root-cause.*` in the checkout. The directory is printed and left in place.

## Exit codes

- `0`: the sync brought the partial replica's tree up to the origin's, so the root cause is fixed.
- `1`: the sync left the replica's tree behind, so the root cause is present. The compare output is printed.
- `2`: the script could not set up its temporary databases, or `psi` is missing.

See `sync-partial-tree-root-cause.md` for the cause itself.
