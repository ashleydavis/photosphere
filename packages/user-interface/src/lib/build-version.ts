import type { IBuildMetadata } from "config";

//
// Formats the version and build metadata for display, such as "v0.0.9 | nightly | dev".
// A version that starts with a digit gets a "v" prefix.
//
export function formatBuildVersion(version: string, metadata: IBuildMetadata): string {
    const displayVersion = /^[0-9]/.test(version) ? `v${version}` : version;
    const buildType = metadata.isNightly ? "nightly" : "release";
    const buildMode = metadata.isDev ? "dev" : "release";
    return `${displayVersion} | ${buildType} | ${buildMode}`;
}
