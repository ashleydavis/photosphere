const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const INewsItem = node_api.news_fetcher.INewsItem;
const INewsLink = node_api.news_fetcher.INewsLink;
const fetchNews = node_api.news_fetcher.fetchNews;
const deinitNewsItems = node_api.news_fetcher.deinitNewsItems;
const getShownNewsIds = node_api.news_state.getShownNewsIds;
const addShownNewsIds = node_api.news_state.addShownNewsIds;
const ziggy = @import("ziggy");

//
// The path of the app's state file, which the news state lives in.
//
fn statePath(allocator: std.mem.Allocator) ![]const u8 {
    return ziggy.state_path.desktopAppStatePath(allocator);
}

//
// URL of the news feed published in the Photosphere GitHub repo. Overridable via
// PHOTOSPHERE_NEWS_URL so a local demo can point at a checked-in test/demo-news.yaml.
// (The environment is read when the function is called.)
//
fn NEWS_URL() []const u8 {
    if (node_utils.process_env.getEnv("PHOTOSPHERE_NEWS_URL")) |url| {
        if (url.len > 0) {
            return url;
        }
    }
    return "https://raw.githubusercontent.com/ashleydavis/photosphere/main/news.yaml";
}

//
// The body of checkForNews inside its try block (errors become undefined).
//
fn checkForNewsUnsafe(allocator: std.mem.Allocator, io: std.Io, log: ILog) !?INewsItem {
    const path = try statePath(allocator);
    defer allocator.free(path);
    const items = try fetchNews(allocator, io, NEWS_URL());
    defer deinitNewsItems(allocator, items);
    const shownIds = try getShownNewsIds(allocator, io, log, path);
    defer deinitShownNewsIds(allocator, shownIds);
    var nextItem: ?INewsItem = null;
    for (items) |item| {
        var shown = false;
        for (shownIds) |shownId| {
            if (std.mem.eql(u8, shownId, item.id)) {
                shown = true;
                break;
            }
        }
        if (!shown) {
            nextItem = item;
            break;
        }
    }
    const found = nextItem orelse return null;
    try addShownNewsIds(allocator, io, path, &.{found.id});
    return try dupeNewsItem(allocator, found);
}

//
// Frees the ids getShownNewsIds returned and the list itself.
//
fn deinitShownNewsIds(allocator: std.mem.Allocator, ids: []const []const u8) void {
    for (ids) |id| {
        allocator.free(id);
    }
    allocator.free(ids);
}

//
// Copies a news item and every string in it, so it outlives the feed it was read from.
//
fn dupeNewsItem(allocator: std.mem.Allocator, item: INewsItem) !INewsItem {
    const id = try allocator.dupe(u8, item.id);
    errdefer allocator.free(id);
    const message = try allocator.dupe(u8, item.message);
    errdefer allocator.free(message);
    const color: ?[]const u8 = if (item.color) |color| try allocator.dupe(u8, color) else null;
    errdefer {
        if (color) |copied| {
            allocator.free(copied);
        }
    }
    const link: ?INewsLink = if (item.link) |link| try dupeLink(allocator, link) else null;
    errdefer {
        if (link) |copied| {
            deinitLink(allocator, copied);
        }
    }
    return .{
        .id = id,
        .message = message,
        .color = color,
        .duration = item.duration,
        .link = link,
        .action = if (item.action) |action| try dupeLink(allocator, action) else null,
    };
}

//
// Copies a news item's link and every string in it.
//
fn dupeLink(allocator: std.mem.Allocator, link: INewsLink) !INewsLink {
    const label = try allocator.dupe(u8, link.label);
    errdefer allocator.free(label);
    return .{
        .label = label,
        .url = try allocator.dupe(u8, link.url),
    };
}

//
// Frees a news item checkForNews returned.
//
pub fn deinitNewsItem(allocator: std.mem.Allocator, item: INewsItem) void {
    allocator.free(item.id);
    allocator.free(item.message);
    if (item.color) |color| {
        allocator.free(color);
    }
    if (item.link) |link| {
        deinitLink(allocator, link);
    }
    if (item.action) |action| {
        deinitLink(allocator, action);
    }
}

//
// Frees a link and its strings.
//
fn deinitLink(allocator: std.mem.Allocator, link: INewsLink) void {
    allocator.free(link.label);
    allocator.free(link.url);
}

//
// Fetches the news feed and returns the oldest item that has not yet been shown on this
// install. Marks the returned item as shown so it is not returned again. Returns undefined
// when all items have already been seen, or when the fetch or parse step fails.
//
pub fn checkForNews(allocator: std.mem.Allocator, io: std.Io, log: ILog) ?INewsItem {
    return checkForNewsUnsafe(allocator, io, log) catch null;
}

//
// A news item paired with whether it has already been shown on this install. Returned by
// getAllNews() so callers (like the `psi news` command) can render the full feed and
// indicate which items are new to the user.
//
pub const INewsItemWithState = struct {
    //
    // The news item as published in news.yaml.
    //
    item: INewsItem,

    //
    // True when the item's id is already recorded in shown_news_ids.
    //
    seen: bool,
};

//
// The body of getAllNews inside its try block (errors become an empty array).
//
fn getAllNewsUnsafe(allocator: std.mem.Allocator, io: std.Io, log: ILog) ![]const INewsItemWithState {
    const path = try statePath(allocator);
    defer allocator.free(path);
    const items = try fetchNews(allocator, io, NEWS_URL());
    defer deinitNewsItems(allocator, items);
    const shownIds = try getShownNewsIds(allocator, io, log, path);
    defer deinitShownNewsIds(allocator, shownIds);
    const result = try allocator.alloc(INewsItemWithState, items.len);
    var filled: usize = 0;
    errdefer {
        for (result[0..filled]) |entry| {
            deinitNewsItem(allocator, entry.item);
        }
        allocator.free(result);
    }
    for (items, 0..) |item, index| {
        var seen = false;
        for (shownIds) |shownId| {
            if (std.mem.eql(u8, shownId, item.id)) {
                seen = true;
                break;
            }
        }
        result[index] = .{
            .item = try dupeNewsItem(allocator, item),
            .seen = seen,
        };
        filled += 1;
    }
    return result;
}

//
// Frees the news list getAllNews returned and every item in it.
//
pub fn deinitAllNews(allocator: std.mem.Allocator, items: []const INewsItemWithState) void {
    for (items) |item| {
        deinitNewsItem(allocator, item.item);
    }
    allocator.free(items);
}

//
// Fetches the entire news feed (regardless of seen state) and pairs each item with a
// `seen` flag derived from the locally-persisted shown_news_ids list. Returns an
// empty array on fetch or parse failure so callers can render gracefully when offline.
//
pub fn getAllNews(allocator: std.mem.Allocator, io: std.Io, log: ILog) []const INewsItemWithState {
    return getAllNewsUnsafe(allocator, io, log) catch &.{};
}

//
// Records the supplied news item ids as shown, so they no longer surface via checkForNews()
// in subsequent CLI invocations. Used by `psi news` after rendering the full feed.
//
pub fn markNewsAsShown(allocator: std.mem.Allocator, io: std.Io, ids: []const []const u8) void {
    if (ids.len == 0) {
        return;
    }
    const path = statePath(allocator) catch return;
    defer allocator.free(path);
    addShownNewsIds(allocator, io, path, ids) catch {
        // News persistence failures must never block the user.
    };
}
