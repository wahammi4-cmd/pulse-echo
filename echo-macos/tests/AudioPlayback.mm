#import "Echo.h"
#include <cstdio>

// Stop only the test process's engine to simulate the output interruption that
// Core Audio delivers on a hardware change. Leave the system device untouched.
static bool renderAfterInterruption(EchoAudio *audio, NSData *silence) {
    for (unsigned i = 0; i < 16; ++i) [audio play:silence];
    AVAudioEngine *interrupted = [audio valueForKey:@"out"];
    if (!interrupted.running) return false;
    [interrupted stop];
    [audio play:silence];

    AVAudioEngine *output = [audio valueForKey:@"out"];
    AVAudioPlayerNode *player = [audio valueForKey:@"player"];
    if (!output.running || !player.playing) return false;
    auto deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (deadline.timeIntervalSinceNow > 0) {
        AVAudioTime *render = player.lastRenderTime;
        AVAudioTime *clock = render ? [player playerTimeForNodeTime:render] : nil;
        if (clock.sampleTimeValid && clock.sampleTime > 0) return true;
        [NSThread sleepForTimeInterval:0.01];
    }
    return false;
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        EchoAudio *audio = [EchoAudio new];
        NSData *silence = [NSMutableData dataWithLength:960 * 2 * sizeof(int16_t)];
        bool first = renderAfterInterruption(audio, silence);
        bool second = first && renderAfterInterruption(audio, silence);
        [audio stop];
        printf("%s  Stereo playback resumes on the next packet after repeated Core Audio interruptions.\n",
               second ? "PASS" : "FAIL");
        return second ? 0 : 1;
    }
}
