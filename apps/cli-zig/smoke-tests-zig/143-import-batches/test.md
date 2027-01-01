# 143: import more than one batch

Checks that `psi add` saves every photo when there are more of them than one database write holds.

The import writes its records in batches. The test adds enough small photos for a full batch and a smaller last one. It checks that every photo is added, counted by the summary and listed, that the database verifies, and that adding the photos again adds none.

## Running it

```
bun run test:cli:zig -- 143
```

It takes no arguments.
