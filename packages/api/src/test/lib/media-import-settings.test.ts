import {
    DEFAULT_MEDIA_IMPORT_SETTINGS,
    IMediaImportSettings,
    normaliseMediaImportSettings,
    normaliseMediaImportSource,
} from "api";

describe("media-import-settings", () => {

    test("returns the defaults when there is nothing stored", () => {
        expect(normaliseMediaImportSettings(undefined)).toEqual(DEFAULT_MEDIA_IMPORT_SETTINGS);
        expect(normaliseMediaImportSettings(null)).toEqual(DEFAULT_MEDIA_IMPORT_SETTINGS);
    });

    test("does not hand out the shared defaults object", () => {
        const settings = normaliseMediaImportSettings(undefined);
        settings.sources.push({ type: "device-album", albumId: "camera" });
        expect(DEFAULT_MEDIA_IMPORT_SETTINGS.sources).toEqual([]);
    });

    test("leaves valid settings untouched", () => {
        const stored: IMediaImportSettings = {
            enabled: true,
            sources: [
                { type: "folder", path: "/home/someone/Pictures", recurse: false },
                { type: "device-album", albumId: "camera-roll" },
            ],
        };

        expect(normaliseMediaImportSettings(stored)).toEqual(stored);
    });

    test("fills missing fields from the defaults", () => {
        const normalised = normaliseMediaImportSettings({ enabled: true });

        expect(normalised).toEqual({
            enabled: true,
            sources: [],
        });
    });

    test("replaces booleans that are not booleans", () => {
        const stored = { enabled: "yes" } as any;
        const normalised = normaliseMediaImportSettings(stored);

        expect(normalised.enabled).toBe(false);
    });

    test("drops malformed sources and keeps the good ones", () => {
        const stored = {
            sources: [
                { type: "folder", path: "/photos", recurse: true },
                { type: "folder" },
                { type: "folder", path: "" },
                { type: "device-album", albumId: "camera" },
                { type: "device-album" },
                { type: "carrier-pigeon", path: "/photos" },
                null,
                undefined,
            ],
        } as any;

        expect(normaliseMediaImportSettings(stored).sources).toEqual([
            { type: "folder", path: "/photos", recurse: true },
            { type: "device-album", albumId: "camera" },
        ]);
    });

    test("drops a sources field that is not a list", () => {
        const stored = { sources: "/photos" } as any;
        expect(normaliseMediaImportSettings(stored).sources).toEqual([]);
    });

    test("a folder source with no recurse flag recurses", () => {
        expect(normaliseMediaImportSource({ type: "folder", path: "/photos" }))
            .toEqual({ type: "folder", path: "/photos", recurse: true });
    });

    test("a folder source keeps an explicit recurse flag", () => {
        expect(normaliseMediaImportSource({ type: "folder", path: "/photos", recurse: false }))
            .toEqual({ type: "folder", path: "/photos", recurse: false });
    });

    test("an unrecognised source type is dropped", () => {
        expect(normaliseMediaImportSource({ type: "album", albumId: "camera" })).toBeUndefined();
        expect(normaliseMediaImportSource(undefined)).toBeUndefined();
        expect(normaliseMediaImportSource(null)).toBeUndefined();
    });
});
