# linux.sh

The Linux platform library of Photosphere's smoke tests. [common.sh](common.md) sources it when the platform is `linux`, and it is never run on its own. It takes no arguments.

It implements the `photosphere_platform_*` functions `common.sh` lists, and the `linux_*` helpers scenarios call as `${PLATFORM}_<name>`. When `PHOTOSPHERE_SMOKE_THEME` is set, the app is started with `--theme <value>`. It is always started with [`--no-gpu`](../../../docs/no-gpu.md), so a graphics driver that crashes cannot leave its window blank and fail a scenario. It also reads and changes the desktop's colour scheme with `gsettings` for the local-only system-theme scenario, putting the value it found back.

The app runs on a virtual display of its own, so a run shows no window and two runs never share a display. WebKitGTK's bubblewrap sandbox is switched off for these test processes only, through the environment WebKitGTK documents for it, because some Linux setups do not let an unprivileged program create it. The app is started in test mode with its settings, vault, cache, logs and databases inside the scenario's directory. It is started with `--remote-control` and the app port of the scenario's remote control server.

## Environment

- `SHOW_UI=1`: show the window instead of using a virtual display, for watching a failing scenario.
- `PHOTOSPHERE_NEWS_URL`: passed on to the app, for the scenarios that serve a news feed.
