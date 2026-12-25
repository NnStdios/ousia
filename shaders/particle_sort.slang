// Sorts keys, each with a value, ascending. Up to `small_max` in one group's
// shared memory (`small`), by value where keys are equal. More with a stable
// radix sort of `digit_bits` bits a pass (`count`, `sum`, `accumulate`,
// `scan`, `scatter`), which uses no subgroup operations: a key's rank in its
// block comes from a bit for each key in a mask of each digit.

import particle_model;
import particle_sort_counts;

// Must match `Constants` in src/renderer/vulkan/ParticleSort.zig.
struct SortConstants
{
    uint* keys_in;
    uint* keys_out;
    uint* values_in;
    uint* values_out;
    // Of each digit, of each block: how many keys, then where they go.
    uint* offsets;
    // Of each group of `sum`, its offsets' sum, then all before it.
    uint* sums;
    SortCounts* counts;
    ParticleCounters* counters;
    // Of the digit's lowest bit.
    uint shift;
};

[[vk::push_constant]]
ConstantBuffer<SortConstants> sort;

static const uint threads = 128;
static const uint mask_words = sort_block_keys / 32;
static const uint offsets_per_thread = sort_sum_offsets / threads;

// Of each digit, a bit for each of the block's keys that has it.
groupshared uint masks[sort_digits * mask_words];

uint digitOf(uint key)
{
    return (key >> sort.shift) & (sort_digits - 1);
}

void fillMasks(uint block, uint local)
{
    for (uint i = local; i < sort_digits * mask_words; i += threads)
        masks[i] = 0;
    GroupMemoryBarrierWithGroupSync();
    for (uint i = local; i < sort_block_keys; i += threads)
    {
        uint at = block * sort_block_keys + i;
        if (at < sort.counts.count)
            InterlockedOr(masks[digitOf(sort.keys_in[at]) * mask_words + i / 32], 1u << (i % 32));
    }
    GroupMemoryBarrierWithGroupSync();
}

[shader("compute")]
[numthreads(threads, 1, 1)]
void count(uint3 group : SV_GroupID, uint local : SV_GroupIndex)
{
    fillMasks(group.x, local);
    if (local >= sort_digits)
        return;
    uint total = 0;
    for (uint word = 0; word < mask_words; word++)
        total += countbits(masks[local * mask_words + word]);
    sort.offsets[local * sort.counts.blocks + group.x] = total;
}

groupshared uint scanned[threads];

// Adds to each of `scanned` all those before it.
void scanShared(uint local)
{
    for (uint reach = 1; reach < threads; reach <<= 1)
    {
        GroupMemoryBarrierWithGroupSync();
        uint before = local >= reach ? scanned[local - reach] : 0;
        GroupMemoryBarrierWithGroupSync();
        scanned[local] += before;
    }
    GroupMemoryBarrierWithGroupSync();
}

uint offsetAt(uint group, uint local, uint i)
{
    return group * sort_sum_offsets + local * offsets_per_thread + i;
}

[shader("compute")]
[numthreads(threads, 1, 1)]
void sum(uint3 group : SV_GroupID, uint local : SV_GroupIndex)
{
    uint total = 0;
    for (uint i = 0; i < offsets_per_thread; i++)
    {
        uint at = offsetAt(group.x, local, i);
        if (at < sort.counts.blocks * sort_digits)
            total += sort.offsets[at];
    }
    scanned[local] = total;
    scanShared(local);
    if (local == threads - 1)
        sort.sums[group.x] = scanned[local];
}

// One group, so at most `threads` groups of `sum`, or 2^22 keys.
[shader("compute")]
[numthreads(threads, 1, 1)]
void accumulate(uint local : SV_GroupIndex)
{
    uint value = local < sort.counts.sum_groups ? sort.sums[local] : 0;
    scanned[local] = value;
    scanShared(local);
    if (local < sort.counts.sum_groups)
        sort.sums[local] = scanned[local] - value;
}

[shader("compute")]
[numthreads(threads, 1, 1)]
void scan(uint3 group : SV_GroupID, uint local : SV_GroupIndex)
{
    uint values[offsets_per_thread];
    uint total = 0;
    for (uint i = 0; i < offsets_per_thread; i++)
    {
        uint at = offsetAt(group.x, local, i);
        values[i] = at < sort.counts.blocks * sort_digits ? sort.offsets[at] : 0;
        total += values[i];
    }
    scanned[local] = total;
    scanShared(local);
    uint running = scanned[local] - total + sort.sums[group.x];
    for (uint i = 0; i < offsets_per_thread; i++)
    {
        uint at = offsetAt(group.x, local, i);
        if (at < sort.counts.blocks * sort_digits)
            sort.offsets[at] = running;
        running += values[i];
    }
}

[shader("compute")]
[numthreads(threads, 1, 1)]
void scatter(uint3 group : SV_GroupID, uint local : SV_GroupIndex)
{
    fillMasks(group.x, local);
    for (uint i = local; i < sort_block_keys; i += threads)
    {
        uint at = group.x * sort_block_keys + i;
        if (at >= sort.counts.count)
            return;
        uint key = sort.keys_in[at];
        uint digit = digitOf(key);
        uint rank = countbits(masks[digit * mask_words + i / 32] & ((1u << (i % 32)) - 1));
        for (uint word = 0; word < i / 32; word++)
            rank += countbits(masks[digit * mask_words + word]);
        uint to = sort.offsets[digit * sort.counts.blocks + group.x] + rank;
        sort.keys_out[to] = key;
        sort.values_out[to] = sort.values_in[at];
    }
}

// Must match `small_max` in src/renderer/vulkan/ParticleSort.zig.
static const uint small_max = 1024;

// Keys, then values, in x and y.
groupshared uint2 pairs[small_max];

// Bitonic, its merges flipped so every comparison is the same way round.
[shader("compute")]
[numthreads(threads, 1, 1)]
void small(uint local : SV_GroupIndex)
{
    uint count = min(sort.counts.count, small_max);
    for (uint i = local; i < small_max; i += threads)
        pairs[i] = i < count ? uint2(sort.keys_in[i], sort.values_in[i]) : uint2(0xffffffff, 0xffffffff);
    for (uint width = 2; width < count * 2; width <<= 1)
    {
        for (uint reach = width / 2; reach > 0; reach >>= 1)
        {
            GroupMemoryBarrierWithGroupSync();
            for (uint i = local; i < small_max / 2; i += threads)
            {
                uint low = i / reach * reach * 2 + i % reach;
                uint high = reach == width / 2 ? low ^ (width - 1) : low + reach;
                uint2 a = pairs[low];
                uint2 b = pairs[high];
                if (a.x > b.x || (a.x == b.x && a.y > b.y))
                {
                    pairs[low] = b;
                    pairs[high] = a;
                }
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    for (uint i = local; i < count; i += threads)
    {
        sort.keys_out[i] = pairs[i].x;
        sort.values_out[i] = pairs[i].y;
    }
}

// Counts neighbours in the wrong order by the bits from `shift` up, for debug builds.
[shader("compute")]
[numthreads(sort_check_keys, 1, 1)]
void check(uint3 thread : SV_DispatchThreadID)
{
    if (thread.x + 1 < sort.counts.count && (sort.keys_in[thread.x] >> sort.shift) > (sort.keys_in[thread.x + 1] >> sort.shift))
        InterlockedAdd(sort.counters.misordered, 1);
}
