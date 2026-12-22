import { formatBuildVersion } from "../../lib/build-version";

//
// The build metadata fields used by the format tests.
//
const RELEASE_METADATA = {
    commitHash: "0123456789abcdef",
    buildDate: "2026-12-23T09:30:00Z",
    isNightly: false,
    isDev: false,
};

const NIGHTLY_DEVELOPMENT_METADATA = {
    commitHash: "0123456789abcdef",
    buildDate: "2026-12-23T09:30:00Z",
    isNightly: true,
    isDev: true,
};

describe("formatBuildVersion", () => {

    test("adds a v prefix to a numeric version", () => {
        expect(formatBuildVersion("0.0.9", RELEASE_METADATA)).toBe("v0.0.9 | release | release");
    });

    test("shows the nightly and dev tags", () => {
        expect(formatBuildVersion("0.0.9", NIGHTLY_DEVELOPMENT_METADATA)).toBe("v0.0.9 | nightly | dev");
    });

    test("keeps the development version without a prefix", () => {
        expect(formatBuildVersion("dev", { ...RELEASE_METADATA, isDev: true })).toBe("dev | release | dev");
    });

    test("keeps a version that already starts with v", () => {
        expect(formatBuildVersion("v0.0.9", RELEASE_METADATA)).toBe("v0.0.9 | release | release");
    });
});
