#import "Echo.h"
#include <atomic>
#include <memory>

@implementation EchoAudio {
    AVAudioEngine *_out,*_in;
    AVAudioPlayerNode *_player;
    AVAudioFormat *_speaker;
    std::shared_ptr<std::atomic<int>> _pending;
    NSTimeInterval _retryOutputAt;
}
- (void)stopOutput {
    [_player stop];
    [_out stop];
    _player=nil;
    _out=nil;
    _pending.reset();
}
- (void)play:(NSData *)data {
    NSUInteger frames=data.length/4;
    if(!frames || frames>24000 || data.length%4) return;
    // Core Audio can stop the engine when the output device changes or wakes.
    if(_out && (!_out.running || !_player.playing)) [self stopOutput];
    if(!_out) {
        NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
        if(now<_retryOutputAt) return;
        _out=[[AVAudioEngine alloc] init];
        if(!_speaker) _speaker=[[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
        AVAudioFormat *device=[_out.outputNode outputFormatForBus:0];
        if(device.sampleRate<=0 || !device.channelCount) {
            [self stopOutput];
            _retryOutputAt=now+1;
            return;
        }
        _player=[[AVAudioPlayerNode alloc] init];
        [_out attachNode:_player];
        [_out connect:_player to:_out.mainMixerNode format:_speaker];
        if(![_out startAndReturnError:nullptr]) {
            [self stopOutput];
            _retryOutputAt=now+1;
            return;
        }
        _retryOutputAt=0;
        _pending=std::make_shared<std::atomic<int>>(0);
        [_player play];
    }
    // Late completions from a previous device must only release its own queue.
    auto pending=_pending;
    if(pending->load()>12000) return;
    auto buffer=[[AVAudioPCMBuffer alloc] initWithPCMFormat:_speaker frameCapacity:(AVAudioFrameCount)frames];
    buffer.frameLength=(AVAudioFrameCount)frames;
    auto samples=(const int16_t*)data.bytes;
    for(NSUInteger c=0;c<2;++c) {
        float *channel=buffer.floatChannelData[c];
        for(NSUInteger i=0;i<frames;++i) channel[i]=samples[i*2+c]*(1.f/32768.f);
    }
    pending->fetch_add((int)frames);
    [_player scheduleBuffer:buffer completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
         completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type){
        pending->fetch_sub((int)frames);
    }];
}
- (BOOL)startMic:(NSError **)error {
    if(_in) return YES;
    _in=[[AVAudioEngine alloc] init];
    AVAudioInputNode *node=_in.inputNode;
    AVAudioFormat *source=[node outputFormatForBus:0];
    AVAudioFormat *target=[[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                               sampleRate:48000 channels:1 interleaved:NO];
    if(source.sampleRate<=0 || source.channelCount==0) {_in=nil; return NO;}
    AVAudioConverter *converter=[[AVAudioConverter alloc] initFromFormat:source toFormat:target];
    if(!converter) {_in=nil; return NO;}
    __weak EchoAudio *weakSelf=self;
    [node installTapOnBus:0 bufferSize:960 format:source block:^(AVAudioPCMBuffer *input,AVAudioTime *when){
        @autoreleasepool {
            EchoAudio *strong=weakSelf; if(!strong) return;
            AVAudioFrameCount cap=(AVAudioFrameCount)ceil(input.frameLength*48000.0/source.sampleRate)+64;
            AVAudioPCMBuffer *pcm=[[AVAudioPCMBuffer alloc] initWithPCMFormat:target frameCapacity:cap];
            __block BOOL used=NO;
            NSError *conversion=nil;
            AVAudioConverterOutputStatus status=[converter convertToBuffer:pcm error:&conversion
                                         withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount packets,AVAudioConverterInputStatus *state){
                if(used) { *state=AVAudioConverterInputStatus_NoDataNow; return nil; }
                used=YES; *state=AVAudioConverterInputStatus_HaveData; return input;
            }];
            if(status!=AVAudioConverterOutputStatus_Error && pcm.frameLength && strong.micBytes) {
                strong.micBytes([NSData dataWithBytes:pcm.int16ChannelData[0] length:2*pcm.frameLength]);
            }
        }
    }];
    if(![_in startAndReturnError:error]) { [self stopMic]; return NO; }
    return YES;
}
- (void)stopMic { if(_in) { [_in.inputNode removeTapOnBus:0]; [_in stop]; _in=nil; } }
- (void)stop { [self stopMic]; [self stopOutput]; _retryOutputAt=0; }
@end
