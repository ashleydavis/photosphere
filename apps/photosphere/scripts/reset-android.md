# reset-android.sh

Wipes everything Photosphere has stored on an Android emulator or a connected Android device (its storage, settings, keystore entries and permissions), so the next `bun run android` starts from a fresh install. The app stays installed. The device photo library is not touched.

It picks the device the way [run-android](run-android.md) picks one, so the reset lands on the device the next `bun run android` uses: a plugged-in device first, then the hand-testing emulator, then a smoke test pool emulator whose device lock is free.

Invoke: `bun run android:reset` from the repository root, or `bun run --filter=ziggy android:reset -- [--target <adb serial>] [--yes]`.

- `--target <serial>`: the emulator or device to wipe (or set `PHOTOSPHERE_ANDROID_TARGET`). Name the same target for both scripts when you name one at all.
- `--yes`: confirms the wipe of a real device. It is needed twice, and only after the person has been asked twice. An emulator ignores it.

An emulator is wiped without confirmation. A real device is wiped only after two confirmations, because its data is the owner's:

- At a terminal, it asks twice and each answer must be `yes`.
- Without a terminal, such as when an agent runs it, it refuses unless `--yes` is passed twice. The caller is responsible for asking the person twice first; one `--yes` is refused rather than treated as both.

An emulator named with `--target` is wiped only while its device lock (`/tmp/photosphere-android-device-<serial>.lock`) is held: whoever is using the emulator holds it for the whole time they use it, and the reset refuses an emulator that is not locked. Without `--target`, the picker takes the lock of the pool emulator it chooses for the length of the reset. An app that is not installed is reported and left alone.
