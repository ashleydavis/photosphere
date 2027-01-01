# 146: S3 lost before the database write

Checks that `psi add` fails when it cannot write its records to the database.

The test holds the import at the point where its photos are uploaded and its records are not written, using a write lock that another program appears to own. It then stops the S3 server. It checks that `psi add` exits 1, gives the reason and does not say that it added photos.

## Running it

```
bun run test:cli:zig -- 146
```

It takes no arguments.
