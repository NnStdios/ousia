// Runs the entry points of `subsurface_check.slang`, compiled to C++, for Zig.
#include "subsurface_check.cpp"

using Entry = void (*)(ComputeThreadVaryingInput*, void*, void*);

// In the order of `Check` in subsurface_check.zig.
static const Entry entries[] = { checkSpread_Thread, checkThrough_Thread, checkReturned_Thread, checkOutside_Thread, checkShares_Thread, checkWrapped_Thread, checkRatios_Thread, checkSameSurface_Thread };

extern "C" void subsurface_check_run(uint32_t check, Case_0* cases, uint32_t count)
{
    GlobalParams_0 globals = {};
    globals.cases_0 = { cases, count };
    for (uint32_t i = 0; i < count; i++)
    {
        ComputeThreadVaryingInput input = {};
        input.groupID.x = i;
        entries[check](&input, nullptr, &globals);
    }
}
