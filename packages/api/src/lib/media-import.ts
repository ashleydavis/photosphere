import {
    ALL_DEVICE_MEDIA_ALBUM_ID,
    IMediaImportSettings,
    IMediaImportSource,
    normaliseMediaImportSettings,
} from "./media-import-settings";

//
// What the app should do about media import on every platform, worked out from its settings alone.
//
// The decisions live here as plain functions so they can be unit tested, and the caller is left with the parts
// that need the app (creating the database, starting the task, asking for a permission the platform has).
//
// It lives in this package rather than in the frontend because the native background import asks for the same
// plan, through a worker task, and the worker cannot reach the frontend's React code. One planner answers both,
// so a background loop and the page cannot decide different things.
//

//
// Everything the mobile media import settings file holds.
//
// The settings themselves, the database they are imported into, and the pacing of the background
// loop. It is here rather than beside the file's TOML conversion because the WebView holds these
// values and cannot reach the code that opens the file, so the type has to sit in a package with no
// platform of its own.
//
export interface IMediaImportFile {
    // The settings media import runs with.
    settings: IMediaImportSettings;

    // The sandbox-relative path of the database media import writes to, or undefined when no
    // default database has been chosen yet.
    defaultDatabasePath: string | undefined;

    // The gap between background import passes, in milliseconds. Already resolved, so a file asking
    // for zero or a negative gap comes back holding the default.
    pauseBetweenRunsMs: number;
}

//
// How long the background import waits between passes when the settings file does not say.
//
// A pass reads its sources to the end and stops, so this is the gap before the next one starts. Long
// enough that a mobile is not scanning its library continuously, short enough that a photo taken now
// is backed up in the next minute or so.
//
export const DEFAULT_MEDIA_IMPORT_PAUSE_MS = 30000;

//
// The gap between background import passes, in milliseconds.
//
// Zero, a negative number, and anything that is not a finite number all fall back to the default.
// The value is read from a file the user may edit, and a gap of zero is a loop that starts a fresh
// pass the instant the last one ends, which on a mobile is a flat battery rather than a fast backup.
//
export function resolveMediaImportPauseMs(pauseMs: number | undefined): number {
    if (typeof pauseMs !== "number" || !Number.isFinite(pauseMs) || pauseMs <= 0) {
        return DEFAULT_MEDIA_IMPORT_PAUSE_MS;
    }
    return pauseMs;
}

//
// The folder the default private database is created in, inside the app sandbox.
//
// The same fixed name the desktop app uses, so a user with both sees the same database name and a
// support answer about one applies to the other.
//
export const DEFAULT_DATABASE_FOLDER_NAME = "photosphere-default";

//
// The whole device photo library, which is what is watched before the user chooses albums.
//
export const WHOLE_LIBRARY_SOURCES: IMediaImportSource[] = [
    { type: "device-album", albumId: ALL_DEVICE_MEDIA_ALBUM_ID },
];

//
// What the app should do about media import right now.
//
export interface IMediaImportPlan {
    // Whether the media import task should be running at all.
    shouldRun: boolean;

    // The sandbox-relative path of the database media import writes to.
    databasePath: string;

    // True when no default database has been chosen yet, so the path above is where a new one goes.
    isNewDefault: boolean;

    // The settings the task should run with.
    settings: IMediaImportSettings;
}

//
// Decides what the app should do about media import.
//
// When the user has switched media import on but named no albums, the whole photo library is
// watched. Running with no sources at all would import nothing while looking like it was working,
// which is the worst of both.
//
export function planMediaImport(
    storedSettings: IMediaImportSettings | undefined,
    defaultDatabasePath: string | undefined
): IMediaImportPlan {
    const settings = normaliseMediaImportSettings(storedSettings);

    if (settings.sources.length === 0) {
        settings.sources = WHOLE_LIBRARY_SOURCES;
    }

    const isNewDefault = defaultDatabasePath === undefined || defaultDatabasePath.length === 0;

    return {
        shouldRun: settings.enabled,
        databasePath: isNewDefault ? DEFAULT_DATABASE_FOLDER_NAME : defaultDatabasePath!,
        isNewDefault,
        settings,
    };
}
