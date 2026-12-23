// Runs the entry points of `particle_check.slang`, compiled to C++, for Zig.
#include "particle_check.cpp"

// Must match `Inputs` in particle_check.zig.
struct Inputs
{
    ParticleState_0* particles;
    ParticleBurst_0* bursts;
    ParticleCounters_0* counters;
    float* depths;
    uint32_t* results;
    float* boundaries;
    ParticleCrossing_0* crossings;
    ParticleKind_0* kinds;
    ParticleWorld_0* world;
    uint32_t numbers[2];
    float motion[3];
};

using Entry = void (*)(ComputeThreadVaryingInput*, void*, void*);

// In the order of `Check` in particle_check.zig.
static const Entry entries[] = { checkStep_Thread, checkBorn_Thread, checkSize_Thread, checkBurst_Thread, checkPlan_Thread, checkKey_Thread, checkGap_Thread, checkCrossing_Thread, checkTrace_Thread, checkCollide_Thread, checkWeatherStart_Thread, checkWeather_Thread, checkWeatherShare_Thread };

extern "C" void particle_check_run(uint32_t check, uint32_t count, const Inputs* inputs)
{
    GlobalParams_0 globals = {};
    globals.particles_0 = { inputs->particles, count };
    globals.bursts_0 = { inputs->bursts, count };
    globals.counters_0 = { inputs->counters, count };
    globals.depths_0 = { inputs->depths, count };
    globals.results_0 = { inputs->results, count };
    globals.burst_list_0 = inputs->bursts;
    globals.boundaries_0 = inputs->boundaries;
    globals.crossings_0 = inputs->crossings;
    globals.kinds_0 = inputs->kinds;
    globals.world_0 = inputs->world;
    globals.numbers_0 = Vector<uint32_t, 4>(inputs->numbers[0], inputs->numbers[1], 0, 0);
    globals.motion_0 = Vector<float, 3>(inputs->motion[0], inputs->motion[1], inputs->motion[2]);
    for (uint32_t i = 0; i < count; i++)
    {
        ComputeThreadVaryingInput input = {};
        input.groupID.x = i;
        entries[check](&input, nullptr, &globals);
    }
}
