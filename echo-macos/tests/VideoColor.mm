#import "Echo.h"
#import <CoreImage/CoreImage.h>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>

// Exercise the same callback used for a VideoToolbox output buffer.
@interface EchoVideo (ColorTest)
- (void)gotPixel:(CVImageBufferRef)pixel;
@end

struct ColorCase {
    const char *name;
    int inputMatrix, expectedMatrix;
    uint8_t y, cb, cr;
    std::array<int, 3> rgb;
};

static bool check(const ColorCase &test, EchoVideo *video, CIContext *ci, CGColorSpaceRef srgb) {
    CVPixelBufferRef frame=nullptr;
    NSDictionary *attributes=@{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    CVReturn status=CVPixelBufferCreate(nullptr, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       (__bridge CFDictionaryRef)attributes, &frame);
    if(status!=kCVReturnSuccess) return false;
    if(CVPixelBufferLockBaseAddress(frame,0)!=kCVReturnSuccess) { CFRelease(frame); return false; }
    auto *luma=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame,0));
    auto *chroma=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame,1));
    for(size_t row=0;row<16;++row)
        memset(luma+row*CVPixelBufferGetBytesPerRowOfPlane(frame,0),test.y,16);
    for(size_t row=0;row<8;++row) {
        uint8_t *uv=chroma+row*CVPixelBufferGetBytesPerRowOfPlane(frame,1);
        for(size_t x=0;x<16;x+=2) { uv[x]=test.cb; uv[x+1]=test.cr; }
    }
    CVPixelBufferUnlockBaseAddress(frame,0);
    CVBufferSetAttachment(frame,kCVImageBufferYCbCrMatrixKey,CVYCbCrMatrixGetStringForIntegerCodePoint(test.inputMatrix),kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_sRGB,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    [video gotPixel:frame];

    CFStringRef matrix=(CFStringRef)CVBufferCopyAttachment(frame,kCVImageBufferYCbCrMatrixKey,nullptr);
    bool ok=matrix && CVYCbCrMatrixGetIntegerCodePointForString(matrix)==test.expectedMatrix;
    if(matrix) CFRelease(matrix);
    std::array<uint8_t,4> pixel{};
    [ci render:[CIImage imageWithCVPixelBuffer:frame] toBitmap:pixel.data() rowBytes:4
        bounds:CGRectMake(7,7,1,1) format:kCIFormatRGBA8 colorSpace:srgb];
    for(size_t i=0;i<3;++i) ok=ok && std::abs(pixel[i]-test.rgb[i])<=2;
    printf("%s  %s  RGB(%u, %u, %u)\n",ok?"PASS":"FAIL",test.name,pixel[0],pixel[1],pixel[2]);
    CFRelease(frame);
    return ok;
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
        if(!device) return 1;
        MTKView *view=[[MTKView alloc] initWithFrame:NSZeroRect device:device];
        EchoVideo *video=[[EchoVideo alloc] initWithView:view];
        if(!video) return 1;
        view.paused=YES;
        CIContext *context=[CIContext contextWithMTLDevice:device];
        CGColorSpaceRef srgb=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        ColorCase cases[]={
            {"BT.470 B/G green",5,6,145,54,34,{0,255,0}},
            {"BT.601 gray",6,6,126,128,128,{128,128,128}},
            {"BT.709 green",1,1,173,42,26,{0,255,0}},
        };
        bool passed=true;
        for(const auto &test : cases) if(!check(test,video,context,srgb)) passed=false;
        [video stop];
        CGColorSpaceRelease(srgb);
        return passed?0:1;
    }
}
