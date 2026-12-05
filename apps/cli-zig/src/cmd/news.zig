const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const pc = @import("../lib/picocolors.zig");
const config = @import("../lib/config.zig");
const check_for_updates = @import("../lib/check-for-updates.zig");
const check_for_news = @import("../lib/check-for-news.zig");
const version = config.version;
const getLatestVersion = check_for_updates.getLatestVersion;
const markUpdateAsShown = check_for_updates.markUpdateAsShown;
const getAllNews = check_for_news.getAllNews;
const markNewsAsShown = check_for_news.markNewsAsShown;

//
// Formats a message into the allocator.
//
fn text(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(allocator, fmt, args);
}

//
// Command that always prints the latest update notification (if any) and the full news
// feed, regardless of which items have already been seen. After rendering, every shown
// item is recorded so the standard pre-command notification (oldest unseen news) does
// not re-display the same items on subsequent commands.
//
pub fn newsCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
    log.info("");
    const heading = try pc.bold(allocator, "\u{1F4CB} Photosphere News\n");
    defer allocator.free(heading);
    log.info(heading);

    const boldRunningVersion = try pc.bold(allocator, "Running version");
    defer allocator.free(boldRunningVersion);
    const versionText = try text(allocator, "v{s}", .{version});
    defer allocator.free(versionText);
    const greenVersion = try pc.green(allocator, versionText);
    defer allocator.free(greenVersion);
    const runningLine = try text(allocator, "{s}: {s}", .{ boldRunningVersion, greenVersion });
    defer allocator.free(runningLine);
    log.info(runningLine);

    const latestVersion = getLatestVersion(allocator, io);
    if (latestVersion) |latest| {
        defer allocator.free(latest);
        const boldLatestRelease = try pc.bold(allocator, "Latest release");
        defer allocator.free(boldLatestRelease);
        const latestText = try text(allocator, "v{s}", .{latest});
        defer allocator.free(latestText);
        const greenLatest = try pc.green(allocator, latestText);
        defer allocator.free(greenLatest);
        if (std.mem.eql(u8, latest, version)) {
            const upToDate = try pc.dim(allocator, "(up to date)");
            defer allocator.free(upToDate);
            const latestLine = try text(allocator, "{s}:  {s} {s}", .{ boldLatestRelease, greenLatest, upToDate });
            defer allocator.free(latestLine);
            log.info(latestLine);
        }
        else {
            const updateAvailable = try pc.green(allocator, "(update available)");
            defer allocator.free(updateAvailable);
            const boldUpdateAvailable = try pc.bold(allocator, updateAvailable);
            defer allocator.free(boldUpdateAvailable);
            const latestLine = try text(allocator, "{s}:  {s} {s}", .{ boldLatestRelease, greenLatest, boldUpdateAvailable });
            defer allocator.free(latestLine);
            log.info(latestLine);
            const releasesUrl = try pc.dim(allocator, "   https://github.com/ashleydavis/photosphere/releases/latest");
            defer allocator.free(releasesUrl);
            log.info(releasesUrl);
            markUpdateAsShown(allocator, io, latest);
        }
    }
    log.info("");

    const allNews = getAllNews(allocator, io, log);
    defer check_for_news.deinitAllNews(allocator, allNews);
    if (allNews.len == 0) {
        const noNews = try pc.dim(allocator, "No news items available.");
        defer allocator.free(noNews);
        log.info(noNews);
        return;
    }

    // Render newest-first so the most recent items are seen first; news.yaml is ordered
    // oldest-first by publishing convention so we reverse here for display only.
    var index = allNews.len;
    while (index > 0) {
        index -= 1;
        const entry = allNews[index];
        const marker = if (entry.seen) try pc.dim(allocator, "\u{2022}") else try pc.green(allocator, "\u{2605}");
        defer allocator.free(marker);
        const tagOwned: ?[]const u8 = if (entry.seen) null else try pc.green(allocator, " (new)");
        defer {
            if (tagOwned) |tag| {
                allocator.free(tag);
            }
        }
        const tag = tagOwned orelse "";
        const itemLine = try text(allocator, "{s} {s}{s}", .{ marker, entry.item.message, tag });
        defer allocator.free(itemLine);
        log.info(itemLine);
        if (entry.item.link) |link| {
            const linkText = try text(allocator, "     {s}: {s}", .{ link.label, link.url });
            defer allocator.free(linkText);
            const dimLink = try pc.dim(allocator, linkText);
            defer allocator.free(dimLink);
            log.info(dimLink);
        }
        if (entry.item.action) |action| {
            const actionText = try text(allocator, "     {s}: {s}", .{ action.label, action.url });
            defer allocator.free(actionText);
            const dimAction = try pc.dim(allocator, actionText);
            defer allocator.free(dimAction);
            log.info(dimAction);
        }
    }

    var unseenIds: std.ArrayList([]const u8) = .empty;
    defer unseenIds.deinit(allocator);
    for (allNews) |entry| {
        if (!entry.seen) {
            try unseenIds.append(allocator, entry.item.id);
        }
    }
    markNewsAsShown(allocator, io, unseenIds.items);
}
