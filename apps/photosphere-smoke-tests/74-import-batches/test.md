# 74: import more than one batch

Checks that the app saves every photo of an import that is larger than one database write. The gallery must show every photo, and the database the app wrote must verify. Runs on every platform.

## Running it

```
PHOTOSPHERE_SMOKE_SCENARIO=74 bun run test:ziggy
bun run test:ziggy:and -- 74
```

It takes no arguments.
