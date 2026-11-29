// Takes nearly all of the system's commit limit (committed, not touched) and holds it, to put the machine under the memory pressure experiment 3 tests.
// It allocates 64 MB at a time until an allocation fails, gives back the last 256 MB, prints
// how much it holds and then holds it until it is killed.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const page_allocator = std.heap.page_allocator;
    var chunks: [4096][]u8 = undefined;
    var chunk_count: usize = 0;
    const chunk_bytes = 64 * 1024 * 1024;
    while (chunk_count < chunks.len) {
        const chunk = page_allocator.alloc(u8, chunk_bytes) catch break;
        chunks[chunk_count] = chunk;
        chunk_count += 1;
    }
    const headroom_chunks = 4;
    var released: usize = 0;
    while (released < headroom_chunks and chunk_count > 0) {
        chunk_count -= 1;
        page_allocator.free(chunks[chunk_count]);
        released += 1;
    }
    std.debug.print("holding {d} MB of the commit limit\n", .{chunk_count * 64});
    while (true) {
        try std.Io.sleep(init.io, .fromSeconds(60), .awake);
    }
}
