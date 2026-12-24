const std = @import("std");
const store = @import("kdeconnect/store.zig");
const cert = @import("kdeconnect/cert.zig");

test "identity settings and pinned device survive a store restart" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    var config_store = try store.Store.init(testing.allocator, testing.io, root, cache);
    const device_id = try testing.allocator.dupe(u8, config_store.device_id);
    defer testing.allocator.free(device_id);
    const peer_seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(42);
    const peer = try cert.generateDeterministic(peer_seed, "zyxwvutsrqponmlkjihgfedcbaABCDEF12");
    try config_store.saveDevice(peer.certificate.commonName(), &peer.certificate, "{\"name\":\"Phone\",\"paired\":true}");
    var loaded = (try config_store.loadDevice(peer.certificate.commonName())).?;
    defer loaded.deinit();
    try testing.expect(loaded.certificate.eql(&peer.certificate));
    config_store.deinit();

    var restarted = try store.Store.init(testing.allocator, testing.io, root, cache);
    defer restarted.deinit();
    try testing.expectEqualStrings(device_id, restarted.device_id);
    var restored = (try restarted.loadDevice(peer.certificate.commonName())).?;
    defer restored.deinit();
    try testing.expect(restored.certificate.eql(&peer.certificate));
    try restarted.removeDevice(peer.certificate.commonName());
    try testing.expect((try restarted.loadDevice(peer.certificate.commonName())) == null);
}
