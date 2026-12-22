//
// The version and build metadata of the app.
//

//
// The build metadata.
//
export interface IBuildMetadata {
    // The commit the app was built from.
    commitHash: string;

    // When the app was built.
    buildDate: string;

    // True for nightly builds.
    isNightly: boolean;

    // True for development builds.
    isDev: boolean;
}

//
// The commit, date and build type the Vite build supplies for a local development build.
//
declare const __PHOTOSPHERE_BUILD_METADATA__: IBuildMetadata | undefined;

// Version is set by the CI build process. "dev" is used for local development.
export const version = "dev";

// Build metadata is set by the CI build process. A local build takes its commit and date from
// the Vite define when present.
const stampedBuildMetadata: IBuildMetadata = {
    commitHash: "dev",
    buildDate: "development",
    isNightly: false,
    isDev: true,
};

//
// The build metadata the app reports: the stamped CI values when set, or the metadata injected by
// the Vite build for a local development build.
//
export const buildMetadata: IBuildMetadata = stampedBuildMetadata.commitHash === "dev" && typeof __PHOTOSPHERE_BUILD_METADATA__ !== "undefined"
    ? __PHOTOSPHERE_BUILD_METADATA__
    : stampedBuildMetadata;
