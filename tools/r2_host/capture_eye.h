// Choice of the read capture setting from a sweep: which delay and phase to use, given which
// settings passed. No hardware access, so tb/tb_capture_eye.cpp can test it on the build machine.
#ifndef CAPTURE_EYE_H
#define CAPTURE_EYE_H

// Capture phase 0..7: [1:0] is the capture clock tap (45 degree steps), bit 2 the half clock swap.
enum { kEyePhases = 8, kEyeDelays = 32 };

// The longest run of passing phases at one delay, counted around the circle (phase 7 is next to
// phase 0: the capture ring takes up the whole clock). Returns its length and its middle phase.
static inline int eye_longest_phase_run(const unsigned char *pass, int *middle) {
    int best_len = 0;
    for (int start = 0; start < kEyePhases; ++start) {
        int len = 0;
        while (len < kEyePhases && pass[(start + len) % kEyePhases]) ++len;
        if (len > best_len) {
            best_len = len;
            *middle = (start + (len - 1) / 2) % kEyePhases;
        }
    }
    return best_len;
}

// The delay with the widest run of passing phases and the middle of that run, as slot delay * 8 +
// phase, or -1 when nothing passes. pass[delay * 8 + phase] is non-zero for a passing setting.
static inline int eye_best_slot(const unsigned char pass[kEyeDelays * kEyePhases], int *len_out) {
    int best = -1, best_len = 0;
    for (int d = 0; d < kEyeDelays; ++d) {
        int middle = 0;
        int len = eye_longest_phase_run(pass + d * kEyePhases, &middle);
        if (len > best_len) {
            best_len = len;
            best = d * kEyePhases + middle;
        }
    }
    *len_out = best_len;
    return best;
}

#endif
