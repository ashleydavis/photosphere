# 75: import killed part way

Checks that importing the same photos again finishes an import that was running when the app was killed. Every photo must be added after the restart, and the database must verify once the files no record refers to are removed. Runs on every platform.

## Running it

```
PHOTOSPHERE_SMOKE_SCENARIO=75 bun run test:ziggy
bun run test:ziggy:and -- 75
```

It takes no arguments.
