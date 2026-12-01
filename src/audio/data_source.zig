//! The miniaudio data source setup shared by our own readers.

const zaudio = @import("zaudio");

/// Sets up `base`, the reader's embedded data source, in place.
pub fn init(base: *zaudio.DataSourceBase, vtable: *const zaudio.DataSource.VTable) zaudio.Error!void {
    var config: zaudio.DataSource.Config = .init();
    config.vtable = vtable;
    _ = try zaudio.DataSource.create(config, base);
}

/// Pairs with `init`. Not `zaudio.DataSource.destroy`, which also frees the
/// handle, and a reader's handle is inside the reader.
pub fn deinit(base: *zaudio.DataSourceBase) void {
    ma_data_source_uninit(@ptrCast(base));
}

extern fn ma_data_source_uninit(data_source: *zaudio.DataSource) void;
