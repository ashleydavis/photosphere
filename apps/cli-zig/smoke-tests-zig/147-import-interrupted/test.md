# 147: import interrupted with Ctrl-C

Checks that Ctrl-C stops `psi add` without a crash or a hang, and that running the import again finishes it.

The test sends the import the signal Ctrl-C sends while it is storing photos. It then adds the same photos again and checks that every photo is added and that the database verifies once `psi remove-orphans` has removed the files no record refers to.

## Running it

```
bun run test:cli:zig -- 147
```

It takes no arguments.
