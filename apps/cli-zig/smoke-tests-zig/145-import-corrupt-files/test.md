# 145: import corrupt files

Checks that corrupt files are reported and do not stop the good photos beside them being imported.

The test adds a folder of good photos that also holds an empty file, a photo whose bytes are all zero and a video that is cut short. It checks that the good photos are added, that each corrupt file is named in the output, that `psi add` exits 1 and that the database verifies.

## Running it

```
bun run test:cli:zig -- 145
```

It takes no arguments.
