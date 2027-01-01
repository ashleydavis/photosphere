# 76: import corrupt files

Checks that an empty photo and a photo whose bytes are all zero are shown as failed, and that the good photos imported with them reach the gallery and the database. Runs on every platform.

## Running it

```
PHOTOSPHERE_SMOKE_SCENARIO=76 bun run test:ziggy
bun run test:ziggy:and -- 76
```

It takes no arguments.
