#import "Echo.h"
#include <atomic>

@implementation EchoAudio {
    AVAudioEngine *_out,*_in;
    AVAudioPlayerNode *_player;
    AVAudioFormat *_speaker;
    std::atomic<int> _pending;
}
- (instancetype)init {
    if((self=[super init])) _pending=0;
    return self;
}
- (void)play:(NSData *)data {
    if(data.length<4 || data.length%4) return;
    if(!_out) {
        _out=[[AVAudioEngine alloc] init]; _player=[[AVAudioPlayerNode alloc] init];
        _speaker=[[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
        [_out attachNode:_player]; [_out connect:_player to:_out.mainMixerNode format:_speaker];
        if(![_out startAndReturnError:nullptr]) {_out=nil; _player=nil; return;}
        [_player play];
    }
    NSUInteger frames=data.length/4;
    if(frames>24000 || _pending.load()>12000) return;
    auto buffer=[[AVAudioPCMBuffer alloc] initWithPCMFormat:_speaker frameCapacity:(AVAudioFrameCount)frames];
    buffer.frameLength=(AVAudioFrameCount)frames;
    auto samples=(const int16_t*)data.bytes;
    for(NSUInteger c=0;c<2;++c) {
        float *channel=buffer.floatChannelData[c];
        for(NSUInteger i=0;i<frames;++i) channel[i]=samples[i*2+c]*(1.f/32768.f);
    }
    _pending+=(int)frames;
    __weak EchoAudio *weakSelf=self;
    [_player scheduleBuffer:buffer completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
         completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type){
        EchoAudio *strong=weakSelf; if(strong) strong->_pending-=(int)frames;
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
- (void)stop { [self stopMic]; [_player stop]; [_out stop]; _out=nil; _player=nil; }
@end
