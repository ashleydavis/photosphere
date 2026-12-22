//
// The version and build metadata of the app.
//

const std = @import("std");
const build_options = @import("build_options");

//
// The build metadata.
//
pub const IBuildMetadata = struct {
    // The commit the app was built from.
    commitHash: []const u8,

    // When the app was built.
    buildDate: []const u8,

    // True for nightly builds.
    isNightly: bool,

    // True for development builds.
    isDev: bool,
};

// Version is set by the CI build process. "dev" is used for local development.
pub const version = "dev";

// Build metadata is set by the CI build process. A local build keeps the checked-in commit "dev"
// and takes its commit and date from git through build_options instead.
const stampedBuildMetadata: IBuildMetadata = .{
    .commitHash = "dev",
    .buildDate = "development",
    .isNightly = false,
    .isDev = true,
};

//
// The build metadata the app reports: the stamped CI values when set, or the git values of the
// local build when the stamped commit is still the checked-in "dev".
//
pub const buildMetadata: IBuildMetadata = if (std.mem.eql(u8, stampedBuildMetadata.commitHash, "dev")) .{
    .commitHash = build_options.dev_commit_hash,
    .buildDate = build_options.dev_build_date,
    .isNightly = stampedBuildMetadata.isNightly,
    .isDev = stampedBuildMetadata.isDev,
} else stampedBuildMetadata;
