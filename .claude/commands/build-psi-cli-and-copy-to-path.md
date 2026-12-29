---
description: Build the psi CLI from this checkout and copy it over the psi on your PATH.
---

# Build psi and copy it to the path

1. Run `bun run build:cli` from the repo root. If it fails, show the error and leave the installed `psi` as it is.
2. Find the installed one with `command -v psi`. When there is none, use `~/.local/bin/psi`, if `~/.local/bin` is on the PATH. When it is not, list the PATH's directories that are under the home directory and ask which one to use.
3. Copy it with `install -m 755 zig-out/bin/psi <installed path>`. `install` replaces the file instead of writing into it, so the copy works while an older `psi` is running, and that run carries on undisturbed. On Windows the files are `psi.exe`, and `cp` does the copy.
4. Check that `cmp zig-out/bin/psi <installed path>` finds no difference and that `psi --version` runs.
5. Report in one line where it was copied to and its version.
