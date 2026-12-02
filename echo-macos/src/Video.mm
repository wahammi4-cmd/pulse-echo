#import "Echo.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CABase.h>
#import <IOKit/graphics/IOGraphicsTypes.h>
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
static CGSize nativePanelPixels(CGDirectDisplayID display) {
    if(!display || !CGDisplayIsBuiltin(display)) return CGSizeZero;
    NSDictionary *options=@{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes:@YES};
    CFArrayRef modes=CGDisplayCopyAllDisplayModes(display,(__bridge CFDictionaryRef)options);
    if(!modes)return CGSizeZero;
    CGSize output=CGSizeZero;
    for(CFIndex i=0;i<CFArrayGetCount(modes);i++) {
        auto mode=(CGDisplayModeRef)CFArrayGetValueAtIndex(modes,i);
        if(!(CGDisplayModeGetIOFlags(mode)&kDisplayModeNativeFlag))continue;
        CGSize size=CGSizeMake(CGDisplayModeGetPixelWidth(mode),CGDisplayModeGetPixelHeight(mode));
        if(output.width>0&&!CGSizeEqualToSize(size,output)){output=CGSizeZero;break;}
        output=size;
    }
    CFRelease(modes);return output;
}
@implementation EchoVideo {
    std::unique_ptr<TransportStream> _ts;
    std::mutex _decoderMutex;
    VTDecompressionSessionRef _decoder;
    CMVideoFormatDescriptionRef _format;
    std::vector<uint8_t> _sps,_pps;
    DisplayFrames _frames;
    std::unique_ptr<InputLatencyRun> _latencyRun;
    uint64_t _latencyGeneration;
    CGSize _decodedSize;
    __weak MTKView *_view;
    CGDirectDisplayID _panelDisplay;
    CGSize _panelPixels;
    BOOL _visible, _stopped;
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
        view.preferredFramesPerSecond=60;view.paused=NO;view.enableSetNeedsDisplay=NO;
        view.autoResizeDrawable=YES; view.delegate=self;
        CAMetalLayer *layer=(CAMetalLayer *)view.layer;
        if(![layer isKindOfClass:CAMetalLayer.class]) return nil;
        layer.displaySyncEnabled=YES;layer.maximumDrawableCount=3;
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
        view.postsFrameChangedNotifications=YES;
        [center addObserver:self selector:@selector(geometryChanged:) name:NSViewFrameDidChangeNotification object:view];
        [center addObserver:self selector:@selector(geometryChanged:) name:NSWindowDidChangeScreenNotification object:view.window];
        [center addObserver:self selector:@selector(geometryChanged:) name:NSWindowDidChangeBackingPropertiesNotification object:view.window];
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
        LatencyMarker marker{ChartCenter::absent,decodedAt};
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
        _frames.enqueue(pixel,marker);
        CGSize size=CGSizeMake(CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel));
        if(!CGSizeEqualToSize(_decodedSize,size)) {
            _decodedSize=size;
            __weak EchoVideo *weakSelf=self;
            dispatch_async(dispatch_get_main_queue(),^{[weakSelf geometryChanged:nil];});
        }
        ++_decoded;
    }
}
- (CGSize)decodedSize { @synchronized(self) { return _decodedSize; } }
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}
- (void)geometryChanged:(NSNotification *)note {
    MTKView *view=_view;
    NSWindow *window=view.window;
    NSScreen *screen=window.screen;
    CGSize source;
    @synchronized(self){if(_stopped)return;source=_decodedSize;}
    if(!screen || !window || NSIsEmptyRect(view.bounds))return;
    CGDirectDisplayID display=[screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    if(display!=_panelDisplay){_panelDisplay=display;_panelPixels=nativePanelPixels(display);}
    NSRect desktop=[window convertRectToScreen:[view convertRect:view.bounds toView:nil]];
    NSSize backing=[view convertSizeToBacking:view.bounds.size];
    NSRect area=screen.frame;
    BOOL spansPanel=fabs(NSMinX(desktop)-NSMinX(area))<1 && fabs(NSMaxX(desktop)-NSMaxX(area))<1
                   && desktop.size.height>=.94*area.size.height && area.size.height>0;
    if(spansPanel && _panelPixels.width>0 && source.width==_panelPixels.width && backing.width>source.width+1) {
        // Use the native framebuffer for a native-width stream on a scaled internal panel.
        // The view's point geometry, safe area and input coordinates stay in AppKit.
        CGSize target=CGSizeMake(_panelPixels.width,round(_panelPixels.height*desktop.size.height/area.size.height));
        if(target.height>=source.height && target.height-source.height<=.04*_panelPixels.height) {
            view.autoResizeDrawable=NO;
            if(!CGSizeEqualToSize(view.drawableSize,target))view.drawableSize=target;
            return;
        }
    }
    if(!view.autoResizeDrawable){view.autoResizeDrawable=YES;view.drawableSize=backing;}
}
- (void)visibilityChanged:(NSNotification *)notification {
    NSWindow *window=_view.window;
    if(notification.object!=window) return;
    @synchronized(self) {
        _visible=(window.occlusionState&NSWindowOcclusionStateVisible)!=0;
        if(!_visible)_frames.clear();
    }
}
- (void)drawInMTKView:(MTKView *)view {
    CVImageBufferRef pixel=nullptr;
    LatencyMarker marker;
    uint64_t runID=0;
    bool paced=true;
    @synchronized(self) {
        if(!_visible||_stopped)return;
        if(_latencyRun && _latencyRun->hasChart()){runID=_latencyGeneration;paced=_latencyRun->usesPacing();}
        pixel=_frames.take(marker,CACurrentMediaTime(),paced);
    }
    if(!pixel)return;
    id<CAMetalDrawable> drawable=view.currentDrawable;
    if(!drawable){CVPixelBufferRelease(pixel);return;}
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
    if(!commands)return;
    [_ci render:composite toMTLTexture:drawable.texture commandBuffer:commands
         bounds:bounds colorSpace:_color];
    __weak EchoVideo *weakSelf=self;
    [drawable addPresentedHandler:^(id<MTLDrawable> shown){
        EchoVideo *strong=weakSelf;
        if(strong && shown.presentedTime>0) {
            ++strong->_presented;
            if(runID) [strong latencyPresented:marker time:shown.presentedTime paced:paced generation:runID];
        }
    }];
    [commands presentDrawable:drawable];[commands commit];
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
- (void)latencyPresented:(LatencyMarker)marker time:(double)time paced:(bool)paced generation:(uint64_t)runID {
    @synchronized(self) {
        if(!_latencyRun || _latencyGeneration!=runID) return;
        auto result=_latencyRun->presented(marker,time,paced);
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
        _stopped=YES;
        _latencyRun.reset();
        _frames.clear();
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
