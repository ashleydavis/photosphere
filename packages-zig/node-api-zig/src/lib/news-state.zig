const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const state_file = @import("state-file.zig");
const state_format = @import("state-format.zig");
const errors = utils.errors;
const config_state = @import("ziggy").config_state;

//
// Per-install state for the notification system, held in the `news` section of state.json
// ($PHOTOSPHERE_CONFIG_DIR/state.json, defaulting to ~/.config/photosphere/state.json) and shared
// between the desktop app and the CLI on the same machine, so a news item or update version surfaced
// on one surface is suppressed on the other.
//
// It is in the state file rather than the config file because nobody chose any of it: it is what the
// app has already told the user, recorded so it does not tell them twice.
//
// Not to be confused with the news.yaml in the root of the Photosphere repository, which is the
// published feed fetched over the network and has nothing to do with this.
//
pub const INewsState = state_format.INewsState;

//
// The body of loadNewsState inside its try block. (Zig: a function of its own, because a Zig catch handles the error of
// one expression and the try block holds several statements.)
//
fn loadNewsStateUnsafe(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8) !INewsState {
    const shownNewsIds = (try config_state.state.get(?[]const []const u8, allocator, io, state_path, "news.shown_news_ids")) orelse &.{};
    errdefer freeNewsIds(allocator, shownNewsIds);
    const lastShownUpdateVersion = try config_state.state.get(?[]const u8, allocator, io, state_path, "news.last_shown_update_version");
    errdefer if (lastShownUpdateVersion) |version| {
        allocator.free(version);
    };
    const storedFeed = try config_state.state.get(?[]const state_format.IStoredNewsFeedItem, allocator, io, state_path, "news.feed");
    // Frees the stored feed's items' strings and the array that holds them.
    defer if (storedFeed) |items| {
        for (items) |item| {
            if (item.id) |id| {
                allocator.free(id);
            }
            if (item.message) |message| {
                allocator.free(message);
            }
            if (item.color) |color| {
                allocator.free(color);
            }
            if (item.link) |link| {
                allocator.free(link);
            }
        }
        allocator.free(items);
    };
    const feed = try state_format.newsFeedFromStored(allocator, storedFeed);
    errdefer deinitNewsFeed(allocator, feed);
    return .{
        .shownNewsIds = shownNewsIds,
        .lastShownUpdateVersion = lastShownUpdateVersion,
        .feed = feed,
    };
}

//
// Frees the ids of the news items already shown and the array that holds them.
//
fn freeNewsIds(allocator: std.mem.Allocator, ids: []const []const u8) void {
    for (ids) |id| {
        allocator.free(id);
    }
    allocator.free(ids);
}

//
// Frees a cached news feed and every string in it.
//
fn deinitNewsFeed(allocator: std.mem.Allocator, feed: []const state_format.INewsFeedItem) void {
    for (feed) |item| {
        allocator.free(item.id);
        allocator.free(item.message);
        if (item.color) |color| {
            allocator.free(color);
        }
        if (item.link) |link| {
            allocator.free(link);
        }
    }
    allocator.free(feed);
}

//
// Frees the news state a load or an empty state built: the shown ids, the version and the cached feed.
//
pub fn deinitNewsState(allocator: std.mem.Allocator, state: *const INewsState) void {
    freeNewsIds(allocator, state.shownNewsIds);
    if (state.lastShownUpdateVersion) |version| {
        allocator.free(version);
    }
    deinitNewsFeed(allocator, state.feed);
}

//
// Loads the news state. Returns an empty state when the state file is missing, empty, or malformed.
// The user must never be blocked by news-state failures.
//
// A file that cannot be read is reported rather than swallowed: it means something else has written a
// broken file, and the notifications going quiet is the only symptom anyone would otherwise see.
//
pub fn loadNewsState(allocator: std.mem.Allocator, io: std.Io, log: ILog, state_path: []const u8) !INewsState {
    return loadNewsStateUnsafe(allocator, io, state_path) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "The news state could not be read, carrying on with an empty one: {s}: {s}", .{
            if (err == error.Thrown or err == error.FatalError) errors.lastErrorName() else "Error",
            errors.errorMessage(err),
        });
        defer allocator.free(message);
        log.err(message);
        return .{
            .shownNewsIds = &.{},
            .feed = &.{},
        };
    };
}

//
// The change saveNewsState runs: replaces the news keys, leaving every other key as it is.
//
const SaveNewsStateChange = struct {
    // The state to save.
    state: INewsState,

    //
    // Writes the three news keys.
    //
    pub fn run(self: *const @This(), allocator: std.mem.Allocator, values: config_state.state.Values) !void {
        try values.set(allocator, "news.shown_news_ids", self.state.shownNewsIds);
        try values.set(allocator, "news.last_shown_update_version", self.state.lastShownUpdateVersion);
        const storedFeed = try state_format.newsFeedToStored(allocator, self.state.feed);
        defer allocator.free(storedFeed);
        try values.set(allocator, "news.feed", storedFeed);
    }
};

//
// Saves the news state into the `news` keys of the state file, leaving every other key exactly as it is.
//
pub fn saveNewsState(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8, state: INewsState) !void {
    try config_state.state.update(allocator, io, state_path, SaveNewsStateChange{ .state = state });
}

//
// Returns the list of news item ids that have already been shown on this install.
//
pub fn getShownNewsIds(allocator: std.mem.Allocator, io: std.Io, log: ILog, state_path: []const u8) ![]const []const u8 {
    const state = try loadNewsState(allocator, io, log, state_path);
    if (state.lastShownUpdateVersion) |version| {
        allocator.free(version);
    }
    deinitNewsFeed(allocator, state.feed);
    return state.shownNewsIds;
}

//
// The change addShownNewsIds runs: reads the list and writes it back under one lock.
//
const AddShownNewsIdsChange = struct {
    // The ids to add.
    ids: []const []const u8,

    //
    // Appends the ids that are not already in the list.
    //
    pub fn run(self: *const @This(), allocator: std.mem.Allocator, values: config_state.state.Values) !void {
        const maybe_existing: ?[]const []const u8 = try values.get(allocator, ?[]const []const u8, "news.shown_news_ids");
        defer {
            if (maybe_existing) |found| {
                for (found) |id| {
                    allocator.free(id);
                }
                allocator.free(found);
            }
        }
        const existing = maybe_existing orelse &.{};
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(allocator);
        for (existing) |id| {
            try seen.put(allocator, id, {});
        }
        var merged: std.ArrayList([]const u8) = .empty;
        defer merged.deinit(allocator);
        try merged.appendSlice(allocator, existing);
        for (self.ids) |id| {
            if (!seen.contains(id)) {
                try seen.put(allocator, id, {});
                try merged.append(allocator, id);
            }
        }
        try values.set(allocator, "news.shown_news_ids", merged.items);
    }
};

//
// Appends the given news item ids to the persisted set, deduping the union of
// existing + new ids while preserving the order in which ids were first seen.
//
pub fn addShownNewsIds(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8, ids: []const []const u8) !void {
    if (ids.len == 0) {
        return;
    }
    try config_state.state.update(allocator, io, state_path, AddShownNewsIdsChange{ .ids = ids });
}

//
// Returns the latest update version the user has already been notified about,
// or null when no update has been shown yet.
//
pub fn getLastShownUpdateVersion(allocator: std.mem.Allocator, io: std.Io, log: ILog, state_path: []const u8) !?[]const u8 {
    const state = try loadNewsState(allocator, io, log, state_path);
    freeNewsIds(allocator, state.shownNewsIds);
    deinitNewsFeed(allocator, state.feed);
    return state.lastShownUpdateVersion;
}

//
// Records the given update version as having been shown to the user. Subsequent
// checkForUpdates() calls that return the same version will suppress their
// notification; a newer GitHub release will re-trigger the notification and
// overwrite this field.
//
pub fn setLastShownUpdateVersion(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8, version: []const u8) !void {
    try config_state.state.set(allocator, io, state_path, "news.last_shown_update_version", version);
}
