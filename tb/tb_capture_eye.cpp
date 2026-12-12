// Test of tools/r2_host/capture_eye.h: the choice of delay and phase from a sweep result.
#include <cstring>

#include "../tools/r2_host/capture_eye.h"
#include "ram_model.h"

namespace {

struct Grid {
    unsigned char pass[kEyeDelays * kEyePhases] = {};
    void set(int delay, std::initializer_list<int> phases) {
        for (int p : phases) pass[delay * kEyePhases + p] = 1;
    }
};

// What eye_best_slot should choose; delay -1 when nothing passes.
struct Choice {
    int delay, phase, length;
};

void expect(const Grid& grid, Choice want, const char* what) {
    int length = -1;
    const int slot = eye_best_slot(grid.pass, &length);
    const int want_slot = want.delay < 0 ? -1 : want.delay * kEyePhases + want.phase;
    TB_CHECK(slot == want_slot && length == want.length, "%s: slot %d (delay %d phase %d) length %d, expected delay %d phase %d length %d", what,
             slot, slot / kEyePhases, slot % kEyePhases, length, want.delay, want.phase, want.length);
}

}  // namespace

int main() {
    Grid none;
    expect(none, {-1, 0, 0}, "nothing passes");

    // what the board showed: the run wraps from phase 7 to phase 0
    Grid board;
    board.set(6, {0, 1});
    board.set(7, {7, 0, 1});
    board.set(8, {7});
    expect(board, {7, 0, 3}, "board sweep");

    Grid one;
    one.set(31, {7});
    expect(one, {31, 7, 1}, "one setting, last delay and phase");

    Grid middle;
    middle.set(3, {2, 3, 4, 5, 6});
    expect(middle, {3, 4, 5}, "odd run");
    Grid even;
    even.set(3, {2, 3, 4, 5});
    expect(even, {3, 3, 4}, "even run takes the earlier middle");

    // two runs at one delay: the longer one, also when it is the one that wraps
    Grid two;
    two.set(10, {2, 3, 6, 7, 0});
    expect(two, {10, 7, 3}, "wrapping run beats a shorter one");

    Grid all;
    for (int d = 0; d < kEyeDelays; d++) all.set(d, {0, 1, 2, 3, 4, 5, 6, 7});
    int len = 0;
    TB_CHECK(eye_best_slot(all.pass, &len) / kEyePhases == 0 && len == kEyePhases, "everything passes: first delay, length 8");

    // equal runs at two delays: the first delay
    Grid tie;
    tie.set(4, {1, 2});
    tie.set(9, {5, 6});
    expect(tie, {4, 1, 2}, "tie");
    return 0;
}
