pub const QBE = @import("qbe/backend.zig");
pub const Uxn = @import("uxn/backend.zig");

pub const Backend = enum(u32) {
    QBE,
    Uxn,
};
