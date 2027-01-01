// How what breaks loose from ground such as snow tears it: by the place alone, so that it
// stays as it is while more goes, and what broke off beside it fits. For any stage.

import ousia_noise;

// How far apart chunks that come along or stay are, in how far they tear, and how much finer their edges crumble.
static const float chunks_apart = 2.2;
static const float crumbs = 3.5;
// Where pieces stay lying: how many for each m, and from which values of the noise on.
static const float heaps = 1.7;
static const float heaps_from = 0.61;
static const float heaps_to = 0.8;

// How far the outline at `at`, world m, is moved there, m, by about `ragged` m each way at most.
public float2 tornAside(float3 at, float ragged)
{
    at /= chunks_apart * ragged;
    float2 large = noisePairAt(at, 0.0) + 0.5 * noisePairAt(at.zxy * 2.3, 0.0) - 0.75;
    return ragged * (1.6 * large + 0.5 * (noisePairAt(at.zxy * crumbs, 0.0) - 0.5));
}

// How much of the most that may be left lies at `at`, world m, 0 to 1: nothing in most places.
public float tornLeft(float3 at)
{
    float there = 0.7 * noisePairAt(at * heaps, 0.0).x + 0.3 * noisePairAt(at.zxy * heaps * 3.1, 0.0).x;
    return smoothstep(heaps_from, heaps_to, there) * (0.6 + 0.4 * noisePairAt(at * 12.4, 0.0).x);
}
