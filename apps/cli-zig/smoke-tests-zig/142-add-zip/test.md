# 142: add a zip and a nested zip

Checks that `psi add` imports the photos in a zip, and the photos at every level of a zip that holds other zips.

The test adds `test/zips/photos.zip`, which holds two photos (one in a folder) and a text file. It then adds `test/zips/nested.zip`, which holds a photo and a zip that holds a photo and another zip that holds a photo. It checks that:

- Every photo is added, and none fails.
- Each photo is reported under its path through the zips, such as `nested.zip/trip.zip/day.zip/day.gif`.
- Each original in the database is the same, byte for byte, as the file in `test/` that was zipped.
- Adding both zips a second time adds none of the photos again.
- The summary counts every photo and the database verifies.

## Running it

```
bun run test:cli:zig -- 142
```

It takes no arguments.
