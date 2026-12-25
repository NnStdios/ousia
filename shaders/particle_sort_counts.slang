// How much there is to sort, and in how many groups, shared by what fills
// the keys and what sorts them.

// Keys a group of the sort takes.
public static const uint sort_block_keys = 512;
public static const uint sort_digits = 32;
// Offsets a group sums.
public static const uint sort_sum_offsets = 2048;
// Neighbours a group of `check` compares.
public static const uint sort_check_keys = 64;

// Must match `Counts` in src/renderer/vulkan/ParticleSort.zig.
public struct SortCounts
{
    // Keys written so far; 0 again once `count` is known.
    public uint appended;
    public uint count;
    public uint blocks;
    public uint sum_groups;
    // Indirect dispatches: a group for each block, for each `sort_sum_offsets`
    // offsets, and for each `sort_check_keys` keys.
    public uint block_dispatch[3];
    public uint sum_dispatch[3];
    public uint check_dispatch[3];
};

public SortCounts sortCounts(uint count)
{
    SortCounts counts;
    counts.appended = 0;
    counts.count = count;
    counts.blocks = (count + sort_block_keys - 1) / sort_block_keys;
    counts.sum_groups = (counts.blocks * sort_digits + sort_sum_offsets - 1) / sort_sum_offsets;
    counts.block_dispatch = { counts.blocks, 1, 1 };
    counts.sum_dispatch = { counts.sum_groups, 1, 1 };
    counts.check_dispatch = { (count + sort_check_keys - 1) / sort_check_keys, 1, 1 };
    return counts;
}
