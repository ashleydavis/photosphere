# setup.sh

Runs the setup scripts that apply to this machine: iOS and Android on a Mac, Android on Linux, and Windows under Git Bash. Every platform also fetches the pinned WebView2 SDK, because `zig build compile` checks the Windows native app. The Windows script fetches the WiX Toolset and installs Microsoft's C++ toolchain and the Windows SDK when they are missing, see [setup-windows.md](setup-windows.md). No arguments. The root `bun run setup` reaches it through this package's `setup` script.
