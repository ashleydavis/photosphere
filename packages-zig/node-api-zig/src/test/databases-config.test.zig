const std = @import("std");
const node_api = @import("node-api-zig");
const node_utils = @import("node-utils-zig");
const utils = @import("utils-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const databases_config = node_api.databases_config;
const databases_config_format = node_api.databases_config_format;

//
// Points PHOTOSPHERE_CONFIG_DIR at a new empty directory and returns it.
//
fn useNewConfigDir(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    const dir = try temp_dirs.makeTempDir(allocator, io, "config");
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", dir);
    return dir;
}

//
// Writes databases.toml in the config dir.
//
fn writeToml(allocator: std.mem.Allocator, io: std.Io, configDir: []const u8, text: []const u8) !void {
    const filePath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(filePath);
    try test_files.writeFile(io, filePath, text);
}

//
// Reads databases.toml from the config dir.
//
fn readToml(allocator: std.mem.Allocator, io: std.Io, configDir: []const u8) ![]const u8 {
    const filePath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(filePath);
    return test_files.readFile(allocator, io, filePath);
}

//
// Writes the state file in the config dir. A fixture is written as YAML, because a test reads better as the document it names; the file
// itself is JSON, which is what the app reads.
//
fn writeState(allocator: std.mem.Allocator, io: std.Io, configDir: []const u8, text: []const u8) !void {
    var document = try node_utils.yaml.load(allocator, text);
    defer node_utils.yaml.deinit(allocator, &document);
    const json = try std.json.Stringify.valueAlloc(allocator, document, .{});
    defer allocator.free(json);
    const filePath = try std.fs.path.join(allocator, &.{ configDir, "state.json" });
    defer allocator.free(filePath);
    try test_files.writeFile(io, filePath, json);
}

//
// Reads the state file from the config dir.
//
fn readState(allocator: std.mem.Allocator, io: std.Io, configDir: []const u8) ![]const u8 {
    const filePath = try std.fs.path.join(allocator, &.{ configDir, "state.json" });
    defer allocator.free(filePath);
    return test_files.readFile(allocator, io, filePath);
}

//
// The path of the state file in the config dir, which is where the tests' environment puts it.
//
fn statePath(allocator: std.mem.Allocator) ![]const u8 {
    const config_dir = node_utils.process_env.getEnv("PHOTOSPHERE_CONFIG_DIR") orelse return error.ConfigDirMissing;
    return std.fs.path.join(allocator, &.{ config_dir, "state.json" });
}

//
// Frees the entries findDatabase and getRecentDatabases copy into the caller's allocator.
//
fn freeDatabaseEntries(allocator: std.mem.Allocator, entries: []const databases_config.IDatabaseEntry) void {
    const config = databases_config.IDatabasesConfig{ .databases = entries };
    databases_config.deinitDatabasesConfig(allocator, &config);
}

//
// Fails unless the state file holds the document the YAML text describes.
//
fn expectStateMatchesYaml(allocator: std.mem.Allocator, io: std.Io, configDir: []const u8, yamlText: []const u8) !void {
    var expected = try node_utils.yaml.load(allocator, yamlText);
    defer node_utils.yaml.deinit(allocator, &expected);
    const actualText = try readState(allocator, io, configDir);
    defer allocator.free(actualText);
    const actual = try std.json.parseFromSlice(std.json.Value, allocator, actualText, .{});
    defer actual.deinit();
    try std.testing.expect(jsonEqual(expected, actual.value));
}

//
// Deep equality of two JSON values, with objects compared by key whatever their order.
//
fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => a.bool == b.bool,
        .integer => a.integer == b.integer,
        .float => a.float == b.float,
        .number_string => std.mem.eql(u8, a.number_string, b.number_string),
        .string => std.mem.eql(u8, a.string, b.string),
        .array => blk: {
            if (a.array.items.len != b.array.items.len) break :blk false;
            for (a.array.items, b.array.items) |a_item, b_item| {
                if (!jsonEqual(a_item, b_item)) break :blk false;
            }
            break :blk true;
        },
        .object => blk: {
            if (a.object.count() != b.object.count()) break :blk false;
            var iterator = a.object.iterator();
            while (iterator.next()) |entry| {
                const b_value = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!jsonEqual(entry.value_ptr.*, b_value)) break :blk false;
            }
            break :blk true;
        },
    };
}

//
// The recents the state file holds, read straight from it without checking them against the database records.
//
fn recentNamesInState(allocator: std.mem.Allocator, io: std.Io) ![]const []const u8 {
    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    return databases_config.getRecentDatabaseNames(allocator, io, state_path);
}

test "the paths of databases.toml and state.json are joined and normalized as path.join does" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const unnormalized = try std.mem.concat(allocator, u8, &.{ configDir, "/./sub/..//" });
    defer allocator.free(unnormalized);
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", unnormalized);

    const expectedDatabases = try node_utils.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(expectedDatabases);
    const expectedState = try node_utils.path.join(allocator, &.{ configDir, "state.json" });
    defer allocator.free(expectedState);
    try std.testing.expect(std.mem.indexOf(u8, expectedDatabases, "..") == null);
    try node_api.databases_config.addDatabaseEntry(allocator, io, .{
        .name = "alpha",
        .description = "",
        .path = "/a",
    });
    try std.testing.expect(test_files.fileExists(io, expectedDatabases));
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    const actualStatePath = try statePath(allocator);
    defer allocator.free(actualStatePath);
    try std.testing.expectEqualStrings(expectedState, actualStatePath);
}

test "returns default config when no file exists" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    const config = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 0), config.databases.len);
    const missingTomlPath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(missingTomlPath);
    try std.testing.expect(!test_files.fileExists(io, missingTomlPath));
}

test "returns config from TOML when file exists" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");

    const config = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 1), config.databases.len);
    try std.testing.expectEqualStrings("/a", config.databases[0].path);
}

test "coerces missing databases to []" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "recent_database_names = [ \"alpha\" ]\n");

    const config = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 0), config.databases.len);
}

test "converts snake_case TOML fields to camelCase fields" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"test\"\ndescription = \"\"\npath = \"/a\"\ns3_key = \"myKey\"\nencryption_key = \"encKey\"\ngeocoding_key = \"geoKey\"\n");

    const config = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqualStrings("myKey", config.databases[0].s3Key.?);
    try std.testing.expectEqualStrings("encKey", config.databases[0].encryptionKey.?);
    try std.testing.expectEqualStrings("geoKey", config.databases[0].geocodingKey.?);
    try std.testing.expect(config.databases[0].origin == null);
}

test "reads the file without writing to it" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const text = "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n";
    try writeToml(allocator, io, configDir, text);

    const config = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 1), config.databases.len);
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(text, writtenToml);
}

test "an unrecognised key is ignored and still writes nothing" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const text = "recent_database_paths = [ \"/a\" ]\n\n[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n";
    try writeToml(allocator, io, configDir, text);

    const config = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 1), config.databases.len);
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(text, writtenToml);
}

//
// Parses a TOML text into the object tomlToDatabasesConfig takes.
//
fn parseToml(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    return node_utils.toml.parse(allocator, text);
}

test "converts snake_case fields to camelCase" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    var parsed = try parseToml(allocator, "[[databases]]\nname = \"test\"\ndescription = \"\"\npath = \"/a\"\ns3_key = \"myKey\"\nencryption_key = \"encKey\"\ngeocoding_key = \"geoKey\"\n");
    defer node_utils.toml.deinit(allocator, &parsed);
    const config = try databases_config.tomlToDatabasesConfig(allocator, parsed.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqualStrings("myKey", config.databases[0].s3Key.?);
    try std.testing.expectEqualStrings("encKey", config.databases[0].encryptionKey.?);
    try std.testing.expectEqualStrings("geoKey", config.databases[0].geocodingKey.?);
}

test "coerces missing lists to empty ones" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    var parsed = try parseToml(allocator, "");
    defer node_utils.toml.deinit(allocator, &parsed);
    const config = try databases_config.tomlToDatabasesConfig(allocator, parsed.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 0), config.databases.len);
}

test "coerces lists that are not arrays to empty ones" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    // A hand-edited file can put a table where the list belongs. `[databases]` written as a TOML
    // table parses to an object, which reads as an empty databases list.
    var parsed = try parseToml(allocator, "[databases]\n");
    defer node_utils.toml.deinit(allocator, &parsed);
    const config = try databases_config.tomlToDatabasesConfig(allocator, parsed.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 0), config.databases.len);
}

test "returns the databases array from config" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/b\"\n");

    const result = try databases_config.getDatabases(allocator, io);
    defer freeDatabaseEntries(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("/a", result[0].path);
    try std.testing.expectEqualStrings("/b", result[1].path);
}


test "loadDatabasesConfig reads a databases.toml as the desktop app writes it" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    // The config that is written: every optional field on the first entry, none on
    // the second, and strings that TOML has to escape.
    const configJson =
        \\{"databases":[{"name":"Photos \"main\"","description":"My photos","path":"/home/me/photos","origin":"s3:bucket:/x","s3Key":"s3-creds","encryptionKey":"enc","geocodingKey":"geo"},{"name":"b","description":"","path":"C:\\data\\b"}]}
    ;

    // The file it writes holds `{ databases }` with each entry's keys in a fixed order, each as a
    // `[[databases]]` block separated by a blank line, with every string written as JSON writes it.
    try writeToml(allocator, io, configDir,
        \\[[databases]]
        \\name = "Photos \"main\""
        \\description = "My photos"
        \\path = "/home/me/photos"
        \\origin = "s3:bucket:/x"
        \\s3_key = "s3-creds"
        \\encryption_key = "enc"
        \\geocoding_key = "geo"
        \\
        \\[[databases]]
        \\name = "b"
        \\description = ""
        \\path = "C:\\data\\b"
        \\
    );

    // loadDatabasesConfig reads back the config that was written.
    const loaded = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &loaded);
    const loadedJson = try std.json.Stringify.valueAlloc(allocator, loaded, .{
        .emit_null_optional_fields = false,
    });
    defer allocator.free(loadedJson);
    try std.testing.expectEqualStrings(configJson, loadedJson);
}

test "converts camelCase fields to snake_case" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const entry: databases_config.IDatabaseEntry = .{
        .name = "test",
        .description = "",
        .path = "/a",
        .s3Key = "myKey",
        .encryptionKey = "encKey",
        .geocodingKey = "geoKey",
    };

    var toml = try databases_config.databasesConfigToToml(allocator, .{
        .databases = &.{entry},
    });
    defer test_environment.freeBuiltContainers(allocator, &toml);

    const tomlEntry = toml.object.get("databases").?.array.items[0].object;
    try std.testing.expectEqualStrings("myKey", tomlEntry.get("s3_key").?.string);
    try std.testing.expectEqualStrings("encKey", tomlEntry.get("encryption_key").?.string);
    try std.testing.expectEqualStrings("geoKey", tomlEntry.get("geocoding_key").?.string);
    try std.testing.expect(tomlEntry.get("s3Key") == null);
    try std.testing.expectEqual(@as(usize, 1), toml.object.count());
}

test "round trips a config through TOML and back unchanged" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const original: databases_config.IDatabasesConfig = .{
        .databases = &.{
            .{
                .name = "alpha",
                .description = "",
                .path = "/a",
            },
            .{
                .name = "beta",
                .description = "",
                .path = "/b",
            },
        },
    };

    var toml = try databases_config.databasesConfigToToml(allocator, original);
    defer test_environment.freeBuiltContainers(allocator, &toml);
    const roundTripped = try databases_config.tomlToDatabasesConfig(allocator, toml.object);
    defer databases_config.deinitDatabasesConfig(allocator, &roundTripped);

    const originalJson = try configAsJson(allocator, original);
    defer allocator.free(originalJson);
    const roundTrippedJson = try configAsJson(allocator, roundTripped);
    defer allocator.free(roundTrippedJson);
    try std.testing.expectEqualStrings(originalJson, roundTrippedJson);
}

//
// The config as JSON.
//
fn configAsJson(allocator: std.mem.Allocator, config: databases_config.IDatabasesConfig) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, config, .{
        .emit_null_optional_fields = false,
    });
}

test "matches regardless of case" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    try std.testing.expect(databases_config.namesMatch("Alpha", "alpha"));
    try std.testing.expect(databases_config.namesMatch("ALPHA", "alpha"));
}

test "does not match different names" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    try std.testing.expect(!databases_config.namesMatch("alpha", "beta"));
    try std.testing.expect(!databases_config.namesMatch("alpha", "alpha2"));
}

//
// A mutator for the updateDatabasesConfig tests: records the config it is handed and returns `result`, or the config
// it was handed when `result` is null, or throws when `fail` is set.
//
const RecordingMutator = struct {
    // How many databases the config the mutator was handed held.
    seenCount: usize = 0,

    // The first name the config the mutator was handed held, copied because the update frees the config, or null when
    // it held none. The test frees it.
    seenFirstName: ?[]const u8 = null,

    // What the mutator returns, or null to return what it was handed.
    result: ?databases_config.IDatabasesConfig = null,

    // True to throw instead of returning.
    fail: bool = false,

    //
    // Records what the config held and returns the result.
    //
    pub fn run(self: *RecordingMutator, allocator: std.mem.Allocator, config: databases_config.IDatabasesConfig) !databases_config.IDatabasesConfig {
        if (self.seenFirstName) |firstName| {
            allocator.free(firstName);
        }
        self.seenFirstName = null;
        self.seenCount = config.databases.len;
        if (config.databases.len > 0) {
            self.seenFirstName = try allocator.dupe(u8, config.databases[0].name);
        }
        if (self.fail) {
            return utils.errors.throwError("no", .{});
        }
        return self.result orelse config;
    }
};

test "hands the mutator the current contents of the file" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");
    var mutator: RecordingMutator = .{};

    try databases_config.updateDatabasesConfig(allocator, io, &mutator);
    defer if (mutator.seenFirstName) |firstName| allocator.free(firstName);

    try std.testing.expectEqual(@as(usize, 1), mutator.seenCount);
    try std.testing.expectEqualStrings("alpha", mutator.seenFirstName.?);
}

test "hands the mutator an empty config when the file does not exist" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    var mutator: RecordingMutator = .{};

    try databases_config.updateDatabasesConfig(allocator, io, &mutator);

    try std.testing.expectEqual(@as(usize, 0), mutator.seenCount);
}

test "writes what the mutator returns, converted to TOML" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "databases = []\n");
    // The update takes ownership of the list the mutator returns, so it is allocated rather than a literal.
    const resultDatabases = try allocator.alloc(databases_config.IDatabaseEntry, 1);
    resultDatabases[0] = .{
        .name = "alpha",
        .description = "",
        .path = "/a",
    };
    var mutator: RecordingMutator = .{
        .result = .{
            .databases = resultDatabases,
        },
    };

    try databases_config.updateDatabasesConfig(allocator, io, &mutator);

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqualStrings("/a", written.databases[0].path);
}

test "lets a throwing mutator through, writing nothing" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const text = "databases = []\n";
    try writeToml(allocator, io, configDir, text);
    var mutator: RecordingMutator = .{
        .fail = true,
    };

    try std.testing.expectError(error.Thrown, databases_config.updateDatabasesConfig(allocator, io, &mutator));

    try std.testing.expectEqualStrings("no", utils.errors.lastErrorMessage());
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(text, writtenToml);
}

test "returns undefined when no entry matches" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");

    try std.testing.expect((try databases_config.findDatabase(allocator, io, "beta")) == null);
}

test "returns entry on case-insensitive match" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"Alpha\"\ndescription = \"\"\npath = \"/a\"\n");

    const result = try databases_config.findDatabase(allocator, io, "ALPHA");
    defer {
        if (result) |entry| {
            allocator.free(entry.name);
            allocator.free(entry.description);
            allocator.free(entry.path);
            if (entry.origin) |origin| allocator.free(origin);
            if (entry.s3Key) |s3Key| allocator.free(s3Key);
            if (entry.encryptionKey) |encryptionKey| allocator.free(encryptionKey);
            if (entry.geocodingKey) |geocodingKey| allocator.free(geocodingKey);
        }
    }

    try std.testing.expectEqualStrings("Alpha", result.?.name);
}

test "appends entry and saves" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");

    try databases_config.addDatabaseEntry(allocator, io, .{
        .name = "beta",
        .description = "",
        .path = "/b",
    });

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqual(@as(usize, 2), written.databases.len);
    try std.testing.expectEqualStrings("/b", written.databases[1].path);
}

test "throws on case-insensitive name collision" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const text = "[[databases]]\nname = \"Alpha\"\ndescription = \"\"\npath = \"/a\"\n";
    try writeToml(allocator, io, configDir, text);

    try std.testing.expectError(error.Thrown, databases_config.addDatabaseEntry(allocator, io, .{
        .name = "ALPHA",
        .description = "",
        .path = "/b",
    }));

    try std.testing.expectEqualStrings("A database named \"ALPHA\" already exists.", utils.errors.lastErrorMessage());
    // The mutator throws inside the lock, so nothing is written.
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(text, writtenToml);
}

test "replaces matched entry by originalName and saves" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.updateDatabaseEntry(allocator, io, state_path, "alpha", .{
        .name = "alpha",
        .description = "changed",
        .path = "/a",
    });

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqualStrings("changed", written.databases[0].description);
}

test "rewrites the matching recent slot when renaming" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"beta\"\ndescription = \"\"\npath = \"/b\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - beta\n    - alpha\n  last_opened_path: /a\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.updateDatabaseEntry(allocator, io, state_path, "alpha", .{
        .name = "gamma",
        .description = "",
        .path = "/a",
    });

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqualStrings("gamma", written.databases[0].name);
    try expectStateMatchesYaml(allocator, io, configDir, "databases:\n  recent_names:\n    - beta\n    - gamma\n  last_opened_path: /a\n");
    const recentPath = try statePath(allocator);
    defer allocator.free(recentPath);
    const recent = try databases_config.getRecentDatabases(allocator, io, recentPath);
    defer freeDatabaseEntries(allocator, recent);
    try std.testing.expectEqual(@as(usize, 2), recent.len);
    try std.testing.expectEqualStrings("gamma", recent[1].name);
}

test "an edit that keeps the name leaves state.json unwritten" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.updateDatabaseEntry(allocator, io, state_path, "alpha", .{
        .name = "ALPHA",
        .description = "changed",
        .path = "/a",
    });

    const unwrittenStatePath = try std.fs.path.join(allocator, &.{ configDir, "state.json" });
    defer allocator.free(unwrittenStatePath);
    try std.testing.expect(!test_files.fileExists(io, unwrittenStatePath));
}

test "throws when rename collides with another entry" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const text = "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"beta\"\ndescription = \"\"\npath = \"/b\"\n";
    try writeToml(allocator, io, configDir, text);

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try std.testing.expectError(error.Thrown, databases_config.updateDatabaseEntry(allocator, io, state_path, "alpha", .{
        .name = "BETA",
        .description = "",
        .path = "/a",
    }));

    try std.testing.expectEqualStrings("A database named \"BETA\" already exists.", utils.errors.lastErrorMessage());
    // The mutator throws inside the lock, so nothing is written.
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(text, writtenToml);
}

test "throws when no entry matches originalName" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "databases = []\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try std.testing.expectError(error.Thrown, databases_config.updateDatabaseEntry(allocator, io, state_path, "missing", .{
        .name = "missing",
        .description = "",
        .path = "/x",
    }));

    try std.testing.expectEqualStrings("No database named \"missing\" found.", utils.errors.lastErrorMessage());
}

test "removes only the first matching entry by name and saves" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"dup\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"dup\"\ndescription = \"\"\npath = \"/b\"\n\n[[databases]]\nname = \"unique\"\ndescription = \"\"\npath = \"/c\"\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.removeDatabaseEntry(allocator, io, state_path, "dup");

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqual(@as(usize, 2), written.databases.len);
    try std.testing.expectEqualStrings("/b", written.databases[0].path);
    try std.testing.expectEqualStrings("/c", written.databases[1].path);
}

test "also removes the name from recents" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"beta\"\ndescription = \"\"\npath = \"/b\"\n");
    try writeState(allocator, io, configDir, "gallery:\n  sort: date\ndatabases:\n  recent_names:\n    - ALPHA\n    - beta\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.removeDatabaseEntry(allocator, io, state_path, "alpha");

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqual(@as(usize, 1), written.databases.len);
    try expectStateMatchesYaml(allocator, io, configDir, "gallery:\n  sort: date\ndatabases:\n  recent_names:\n    - beta\n");
}

test "idempotent when name not found and recents already clean" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.removeDatabaseEntry(allocator, io, state_path, "missing");

    // Nothing to remove, so the contents come back unchanged.
    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqual(@as(usize, 1), written.databases.len);
    try expectStateMatchesYaml(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");
}

test "removing a database whose record has already gone still drops it from the recents" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - gone\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.removeDatabaseEntry(allocator, io, state_path, "gone");

    const recentNames = try recentNamesInState(allocator, io);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 1), recentNames.len);
    try std.testing.expectEqualStrings("alpha", recentNames[0]);
}

test "addDatabaseEntry writes databases.toml as the desktop app writes it" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"b\"\ndescription = \"\"\npath = \"C:\\\\data\\\\b\"\n");

    try databases_config.addDatabaseEntry(allocator, io, .{
        .name = "Photos \"main\"",
        .description = "My photos",
        .path = "/home/me/photos",
        .origin = "s3:bucket:/x",
        .s3Key = "s3-creds",
        .encryptionKey = "enc",
        .geocodingKey = "geo",
    });

    // What addDatabaseEntry writes for the same file and entry: each entry as a `[[databases]]` block,
    // in a fixed key order, as the only content of the file.
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(
        \\[[databases]]
        \\name = "b"
        \\description = ""
        \\path = "C:\\data\\b"
        \\
        \\[[databases]]
        \\name = "Photos \"main\""
        \\description = "My photos"
        \\path = "/home/me/photos"
        \\origin = "s3:bucket:/x"
        \\s3_key = "s3-creds"
        \\encryption_key = "enc"
        \\geocoding_key = "geo"
        \\
    , writtenToml);
}

//
// tomlEntryToDatabaseEntry reads a TOML entry object into the in-memory entry type. The three keys it always copies
// read as "" when they are absent or are not text, and each optional key is carried over only when it is text.
//
test "tomlEntryToDatabaseEntry carries the three required keys and the optional ones that are there" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    const fullParsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"name":"Photos","description":"My photos","path":"/a","origin":"s3:bucket:/x","s3_key":"s3","encryption_key":"enc","geocoding_key":"geo"}
    , .{});
    defer fullParsed.deinit();
    const full = databases_config_format.tomlEntryToDatabaseEntry(fullParsed.value);
    try std.testing.expectEqualStrings("Photos", full.name);
    try std.testing.expectEqualStrings("My photos", full.description);
    try std.testing.expectEqualStrings("/a", full.path);
    try std.testing.expectEqualStrings("s3:bucket:/x", full.origin.?);
    try std.testing.expectEqualStrings("s3", full.s3Key.?);
    try std.testing.expectEqualStrings("enc", full.encryptionKey.?);
    try std.testing.expectEqualStrings("geo", full.geocodingKey.?);

    const bareParsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"name":"Photos","description":"","path":"/a"}
    , .{});
    defer bareParsed.deinit();
    const bare = databases_config_format.tomlEntryToDatabaseEntry(bareParsed.value);
    try std.testing.expectEqualStrings("Photos", bare.name);
    try std.testing.expectEqualStrings("", bare.description);
    try std.testing.expect(bare.origin == null);
    try std.testing.expect(bare.s3Key == null);
    try std.testing.expect(bare.encryptionKey == null);
    try std.testing.expect(bare.geocodingKey == null);
}

//
// The optional keys are carried only when they are text, and an entry that is not an object at all reads as one with
// every key empty.
//
test "tomlEntryToDatabaseEntry drops an optional key that is not text, and reads a non-object entry as all empty" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    const withNumberParsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"name":"Photos","description":"","path":"/a","origin":7}
    , .{});
    defer withNumberParsed.deinit();
    const withNumber = databases_config_format.tomlEntryToDatabaseEntry(withNumberParsed.value);
    try std.testing.expect(withNumber.origin == null);

    const notAnObject = databases_config_format.tomlEntryToDatabaseEntry(.null);
    try std.testing.expectEqualStrings("", notAnObject.name);
    try std.testing.expectEqualStrings("", notAnObject.description);
    try std.testing.expectEqualStrings("", notAnObject.path);
    try std.testing.expect(notAnObject.origin == null);
}

//
// databaseEntryToToml writes the three keys it always has and each optional key only when the entry has one, in the
// order tomlEntryToDatabaseEntry reads them back.
//
test "databaseEntryToToml leaves out every optional key the entry does not have" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    var bare = try databases_config_format.databaseEntryToToml(allocator, .{
        .name = "Photos",
        .description = "",
        .path = "/a",
    });
    defer test_environment.freeBuiltContainers(allocator, &bare);
    const bareJson = try std.json.Stringify.valueAlloc(allocator, bare, .{});
    defer allocator.free(bareJson);
    try std.testing.expectEqualStrings(
        \\{"name":"Photos","description":"","path":"/a"}
    , bareJson);

    var full = try databases_config_format.databaseEntryToToml(allocator, .{
        .name = "Photos",
        .description = "My photos",
        .path = "/a",
        .origin = "s3:bucket:/x",
        .s3Key = "s3",
        .encryptionKey = "enc",
        .geocodingKey = "geo",
    });
    defer test_environment.freeBuiltContainers(allocator, &full);
    const fullJson = try std.json.Stringify.valueAlloc(allocator, full, .{});
    defer allocator.free(fullJson);
    try std.testing.expectEqualStrings(
        \\{"name":"Photos","description":"My photos","path":"/a","origin":"s3:bucket:/x","s3_key":"s3","encryption_key":"enc","geocoding_key":"geo"}
    , fullJson);

    // Reading it back gives the same entry, so the two conversions are inverses.
    const roundTripped = databases_config_format.tomlEntryToDatabaseEntry(full);
    try std.testing.expectEqualStrings("Photos", roundTripped.name);
    try std.testing.expectEqualStrings("My photos", roundTripped.description);
    try std.testing.expectEqualStrings("/a", roundTripped.path);
    try std.testing.expectEqualStrings("s3:bucket:/x", roundTripped.origin.?);
    try std.testing.expectEqualStrings("s3", roundTripped.s3Key.?);
    try std.testing.expectEqualStrings("enc", roundTripped.encryptionKey.?);
    try std.testing.expectEqualStrings("geo", roundTripped.geocodingKey.?);
}

//
// The databases.toml every recents test below starts from: alpha at /a and beta at /b.
//
const ALPHA_AND_BETA_TOML = "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"beta\"\ndescription = \"\"\npath = \"/b\"\n";

test "getRecentDatabases returns the entries named by the recents in recents order and drops names that match no entry" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - BETA\n    - gone\n    - alpha\n");

    const recentPath = try statePath(allocator);
    defer allocator.free(recentPath);
    const recent = try databases_config.getRecentDatabases(allocator, io, recentPath);
    defer freeDatabaseEntries(allocator, recent);

    try std.testing.expectEqual(@as(usize, 2), recent.len);
    try std.testing.expectEqualStrings("/b", recent[0].path);
    try std.testing.expectEqualStrings("/a", recent[1].path);

    // The dropped name is dropped on reading only: state.json still holds it.
    const namesPath = try statePath(allocator);
    defer allocator.free(namesPath);
    const recentNames = try databases_config.getRecentDatabaseNames(allocator, io, namesPath);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 3), recentNames.len);
}

test "getRecentDatabases returns at most MAX_RECENT_DATABASES entries" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"d1\"\ndescription = \"\"\npath = \"/1\"\n\n[[databases]]\nname = \"d2\"\ndescription = \"\"\npath = \"/2\"\n\n[[databases]]\nname = \"d3\"\ndescription = \"\"\npath = \"/3\"\n\n[[databases]]\nname = \"d4\"\ndescription = \"\"\npath = \"/4\"\n\n[[databases]]\nname = \"d5\"\ndescription = \"\"\npath = \"/5\"\n\n[[databases]]\nname = \"d6\"\ndescription = \"\"\npath = \"/6\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names: [d1, d2, d3, d4, d5, d6]\n");

    const recentPath = try statePath(allocator);
    defer allocator.free(recentPath);
    const recent = try databases_config.getRecentDatabases(allocator, io, recentPath);
    defer freeDatabaseEntries(allocator, recent);

    try std.testing.expectEqual(@as(usize, databases_config.MAX_RECENT_DATABASES), recent.len);
    try std.testing.expectEqualStrings("/1", recent[0].path);
    try std.testing.expectEqualStrings("/5", recent[4].path);
}

test "getRecentDatabases returns nothing when there is no file" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    const recentPath = try statePath(allocator);
    defer allocator.free(recentPath);
    const recent = try databases_config.getRecentDatabases(allocator, io, recentPath);
    defer freeDatabaseEntries(allocator, recent);

    try std.testing.expectEqual(@as(usize, 0), recent.len);
}

test "the recents are read from state.json, not from databases.toml" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "recent_database_names = [ \"alpha\" ]\nlast_database = \"/a\"\n\n" ++ ALPHA_AND_BETA_TOML);

    const recentPath = try statePath(allocator);
    defer allocator.free(recentPath);
    const recent = try databases_config.getRecentDatabases(allocator, io, recentPath);
    defer freeDatabaseEntries(allocator, recent);
    try std.testing.expectEqual(@as(usize, 0), recent.len);
    try std.testing.expect((try databases_config.getLastDatabase(allocator, io, recentPath)) == null);
}

test "removeRecentDatabaseName removes only the name from the recents and keeps the entry" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n    - beta\n  last_opened_path: /b\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.removeRecentDatabaseName(allocator, io, state_path, "ALPHA");

    const written = try databases_config.loadDatabasesConfig(allocator, io);
    defer databases_config.deinitDatabasesConfig(allocator, &written);
    try std.testing.expectEqual(@as(usize, 2), written.databases.len);
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(ALPHA_AND_BETA_TOML, writtenToml);
    try expectStateMatchesYaml(allocator, io, configDir, "databases:\n  recent_names:\n    - beta\n  last_opened_path: /b\n");
}

test "removeRecentDatabaseName leaves the recents alone when the name is not there" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.removeRecentDatabaseName(allocator, io, state_path, "missing");

    const recentNames = try recentNamesInState(allocator, io);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 1), recentNames.len);
    try std.testing.expectEqualStrings("alpha", recentNames[0]);
}

test "markDatabaseOpened moves the entry's own name to the front without repeating it" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"Alpha\"\ndescription = \"\"\npath = \"/a\"\n\n[[databases]]\nname = \"beta\"\ndescription = \"\"\npath = \"/b\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n    - beta\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.markDatabaseOpened(allocator, io, state_path, "BETA");
    try databases_config.markDatabaseOpened(allocator, io, state_path, "alpha");

    const recentNames = try recentNamesInState(allocator, io);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 2), recentNames.len);
    try std.testing.expectEqualStrings("Alpha", recentNames[0]);
    try std.testing.expectEqualStrings("beta", recentNames[1]);
}

test "markDatabaseOpened keeps at most MAX_RECENT_DATABASES names, dropping the oldest" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"d1\"\ndescription = \"\"\npath = \"/1\"\n\n[[databases]]\nname = \"d2\"\ndescription = \"\"\npath = \"/2\"\n\n[[databases]]\nname = \"d3\"\ndescription = \"\"\npath = \"/3\"\n\n[[databases]]\nname = \"d4\"\ndescription = \"\"\npath = \"/4\"\n\n[[databases]]\nname = \"d5\"\ndescription = \"\"\npath = \"/5\"\n\n[[databases]]\nname = \"d6\"\ndescription = \"\"\npath = \"/6\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names: [d1, d2, d3, d4, d5]\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.markDatabaseOpened(allocator, io, state_path, "d6");

    const recentNames = try recentNamesInState(allocator, io);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 5), recentNames.len);
    try std.testing.expectEqualStrings("d6", recentNames[0]);
    try std.testing.expectEqualStrings("d4", recentNames[4]);
}

test "markDatabaseOpened does nothing when no entry matches" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.markDatabaseOpened(allocator, io, state_path, "missing");

    try expectStateMatchesYaml(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");
}

test "markDatabaseOpened leaves the rest of state.json as it was" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "searches:\n  recent:\n    - dogs\nnews:\n  shown_news_ids:\n    - n1\nui:\n  sidebar-collapsed: true\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.markDatabaseOpened(allocator, io, state_path, "alpha");

    try expectStateMatchesYaml(allocator, io, configDir, "searches:\n  recent:\n    - dogs\nnews:\n  shown_news_ids:\n    - n1\ndatabases:\n  recent_names:\n    - alpha\nui:\n  sidebar-collapsed: true\n");
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(ALPHA_AND_BETA_TOML, writtenToml);
}

test "getLastDatabase is null when none is recorded and the path when one is" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try std.testing.expect((try databases_config.getLastDatabase(allocator, io, state_path)) == null);
    try writeState(allocator, io, configDir, "databases:\n  last_opened_path: /some/db\n");

    const last = try databases_config.getLastDatabase(allocator, io, state_path);
    defer if (last) |lastPath| allocator.free(lastPath);

    try std.testing.expectEqualStrings("/some/db", last.?);
}

test "setLastDatabase records the path in state.json, carries the recents through, and null clears it" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.setLastDatabase(allocator, io, state_path, "/a");

    try expectStateMatchesYaml(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n  last_opened_path: /a\n");
    const lastAfterSet = try databases_config.getLastDatabase(allocator, io, state_path);
    defer if (lastAfterSet) |lastPath| allocator.free(lastPath);
    try std.testing.expectEqualStrings("/a", lastAfterSet.?);
    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(ALPHA_AND_BETA_TOML, writtenToml);

    try databases_config.setLastDatabase(allocator, io, state_path, null);

    // An empty string would send the app looking for a database at an empty path, where an absent key is what
    // "the last database was closed" means on disk.
    try expectStateMatchesYaml(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");
    try std.testing.expect((try databases_config.getLastDatabase(allocator, io, state_path)) == null);
}

test "clearing the last database when it is the only thing in the section leaves no empty section" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeState(allocator, io, configDir, "gallery:\n  sort: date\ndatabases:\n  last_opened_path: /a\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.setLastDatabase(allocator, io, state_path, null);

    try expectStateMatchesYaml(allocator, io, configDir, "gallery:\n  sort: date\n");
}

test "the last database survives every other edit to either file" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, "[[databases]]\nname = \"alpha\"\ndescription = \"\"\npath = \"/a\"\n");
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n  last_opened_path: /a\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.addDatabaseEntry(allocator, io, .{
        .name = "beta",
        .description = "",
        .path = "/b",
    });
    const lastAfterAdd = (try databases_config.getLastDatabase(allocator, io, state_path)).?;
    defer allocator.free(lastAfterAdd);
    try std.testing.expectEqualStrings("/a", lastAfterAdd);

    try databases_config.updateDatabaseEntry(allocator, io, state_path, "beta", .{
        .name = "gamma",
        .description = "",
        .path = "/b",
    });
    const lastAfterUpdate = (try databases_config.getLastDatabase(allocator, io, state_path)).?;
    defer allocator.free(lastAfterUpdate);
    try std.testing.expectEqualStrings("/a", lastAfterUpdate);

    try databases_config.markDatabaseOpened(allocator, io, state_path, "gamma");
    const lastAfterOpen = (try databases_config.getLastDatabase(allocator, io, state_path)).?;
    defer allocator.free(lastAfterOpen);
    try std.testing.expectEqualStrings("/a", lastAfterOpen);

    try databases_config.removeRecentDatabaseName(allocator, io, state_path, "alpha");
    const lastAfterRemoveRecent = (try databases_config.getLastDatabase(allocator, io, state_path)).?;
    defer allocator.free(lastAfterRemoveRecent);
    try std.testing.expectEqualStrings("/a", lastAfterRemoveRecent);

    try databases_config.removeDatabaseEntry(allocator, io, state_path, "gamma");
    const lastAfterRemoveEntry = (try databases_config.getLastDatabase(allocator, io, state_path)).?;
    defer allocator.free(lastAfterRemoveEntry);
    try std.testing.expectEqualStrings("/a", lastAfterRemoveEntry);
    const recentNames = try recentNamesInState(allocator, io);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 0), recentNames.len);
}

test "the last opened database is undefined when state.json names none" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try std.testing.expect((try databases_config.getLastDatabase(allocator, io, state_path)) == null);
}

test "setting the last opened database leaves the databases and recents lists exactly as they were" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - beta\n    - alpha\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try databases_config.setLastDatabase(allocator, io, state_path, "/b");

    const writtenToml = try readToml(allocator, io, configDir);
    defer allocator.free(writtenToml);
    try std.testing.expectEqualStrings(ALPHA_AND_BETA_TOML, writtenToml);
    const recentNames = try recentNamesInState(allocator, io);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 2), recentNames.len);
    try std.testing.expectEqualStrings("beta", recentNames[0]);
    try std.testing.expectEqualStrings("alpha", recentNames[1]);
}

test "the last opened database is undefined when there is no file at all" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try std.testing.expect((try databases_config.getLastDatabase(allocator, io, state_path)) == null);
}

test "a write of the interface's own state keeps the recents and the last database" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try useNewConfigDir(allocator, io);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try writeToml(allocator, io, configDir, ALPHA_AND_BETA_TOML);
    try writeState(allocator, io, configDir, "databases:\n  recent_names:\n    - alpha\n  last_opened_path: /a\n");

    const state_path = try statePath(allocator);
    defer allocator.free(state_path);
    try node_api.app_state.updateLastFolder(allocator, io, state_path, "/photos");

    const recentPath = try statePath(allocator);
    defer allocator.free(recentPath);
    const recent = try databases_config.getRecentDatabases(allocator, io, recentPath);
    defer freeDatabaseEntries(allocator, recent);
    try std.testing.expectEqualStrings("alpha", recent[0].name);
    const last = (try databases_config.getLastDatabase(allocator, io, state_path)).?;
    defer allocator.free(last);
    try std.testing.expectEqualStrings("/a", last);
}

test "names match case-insensitively" {
    try std.testing.expect(databases_config.namesMatch("Photos", "photos"));
    try std.testing.expect(!databases_config.namesMatch("photos", "photos-2"));
}

test "the TOML object becomes entries with every field copied" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"databases\":[{\"name\":\"db1\",\"description\":\"first\",\"path\":\"/tmp/db1\",\"origin\":\"s3:bucket/db1\",\"s3_key\":\"s3\",\"encryption_key\":\"enc\",\"geocoding_key\":\"geo\"},{\"name\":\"db2\",\"description\":\"\",\"path\":\"/tmp/db2\"}]}", .{});
    defer parsed.deinit();

    var config = try databases_config.tomlToDatabasesConfig(allocator, parsed.value.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    try std.testing.expectEqual(@as(usize, 2), config.databases.len);
    const first = config.databases[0];
    try std.testing.expectEqualStrings("db1", first.name);
    try std.testing.expectEqualStrings("first", first.description);
    try std.testing.expectEqualStrings("/tmp/db1", first.path);
    try std.testing.expectEqualStrings("s3:bucket/db1", first.origin.?);
    try std.testing.expectEqualStrings("s3", first.s3Key.?);
    try std.testing.expectEqualStrings("enc", first.encryptionKey.?);
    try std.testing.expectEqualStrings("geo", first.geocodingKey.?);
    try std.testing.expect(config.databases[1].origin == null);
}

test "a TOML object with no databases list is an empty config" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    defer parsed.deinit();

    var config = try databases_config.tomlToDatabasesConfig(allocator, parsed.value.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);
    try std.testing.expectEqual(@as(usize, 0), config.databases.len);

    var notAnArrayParsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"databases\":\"no\"}", .{});
    defer notAnArrayParsed.deinit();
    var other = try databases_config.tomlToDatabasesConfig(allocator, notAnArrayParsed.value.object);
    defer databases_config.deinitDatabasesConfig(allocator, &other);
    try std.testing.expectEqual(@as(usize, 0), other.databases.len);
}

test "an entry that is not an object is read as empty fields" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"databases\":[7]}", .{});
    defer parsed.deinit();

    var config = try databases_config.tomlToDatabasesConfig(allocator, parsed.value.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);
    try std.testing.expectEqual(@as(usize, 1), config.databases.len);
    try std.testing.expectEqualStrings("", config.databases[0].name);
    try std.testing.expectEqualStrings("", config.databases[0].path);
}

test "the entries become the TOML object and read back the same" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"databases\":[{\"name\":\"db1\",\"description\":\"first\",\"path\":\"/tmp/db1\",\"s3_key\":\"s3\"}]}", .{});
    defer parsed.deinit();

    var config = try databases_config.tomlToDatabasesConfig(allocator, parsed.value.object);
    defer databases_config.deinitDatabasesConfig(allocator, &config);

    var asToml = try databases_config.databasesConfigToToml(allocator, config);
    defer test_environment.freeBuiltContainers(allocator, &asToml);
    var roundTripped = try databases_config.tomlToDatabasesConfig(allocator, asToml.object);
    defer databases_config.deinitDatabasesConfig(allocator, &roundTripped);

    try std.testing.expectEqual(@as(usize, 1), roundTripped.databases.len);
    try std.testing.expectEqualStrings("db1", roundTripped.databases[0].name);
    try std.testing.expectEqualStrings("first", roundTripped.databases[0].description);
    try std.testing.expectEqualStrings("s3", roundTripped.databases[0].s3Key.?);
}
