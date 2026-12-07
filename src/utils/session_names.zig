/// Session name pool — common names for auto-naming new sessions.
///
/// Names are drawn round-robin from a shuffled list. The caller tracks an
/// index; each call advances it and returns the next name.

const std = @import("std");

const names = [_][]const u8{
    // Fruits
    "apple",
    "banana",
    "cherry",
    "dragonfruit",
    "elderberry",
    "fig",
    "grape",
    "kiwi",
    "lemon",
    "mango",
    "nectarine",
    "orange",
    "papaya",
    "quince",
    "raspberry",
    // Animals
    "albatross",
    "badger",
    "cheetah",
    "dolphin",
    "eagle",
    "fox",
    "giraffe",
    "hedgehog",
    "jaguar",
    "koala",
    "lion",
    "meerkat",
    "otter",
    "penguin",
    "raccoon",
    "tiger",
    "viper",
    "wolf",
    // People
    "ada",
    "bach",
    "curie",
    "darwin",
    "einstein",
    "faraday",
    "gauss",
    "hawking",
    "lovelace",
    "newton",
    "tesla",
    // People — short, given names
    "alan",
    "anna",
    "bella",
    "carl",
    "dora",
    "eric",
    "finn",
    "gina",
    "hugo",
    "jack",
    "jane",
    "karl",
    "lena",
    "liam",
    "lisa",
    "luca",
    "milo",
    "nina",
    "noah",
    "otto",
    "paul",
    "rosa",
    "ruby",
    "sam",
    "sara",
    "theo",
    "toby",
    "vera",
    "zara",
    // Items
    "anchor",
    "beacon",
    "crystal",
    "diamond",
    "ember",
    "flint",
    "harbor",
    "jasper",
    "meadow",
    "nebula",
    "oasis",
    "pebble",
    "quartz",
    "river",
    "summit",
    "twilight",
    "valley",
    "willow",
    "zenith",
    // Items — common objects
    "basket",
    "bottle",
    "bucket",
    "button",
    "candle",
    "coin",
    "compass",
    "cup",
    "hammer",
    "kettle",
    "ladder",
    "lamp",
    "lantern",
    "mirror",
    "needle",
    "pencil",
    "pillow",
    "plate",
    "pocket",
    "rocket",
    "rope",
    "ruler",
    "spoon",
    "stone",
    "ticket",
    "torch",
    "wallet",
    "window",
    // Fish
    "bass",
    "carp",
    "cod",
    "eel",
    "hake",
    "koi",
    "perch",
    "pike",
    "ray",
    "sole",
    "tuna",
    // Cars
    "audi",
    "bmw",
    "ford",
    "honda",
    "jeep",
    "mazda",
    "mini",
    "volvo",
    // Drinks
    "boba",
    "coke",
    "cola",
    "juice",
    "latte",
    "milk",
    "mocha",
    "soda",
    "tea",
    // Plants
    "aloe",
    "elm",
    "fern",
    "iris",
    "ivy",
    "jade",
    "kale",
    "lily",
    "mint",
    "oak",
    "pine",
    "rose",
    "sage",
    // Scenery
    "alps",
    "dale",
    "delta",
    "dune",
    "fjord",
    "hill",
    "peak",
    "pond",
    "reef",
    "ridge",
    "rock",
    "snow",
    // Cities
    "cairo",
    "dubai",
    "havana",
    "kyoto",
    "london",
    "osaka",
    "paris",
    "prague",
    "rome",
    "tokyo",
    // Cities — short, well-known
    "athens",
    "berlin",
    "bristol",
    "denver",
    "dublin",
    "geneva",
    "lisbon",
    "madrid",
    "miami",
    "milan",
    "munich",
    "naples",
    "oslo",
    "perth",
    "seoul",
    "sofia",
    "sydney",
    "venice",
    "vienna",
    "york",
};

comptime {
    // Verify the list has a reasonable size
    if (names.len < 10) @compileError("session_names list too small");
}

pub const count = names.len;

/// Return the name at the given index (wraps around).
pub fn getName(index: usize) []const u8 {
    return names[index % names.len];
}

test "zeg utils session_names 无重复且为合法会话名字符" {
    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();

    try std.testing.expect(names.len >= 100);
    for (names) |n| {
        try std.testing.expect(n.len > 0);
        for (n) |ch| {
            const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_';
            try std.testing.expect(ok);
        }
        try std.testing.expect(!seen.contains(n));
        try seen.put(n, {});
    }
}

test "zeg utils session_names getName 环绕取模" {
    try std.testing.expectEqualStrings(names[0], getName(0));
    try std.testing.expectEqualStrings(names[1], getName(1));
    try std.testing.expectEqualStrings(names[0], getName(names.len));
}
