# 144: import killed part way

Checks that running an import again finishes one that was killed.

The test kills `psi add` after the first batch of records is written, while the photos of the next are being stored. It checks that no record refers to a missing file, that adding the photos again adds exactly the ones left out, and that the database verifies once `psi remove-orphans` has removed the files no record refers to.

## Running it

```
bun run test:cli:zig -- 144
```

It takes no arguments.
