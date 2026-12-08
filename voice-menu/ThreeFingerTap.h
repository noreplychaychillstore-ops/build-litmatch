#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum { LMTouchBegan, LMTouchHeld, LMTouchEnded, LMTouchCancelled } LMTouchPhase;

typedef struct {
    uintptr_t id;
    double x, y;
    LMTouchPhase phase;
} LMTouchSample;

typedef struct {
    LMTouchSample origin[3];
    bool active[3];
    bool rejected;
    bool threeDown;
    size_t count;
    double start;
} LMThreeFingerTap;

typedef enum { LMTapPending, LMTapAccepted, LMTapRejected } LMTapResult;

typedef struct {
    LMThreeFingerTap tap;
    bool waitingForSecond;
    double firstRelease;
} LMThreeFingerDoubleTap;

/* Called once per UIKit touch event. A valid tap fires on the final release. */
static inline LMTapResult LMUpdateThreeFingerTap(LMThreeFingerTap *tap, const LMTouchSample *touches,
                                                size_t count, double time) {
    if (tap->count && time - tap->start > 0.52) tap->rejected = true;
    for (size_t i = 0; i < count; ++i) {
        LMTouchSample touch = touches[i];
        size_t slot = 0;
        while (slot < tap->count && tap->origin[slot].id != touch.id) ++slot;

        if (slot == tap->count) {
            if (touch.phase != LMTouchBegan) continue;
            if (!slot) tap->start = time;
            if (slot == 3 || time - tap->start > 0.22) {
                tap->rejected = true;
                continue;
            }
            tap->origin[slot] = touch;
            tap->active[slot] = true;
            ++tap->count;
        }

        if (!tap->active[slot]) continue;
        double dx = touch.x - tap->origin[slot].x;
        double dy = touch.y - tap->origin[slot].y;
        if (dx * dx + dy * dy > 28 * 28 || touch.phase == LMTouchCancelled) tap->rejected = true;
        if (touch.phase == LMTouchEnded || touch.phase == LMTouchCancelled) tap->active[slot] = false;
    }

    size_t down = 0;
    for (size_t i = 0; i < tap->count; ++i) down += tap->active[i];
    if (down == 3) tap->threeDown = true;
    if (down || !tap->count) return LMTapPending;
    LMTapResult result = tap->threeDown && !tap->rejected ? LMTapAccepted : LMTapRejected;
    *tap = (LMThreeFingerTap){0};
    return result;
}

static inline bool LMUpdateThreeFingerDoubleTap(LMThreeFingerDoubleTap *sequence,
                                              const LMTouchSample *touches, size_t count, double time) {
    if (sequence->waitingForSecond && time - sequence->firstRelease > 0.55)
        sequence->waitingForSecond = false;
    LMTapResult result = LMUpdateThreeFingerTap(&sequence->tap, touches, count, time);
    if (result == LMTapRejected) sequence->waitingForSecond = false;
    if (result != LMTapAccepted) return false;
    if (sequence->waitingForSecond) {
        sequence->waitingForSecond = false;
        return true;
    }
    sequence->waitingForSecond = true;
    sequence->firstRelease = time;
    return false;
}
