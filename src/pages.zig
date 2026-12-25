//! Big arrays that start as zeros. They come straight from the operating system, so the
//! parts that are never written take no memory.
const std = @import("std");
const pages = std.heap.page_allocator;

pub fn zeroed(comptime T: type, n: usize) ![]T {
    // `alloc` would fill the array in safe builds, which takes the memory after all.
    const p = pages.rawAlloc(n * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @as([*]T, @ptrCast(@alignCast(p)))[0..n];
}
pub fn free(comptime T: type, a: []T) void {
    pages.rawFree(std.mem.sliceAsBytes(a), .of(T), @returnAddress());
}
