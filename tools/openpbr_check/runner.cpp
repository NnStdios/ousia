// Runs `openpbr_check.slang`, compiled to C++, over cases from Zig.
#include "openpbr_check.cpp"

extern "C" void openpbr_check_run(Case_0* cases, uint32_t count, float* coat_table, Vector<float, 4>* fuzz_table)
{
    GlobalParams_0 globals = {};
    globals.cases_0.data = cases;
    globals.cases_0.count = count;
    globals.coat_table_0 = coat_table;
    globals.fuzz_table_0 = fuzz_table;
    for (uint32_t i = 0; i < count; i++)
    {
        ComputeThreadVaryingInput input = {};
        input.groupID.x = i;
        check_Thread(&input, nullptr, &globals);
    }
}
