#import "Echo.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CABase.h>
#import <arpa/inet.h>
#include <memory>
#include <atomic>
#include <mutex>
#include "TransportStream.hpp"
#include "InputLatency.hpp"

@interface EchoVideo()
- (void)gotPixel:(CVImageBufferRef)pixel;
- (void)picture:(const std::vector<uint8_t>&)bytes;
@end
static void decoded(void *ctx,void *,OSStatus status,VTDecodeInfoFlags,CVImageBufferRef pixel,CMTime,CMTime) {
    if(status==noErr && pixel) [(__bridge EchoVideo *)ctx gotPixel:pixel];
}
@implementation EchoVideo {
    std::unique_ptr<TransportStream> _ts;
    std::mutex _decoderMutex;
    VTDecompressionSessionRef _decoder;
    CMVideoFormatDescriptionRef _format;
    std::vector<uint8_t> _sps,_pps;
    CVPixelBufferRef _latestFrame;
    LatencyMarker _latestMarker;
    std::unique_ptr<InputLatencyRun> _latencyRun;
    uint64_t _latencyGeneration;
    CGSize _decodedSize;
    __weak MTKView *_view;
    CAMetalLayer *_layer;
    dispatch_queue_t _renderer;
    BOOL _visible, _drawQueued, _stopped;
    uint64_t _nextSubmission, _inFlight;
    double _submittedAt;
    std::atomic<uint64_t> _received,_decoded,_presented;
    id<MTLCommandQueue> _queue;
    CIContext *_ci;
    CGColorSpaceRef _color;
    BOOL _reported, _waitingForIDR;
}
- (instancetype)initWithView:(MTKView *)view {
    if((self=[super init])) {
        _received=0; _decoded=0; _presented=0; _waitingForIDR=YES;
        _view=view;
        view.device=MTLCreateSystemDefaultDevice();
        _queue=[view.device newCommandQueue];
        if(!_queue) return nil;
        view.framebufferOnly=NO; view.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
        // The stream itself supplies the frame clock. Drawing only on a second,
        // independent 60 Hz tick loses frames on both sides of a jittery arrival.
        view.paused=YES; view.enableSetNeedsDisplay=NO;
        view.autoResizeDrawable=YES; view.delegate=self;
        _layer=(CAMetalLayer *)view.layer;
        if(![_layer isKindOfClass:CAMetalLayer.class]) return nil;
        _layer.displaySyncEnabled=YES;
        _renderer=dispatch_queue_create("Echo.video.render",dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0));
        _visible=(view.window.occlusionState&NSWindowOcclusionStateVisible)!=0;
        _color=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        view.colorspace=_color;
        // The host sends an 8-bit SDR desktop. Resample its sRGB code values so
        // fine black strokes retain their contrast on scaled Retina displays.
        _ci=[CIContext contextWithMTLDevice:view.device options:@{
            kCIContextWorkingColorSpace:(__bridge id)_color,
            kCIContextWorkingFormat:@(kCIFormatRGBA8),
            kCIContextCacheIntermediates:@NO
        }];
        __weak EchoVideo *weakSelf=self;
        _ts=std::make_unique<TransportStream>([weakSelf](const auto &picture){[weakSelf picture:picture];});
        NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(endHiddenMeasurement:)
                       name:NSApplicationDidResignActiveNotification object:NSApp];
        [center addObserver:self selector:@selector(endHiddenMeasurement:)
                       name:NSWindowDidMiniaturizeNotification object:view.window];
        [center addObserver:self selector:@selector(visibilityChanged:)
                       name:NSWindowDidChangeOcclusionStateNotification object:view.window];
    }
    return self;
}
- (void)notify:(NSString *)s {
    if(!_reported && self.failure) { _reported=YES; self.failure(s); }
}
- (void)clearDecoder {
    if(_decoder) {
        VTDecompressionSessionWaitForAsynchronousFrames(_decoder);
        VTDecompressionSessionInvalidate(_decoder); CFRelease(_decoder); _decoder=nullptr;
    }
    if(_format) {CFRelease(_format); _format=nullptr;}
    _waitingForIDR=YES;
}
- (BOOL)prepareDecoder {
    if(_decoder) return YES;
    if(_sps.empty() || _pps.empty()) return NO;
    const uint8_t *sets[]={_sps.data(),_pps.data()}; const size_t lengths[]={_sps.size(),_pps.size()};
    OSStatus status=CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,2,sets,lengths,4,&_format);
    if(status) return NO;
    NSDictionary *spec=@{(__bridge id)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder:@YES};
    NSDictionary *attrs=@{(__bridge id)kCVPixelBufferMetalCompatibilityKey:@YES,
                          (__bridge id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    VTDecompressionOutputCallbackRecord callback={decoded,(__bridge void *)self};
    status=VTDecompressionSessionCreate(kCFAllocatorDefault,_format,(__bridge CFDictionaryRef)spec,
                                        (__bridge CFDictionaryRef)attrs,&callback,&_decoder);
    if(status) { [self clearDecoder]; [self notify:[NSString stringWithFormat:@"VideoToolbox could not start hardware H.264 decoding (%d).",(int)status]]; return NO; }
    VTSessionSetProperty(_decoder,kVTDecompressionPropertyKey_RealTime,kCFBooleanTrue);
    return YES;
}
- (void)feed:(NSData *)data {
    std::lock_guard<std::mutex> lock(_decoderMutex);
    if(_ts) _ts->feed((const uint8_t*)data.bytes,data.length);
}
- (void)picture:(const std::vector<uint8_t>&)bytes {
    NSMutableData *avcc=[NSMutableData dataWithCapacity:bytes.size()];
    BOOL image=NO,key=NO;
    TransportStream::nalUnits(bytes,[&](const uint8_t* p,size_t n){
        int kind=p[0]&31;
        if(kind==7 || kind==8) {
            auto &param=(kind==7)?_sps:_pps;
            if(param.size()!=n || !std::equal(param.begin(),param.end(),p)) {
                [self clearDecoder]; param.assign(p,p+n);
            }
        } else if(kind>=1 && kind<=5) {
            image=YES; if(kind==5) key=YES;
            uint32_t big=htonl((uint32_t)n); [avcc appendBytes:&big length:4]; [avcc appendBytes:p length:n];
        }
    });
    if(!image) return;
    ++_received;
    if((_waitingForIDR&&!key) || ![self prepareDecoder]) return;
    if(key) _waitingForIDR=NO;
    CMBlockBufferRef block=nullptr; CMSampleBufferRef sample=nullptr;
    size_t size=avcc.length;
    OSStatus status=CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,nullptr,size,kCFAllocatorDefault,nullptr,
                                                       0,size,0,&block);
    if(!status) status=CMBlockBufferReplaceDataBytes(avcc.bytes,block,0,size);
    if(!status) status=CMSampleBufferCreateReady(kCFAllocatorDefault,block,_format,1,0,nullptr,1,&size,&sample);
    if(!status) status=VTDecompressionSessionDecodeFrame(_decoder,sample,kVTDecodeFrame_EnableAsynchronousDecompression,
                                                         nullptr,nullptr);
    if(sample) CFRelease(sample);
    if(block) CFRelease(block);
    if(status) { [self clearDecoder]; }
}
- (void)gotPixel:(CVImageBufferRef)pixel {
    double decodedAt=CACurrentMediaTime();
    // H.273 matrices 5 and 6 use the same coefficients. Core Image recognizes
    // ITU_R_601_4 (6), but falls back to HD coefficients for VideoToolbox's #5.
    CFStringRef matrix=(CFStringRef)CVBufferCopyAttachment(pixel,kCVImageBufferYCbCrMatrixKey,nullptr);
    if(matrix) {
        if(CVYCbCrMatrixGetIntegerCodePointForString(matrix)==5)
            CVBufferSetAttachment(pixel,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                                  kCVAttachmentMode_ShouldPropagate);
        CFRelease(matrix);
    }
    @synchronized(self) {
        if(_stopped) return;
        LatencyMarker marker;
        if(_latencyRun) {
            bool hadChart=_latencyRun->hasChart();
            marker={readLatencyChart(pixel),decodedAt};
            if(hadChart && marker.center==ChartCenter::absent) {
                _latencyRun.reset();
                [self reportLatency:@"The test chart left the desktop. Measurement stopped."];
            } else {
                _latencyRun->decoded(marker);
                if(!hadChart && _latencyRun->hasChart()) [self reportLatency:_latencyRun->progress()];
            }
        }
        if(_latestFrame) CVPixelBufferRelease(_latestFrame);
        _latestFrame=nullptr;
        if(_latencyRun && _latencyRun->usesFifo()) {
            _latencyRun->enqueue(pixel,marker);
        } else {
            // Normal desktop playback always shows the newest input response.
            _latestFrame=CVPixelBufferRetain(pixel);
            _latestMarker=marker;
        }
        _decodedSize=CGSizeMake(CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel));
        ++_decoded;
        [self scheduleRenderLockedAt:decodedAt];
    }
}
- (CGSize)decodedSize { @synchronized(self) { return _decodedSize; } }
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}
- (void)drawInMTKView:(MTKView *)view {
    @synchronized(self) { [self scheduleRenderLockedAt:CACurrentMediaTime()]; }
}
- (void)visibilityChanged:(NSNotification *)notification {
    NSWindow *window=_view.window;
    if(notification.object!=window) return;
    @synchronized(self) {
        _visible=(window.occlusionState&NSWindowOcclusionStateVisible)!=0;
        if(_visible) [self scheduleRenderLockedAt:CACurrentMediaTime()];
        else _inFlight=0;
    }
}
// Call under @synchronized(self). There is one Metal submission and one
// replaceable decoded frame. A hidden or skipped drawable may have no callback.
- (void)scheduleRenderLockedAt:(double)now {
    if(_stopped || !_visible || _drawQueued ||
       (!_latestFrame && !(_latencyRun && _latencyRun->usesFifo()))) return;
    if(_inFlight && now-_submittedAt<.10) return;
    _drawQueued=YES;
    __weak EchoVideo *weakSelf=self;
    dispatch_async(_renderer,^{ @autoreleasepool { [weakSelf renderAvailableFrame]; } });
}
- (void)finishSubmission:(uint64_t)submission {
    @synchronized(self) {
        if(_inFlight!=submission) return;
        _inFlight=0;
        [self scheduleRenderLockedAt:CACurrentMediaTime()];
    }
}
- (void)renderAvailableFrame {
    CVImageBufferRef pixel=nullptr;
    LatencyMarker marker;
    uint64_t runID=0;
    bool fifo=false;
    // nextDrawable can wait for the compositor. Neither input nor decoding
    // waits with it. Choose the frame only after the texture is available.
    id<CAMetalDrawable> drawable=[_layer nextDrawable];
    @synchronized(self) {
        if(!drawable || !_visible || _stopped) { _drawQueued=NO; return; }
        if(_latencyRun) {runID=_latencyGeneration;fifo=_latencyRun->usesFifo();}
        if(fifo) {
            pixel=_latencyRun->take(marker);
        } else {
            pixel=_latestFrame;_latestFrame=nullptr;marker=_latestMarker;
        }
        if(!pixel) { _drawQueued=NO; return; }
    }
    CIImage *img=[CIImage imageWithCVPixelBuffer:pixel]; CVPixelBufferRelease(pixel);
    CGSize out=CGSizeMake(drawable.texture.width,drawable.texture.height);
    CGFloat scale=MIN(out.width/img.extent.size.width,out.height/img.extent.size.height);
    CIImage *scaled=img;
    if(scale!=1.0)
        scaled=[img imageByApplyingFilter:@"CILanczosScaleTransform"
                      withInputParameters:@{kCIInputScaleKey:@(scale),kCIInputAspectRatioKey:@1}];
    CGFloat x=round((out.width-scaled.extent.size.width)/2.0),y=round((out.height-scaled.extent.size.height)/2.0);
    scaled=[scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(x,y)];
    CGRect bounds=CGRectMake(0,0,out.width,out.height);
    CIImage *composite=CGRectContainsRect(scaled.extent,bounds)
        ? [scaled imageBySettingAlphaOneInExtent:bounds]
        : [scaled imageByCompositingOverImage:[CIImage imageWithColor:CIColor.blackColor]];
    id<MTLCommandBuffer> commands=[_queue commandBuffer];
    if(!commands) { @synchronized(self) { _drawQueued=NO; } return; }
    [_ci render:composite toMTLTexture:drawable.texture commandBuffer:commands
         bounds:bounds colorSpace:_color];
    uint64_t submission=++_nextSubmission;
    __weak EchoVideo *weakSelf=self;
    [drawable addPresentedHandler:^(id<MTLDrawable> shown){
        EchoVideo *strong=weakSelf;
        if(strong && shown.presentedTime>0) {
            ++strong->_presented;
            if(runID) [strong latencyPresented:marker time:shown.presentedTime fifo:fifo generation:runID];
        }
        [strong finishSubmission:submission];
    }];
    [commands addCompletedHandler:^(id<MTLCommandBuffer> result){
        if(result.status==MTLCommandBufferStatusError) [weakSelf finishSubmission:submission];
    }];
    @synchronized(self) {
        _drawQueued=NO;
        if(_stopped || !_visible) return;
        _inFlight=submission;
        _submittedAt=CACurrentMediaTime();
        [commands presentDrawable:drawable]; [commands commit];
    }
}
- (NSArray<NSNumber *> *)counts { return @[@(_received.load()),@(_decoded.load()),@(_presented.load())]; }
- (void)reportLatency:(NSString *)message {
    void (^report)(NSString *)=self.latencyStatus;
    if(report) dispatch_async(dispatch_get_main_queue(),^{ report(message); });
}
- (void)endHiddenMeasurement:(NSNotification *)notification {
    if(notification.object!=NSApp && notification.object!=_view.window) return;
    @synchronized(self) {
        if(!_latencyRun) return;
        _latencyRun.reset();
        [self reportLatency:@"Echo left the foreground. Input latency measurement stopped."];
    }
}
- (void)beginLatencyMeasurement {
    uint64_t runID;
    @synchronized(self) {
        if(_latencyRun) {
            _latencyRun.reset();
            [self reportLatency:@"Input latency measurement canceled."];
            return;
        }
        NSFileManager *files=NSFileManager.defaultManager;
        NSURL *library=[files URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *folder=[library URLByAppendingPathComponent:@"Logs/Echo" isDirectory:YES];
        NSURL *url=[folder URLByAppendingPathComponent:@"input-latency.csv"];
        NSString *header=@"queue_policy,sample,input_to_decode_ms,input_to_display_ms\n";
        NSError *error=nil;
        NSFileHandle *file=nil;
        if(folder && [files createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:&error] &&
           [header writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error])
            file=[NSFileHandle fileHandleForWritingToURL:url error:&error];
        if(!file || ![file seekToEndReturningOffset:nullptr error:&error]) {
            [self reportLatency:@"Could not create the input latency log."];
            return;
        }
        _latencyRun=std::make_unique<InputLatencyRun>(file);
        runID=++_latencyGeneration;
        [self reportLatency:@"Open LatencyChart on Windows. When the chart is detected, press F8 once per sample."];
    }
    __weak EchoVideo *weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,180*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        EchoVideo *video=weakSelf;
        if(!video) return;
        @synchronized(video) {
            if(video->_latencyRun && video->_latencyGeneration==runID) {
                video->_latencyRun.reset();
                [video reportLatency:@"Input latency measurement timed out."];
            }
        }
    });
}
- (void)noteLatencyKeyDown {
    const double now=CACurrentMediaTime();
    uint64_t runID;
    @synchronized(self) {
        if(!_latencyRun) return;
        if(!NSApp.isActive || !_view.window.isKeyWindow ||
           !(_view.window.occlusionState&NSWindowOcclusionStateVisible)) {
            [self reportLatency:@"Bring the Echo desktop to the front before measuring."];
            return;
        }
        if(!_latencyRun->startKey(now)) {
            [self reportLatency:@"Wait for the test square to settle, then press F8 once."];
            return;
        }
        runID=_latencyGeneration;
    }
    __weak EchoVideo *weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        EchoVideo *video=weakSelf;
        if(!video) return;
        @synchronized(video) {
            if(video->_latencyRun && video->_latencyGeneration==runID && video->_latencyRun->pendingKey()==now) {
                video->_latencyRun->abandonKey(CACurrentMediaTime());
                [video reportLatency:@"No visible response to F8. Focus the Windows test chart and try again."];
            }
        }
    });
}
- (void)latencyPresented:(LatencyMarker)marker time:(double)time fifo:(bool)fifo generation:(uint64_t)runID {
    @synchronized(self) {
        if(!_latencyRun || _latencyGeneration!=runID) return;
        auto result=_latencyRun->presented(marker,time,fifo);
        if(result==InputLatencyRun::Result::writeError) {
            _latencyRun.reset();
            [self reportLatency:@"Could not write the input latency log."];
        } else if(result==InputLatencyRun::Result::recorded) {
            [self reportLatency:_latencyRun->progress()];
            if(_latencyRun->complete()) _latencyRun.reset();
        }
    }
}
- (void)stop {
    std::lock_guard<std::mutex> lock(_decoderMutex);
    @synchronized(self) {
        _stopped=YES; _inFlight=0;
        _latencyRun.reset();
        if(_latestFrame) CVPixelBufferRelease(_latestFrame);
        _latestFrame=nullptr;
        _decodedSize=CGSizeZero;
    }
    _ts.reset(); [self clearDecoder];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self stop];
    if(_color) CGColorSpaceRelease(_color);
}
@end
