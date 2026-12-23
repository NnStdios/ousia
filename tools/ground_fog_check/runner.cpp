// Runs the entry point of `ground_fog_check.slang`, compiled to C++, for Zig.
#include "ground_fog_check.cpp"

extern "C" void ground_fog_check_run(Case_0* cases, uint32_t count)
{
    GlobalParams_0 globals = {};
    globals.cases_0 = { cases, count };
    for (uint32_t i = 0; i < count; i++)
    {
        ComputeThreadVaryingInput input = {};
        input.groupID.x = i;
        checkFog_Thread(&input, nullptr, &globals);
    }
}
