#import "Echo.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/CAMetalLayer.h>
#import <arpa/inet.h>
#include <memory>
#include <atomic>
#include <deque>
#include <mutex>
#include "TransportStream.hpp"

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
    std::deque<CVImageBufferRef> _pendingFrames;
    CGSize _decodedSize;
    BOOL _prefill;
    std::atomic<uint64_t> _received,_decoded,_presented;
    id<MTLCommandQueue> _queue;
    CIContext *_ci;
    CGColorSpaceRef _color;
    BOOL _reported, _waitingForIDR;
}
- (instancetype)initWithView:(MTKView *)view {
    if((self=[super init])) {
        _received=0; _decoded=0; _presented=0; _waitingForIDR=YES;
        _prefill=YES;
        view.device=MTLCreateSystemDefaultDevice();
        _queue=[view.device newCommandQueue];
        if(!_queue) return nil;
        view.framebufferOnly=NO; view.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
        view.preferredFramesPerSecond=60; view.paused=NO; view.enableSetNeedsDisplay=NO;
        view.autoResizeDrawable=YES; view.delegate=self;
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
    if(status) { [self clearDecoder]; [self notify:[NSString stringWithFormat:@"VideoToolbox no pudo abrir H.264 por hardware (%d).",(int)status]]; return NO; }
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
        // Keep short arrival bursts, with at most five refresh intervals of queued latency at 60 Hz.
        if(_pendingFrames.size()>=6) {
            CVPixelBufferRelease(_pendingFrames.front());
            _pendingFrames.pop_front();
        }
        _decodedSize=CGSizeMake(CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel));
        _pendingFrames.push_back(CVPixelBufferRetain(pixel));
        ++_decoded;
    }
}
- (CGSize)decodedSize { @synchronized(self) { return _decodedSize; } }
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}
- (void)drawInMTKView:(MTKView *)view {
    CVImageBufferRef pixel=nullptr;
    @synchronized(self) {
        if(_pendingFrames.empty()) { _prefill=YES; return; }
        if(_prefill && _pendingFrames.size()==1) { _prefill=NO; return; }
        _prefill=NO;
        pixel=_pendingFrames.front();
        _pendingFrames.pop_front();
    }
    if(!pixel) return;
    id<CAMetalDrawable> drawable=view.currentDrawable;
    if(!drawable) {CVPixelBufferRelease(pixel); return;}
    CIImage *img=[CIImage imageWithCVPixelBuffer:pixel]; CVPixelBufferRelease(pixel);
    CGSize out=CGSizeMake(drawable.texture.width,drawable.texture.height);
    CGFloat scale=MIN(out.width/img.extent.size.width,out.height/img.extent.size.height);
    CIImage *scaled=img;
    if(scale!=1.0)
        scaled=[img imageByApplyingFilter:@"CILanczosScaleTransform"
                      withInputParameters:@{kCIInputScaleKey:@(scale),kCIInputAspectRatioKey:@1}];
    CGFloat x=round((out.width-scaled.extent.size.width)/2.0),y=round((out.height-scaled.extent.size.height)/2.0);
    scaled=[scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(x,y)];
    CIImage *composite=[scaled imageByCompositingOverImage:[CIImage imageWithColor:CIColor.blackColor]];
    id<MTLCommandBuffer> commands=[_queue commandBuffer];
    [_ci render:composite toMTLTexture:drawable.texture commandBuffer:commands
         bounds:CGRectMake(0,0,out.width,out.height) colorSpace:_color];
    __weak EchoVideo *weakSelf=self;
    [drawable addPresentedHandler:^(id<MTLDrawable> shown){
        EchoVideo *strong=weakSelf; if(strong && shown.presentedTime>0) ++strong->_presented;
    }];
    [commands presentDrawable:drawable]; [commands commit];
}
- (NSArray<NSNumber *> *)counts { return @[@(_received.load()),@(_decoded.load()),@(_presented.load())]; }
- (void)stop {
    std::lock_guard<std::mutex> lock(_decoderMutex);
    _ts.reset(); [self clearDecoder];
    @synchronized(self) {
        for(CVImageBufferRef frame : _pendingFrames) CVPixelBufferRelease(frame);
        _pendingFrames.clear();
        _decodedSize=CGSizeZero;
        _prefill=YES;
    }
}
- (void)dealloc { [self stop]; if(_color) CGColorSpaceRelease(_color); }
@end
