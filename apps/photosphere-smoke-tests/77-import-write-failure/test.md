# 77: import write failure

Checks that the app shows an import as failed, and never as complete, when the S3 server goes away after the photos are uploaded and before their records are written. Runs on every platform.

## Running it

```
PHOTOSPHERE_SMOKE_SCENARIO=77 bun run test:ziggy
bun run test:ziggy:and -- 77
```

It takes no arguments.
