Build psi and copy it to the path

/build-psi-cli-and-copy-to-path (build-psi-cli-and-copy-to-path.md) builds the psi CLI from this checkout and copies it over the psi on your PATH, so that running psi in any terminal uses the code as it is in this checkout.

It takes no arguments. It includes uncommitted changes, because it builds the files on the disk. The build is a debug build. If the build fails, the installed psi is left as it was.
