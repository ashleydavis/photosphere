// Imported from the module rather than the package barrel: the barrel reaches Node-only code
// (serialization pulls in zlib), and this file is bundled for the browser as well.
import {
    IMediaImportSettings,
    IMediaImportSource,
    IRawMediaImportSettings,
    normaliseMediaImportSettings,
} from "api/src/lib/media-import-settings";
import { IConfig } from "../context/config-store-context";

//
// Reading and writing the media import settings through the generic config store.
//
// These are plain functions over IConfig rather than a hook, so the decisions they make (what the
// defaults are, which database is the default one, what happens when a second one is made default)
// can be unit tested. The React parts that call them stay thin.
//

//
// Config key holding whether media import is switched on.
//
export const MEDIA_IMPORT_ENABLED_KEY = "mediaImportEnabled";

//
// Config key holding the path of the database media import writes to.
//
export const DEFAULT_DATABASE_PATH_KEY = "defaultDatabasePath";

//
// Config key holding the list of places that are watched.
//
export const MEDIA_IMPORT_SOURCES_KEY = "mediaImportSources";

//
// Reads the media import settings, filling anything missing or malformed from the defaults.
//
export async function loadMediaImportSettings(config: IConfig): Promise<IMediaImportSettings> {
    const raw: IRawMediaImportSettings = {
        enabled: await config.get<boolean>(MEDIA_IMPORT_ENABLED_KEY),
        sources: await config.get<IMediaImportSource[]>(MEDIA_IMPORT_SOURCES_KEY),
    };
    return normaliseMediaImportSettings(raw);
}

//
// Writes the media import settings.
//
// Only the two the user can change are stored. The pacing and the poll interval are not settings
// the interface offers, so they stay at their defaults rather than being written out and then read
// back as if the user had chosen them.
//
export async function saveMediaImportSettings(config: IConfig, settings: IMediaImportSettings): Promise<void> {
    await config.set(MEDIA_IMPORT_ENABLED_KEY, settings.enabled);
    await config.set(MEDIA_IMPORT_SOURCES_KEY, settings.sources);
}

//
// The path of the database media import writes to, or undefined when there is not one yet.
//
export async function getDefaultDatabasePath(config: IConfig): Promise<string | undefined> {
    const path = await config.get<string>(DEFAULT_DATABASE_PATH_KEY);
    if (typeof path !== "string" || path.length === 0) {
        return undefined;
    }
    return path;
}

//
// Records which database media import writes to.
//
export async function setDefaultDatabasePath(config: IConfig, databasePath: string): Promise<void> {
    await config.set(DEFAULT_DATABASE_PATH_KEY, databasePath);
}
