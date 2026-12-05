const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const pc = @import("picocolors.zig");
const check_for_updates = @import("check-for-updates.zig");
const check_for_news = @import("check-for-news.zig");
const INewsItem = node_api.news_fetcher.INewsItem;
const checkForUpdates = check_for_updates.checkForUpdates;
const markUpdateAsShown = check_for_updates.markUpdateAsShown;
const checkForNews = check_for_news.checkForNews;

//
// Prints a single news item to stdout in the standard CLI presentation: a bold "📰 News:"
// heading, the message body, and the optional inline link and CTA action printed as
// label/URL pairs. Shared by printNotifications() and the `psi news` command so both
// surfaces look identical.
//
pub fn printNewsItem(log: ILog, allocator: std.mem.Allocator, item: INewsItem) !void {
    log.info("");
    const heading = try pc.bold(allocator, "\u{1F4F0} News:");
    defer allocator.free(heading);
    log.info(heading);
    const message = try std.fmt.allocPrint(allocator, "   {s}", .{item.message});
    defer allocator.free(message);
    log.info(message);
    if (item.link) |link| {
        const linkText = try std.fmt.allocPrint(allocator, "   {s}: {s}", .{ link.label, link.url });
        defer allocator.free(linkText);
        const dimmedLink = try pc.dim(allocator, linkText);
        defer allocator.free(dimmedLink);
        log.info(dimmedLink);
    }
    if (item.action) |action| {
        const actionText = try std.fmt.allocPrint(allocator, "   {s}: {s}", .{ action.label, action.url });
        defer allocator.free(actionText);
        const dimmedAction = try pc.dim(allocator, actionText);
        defer allocator.free(dimmedAction);
        log.info(dimmedAction);
    }
}

//
// Prints any available update notification followed by the next unseen news item.
// Invoked as a commander preAction hook so that every CLI command surfaces these
// notifications before doing its own work. Network and parse errors are swallowed by
// the underlying check functions, so this call never blocks the user.
//
// The `psi news` command skips this hook and renders its own (always-on, full-feed)
// listing instead (see cmd/news.zig).
//
// `quiet` is the CLI's --quiet flag. These notifications are the CLI's optional output: useful to a
// person, noise to anything reading the output by machine, and they appear on a schedule the caller
// does not control (an unseen news item, a newer release), so a caller that parses output has no way
// to write around them. --quiet turns them off. Nothing else here is suppressed: the command's own
// output is what the caller asked for.
//
pub fn printNotifications(allocator: std.mem.Allocator, io: std.Io, log: ILog, quiet: bool) !void {
    if (quiet) {
        return;
    }

    const updateVersion = checkForUpdates(allocator, io, log);
    if (updateVersion) |version| {
        defer allocator.free(version);
        log.info("");
        const versionMessage = try std.fmt.allocPrint(allocator, "\u{1F4E6} A new version is available: v{s}", .{version});
        defer allocator.free(versionMessage);
        const greenMessage = try pc.green(allocator, versionMessage);
        defer allocator.free(greenMessage);
        const boldMessage = try pc.bold(allocator, greenMessage);
        defer allocator.free(boldMessage);
        log.info(boldMessage);
        const releasesUrl = try pc.dim(allocator, "   https://github.com/ashleydavis/photosphere/releases/latest");
        defer allocator.free(releasesUrl);
        log.info(releasesUrl);
        markUpdateAsShown(allocator, io, version);
    }

    const news = checkForNews(allocator, io, log);
    if (news) |item| {
        defer check_for_news.deinitNewsItem(allocator, item);
        try printNewsItem(log, allocator, item);
    }
}
