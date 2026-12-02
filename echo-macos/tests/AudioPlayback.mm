#import "Echo.h"
#include <cmath>
#include <cstdio>

// Stop only the test process's engine to simulate the output interruption that
// Core Audio delivers on a hardware change. Leave the system device untouched.
static bool renderAfterInterruption(EchoAudio *audio, NSData *silence, NSData *signal) {
    for (unsigned i = 0; i < 16; ++i) [audio play:silence];
    AVAudioEngine *interrupted = [audio valueForKey:@"out"];
    if (!interrupted.running) return false;
    [interrupted stop];
    [audio play:silence];

    AVAudioEngine *output = [audio valueForKey:@"out"];
    AVAudioPlayerNode *player = [audio valueForKey:@"player"];
    if (!output.running || !player.playing) return false;
    // Verify that both channels reach the player while muting our own mixer.
    output.mainMixerNode.outputVolume = 0;
    dispatch_semaphore_t heard = dispatch_semaphore_create(0);
    [player installTapOnBus:0 bufferSize:960 format:nil block:^(AVAudioPCMBuffer *pcm, AVAudioTime *) {
        if (pcm.format.channelCount != 2 || !pcm.floatChannelData) return;
        for (AVAudioFrameCount i = 0; i < pcm.frameLength; ++i) {
            float left = pcm.floatChannelData[0][i], right = pcm.floatChannelData[1][i];
            if (std::abs(left) > 0.05f && std::abs(left + 2 * right) < 0.001f) {
                dispatch_semaphore_signal(heard);
                break;
            }
        }
    }];
    for (unsigned i = 0; i < 12; ++i) [audio play:signal];
    bool received = dispatch_semaphore_wait(heard, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
    [player removeTapOnBus:0];
    return received;
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        EchoAudio *audio = [EchoAudio new];
        NSData *silence = [NSMutableData dataWithLength:960 * 2 * sizeof(int16_t)];
        NSMutableData *signal = [NSMutableData dataWithLength:silence.length];
        auto samples = (int16_t *)signal.mutableBytes;
        for (int i = 0; i < 960; ++i) {
            samples[2 * i] = i % 48 < 24 ? 4096 : -4096;
            samples[2 * i + 1] = -samples[2 * i] / 2;
        }
        bool first = renderAfterInterruption(audio, silence, signal);
        bool second = first && renderAfterInterruption(audio, silence, signal);
        [audio stop];
        printf("%s  Stereo playback resumes on the next packet after repeated Core Audio interruptions.\n",
               second ? "PASS" : "FAIL");
        return second ? 0 : 1;
    }
}
