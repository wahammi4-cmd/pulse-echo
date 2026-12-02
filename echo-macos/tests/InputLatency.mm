#import "InputLatency.hpp"
#include <cstdio>

static CVPixelBufferRef chartBuffer() {
    CVPixelBufferRef pixel=nullptr;
    if(CVPixelBufferCreate(nullptr,160,100,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                           nullptr,&pixel)!=kCVReturnSuccess) return nullptr;
    if(CVPixelBufferLockBaseAddress(pixel,0)!=kCVReturnSuccess) {CVPixelBufferRelease(pixel);return nullptr;}
    auto *y=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixel,0));
    size_t stride=CVPixelBufferGetBytesPerRowOfPlane(pixel,0);
    y[10*stride+10]=235;y[10*stride+20]=16;y[10*stride+30]=126;y[10*stride+40]=71;
    y[50*stride+80]=16;
    CVPixelBufferUnlockBaseAddress(pixel,0);
    return pixel;
}

static bool checkPolicies(InputLatencyRun &run) {
    ChartCenter center=ChartCenter::black;
    for(size_t i=0;i<12;++i) {
        const bool paced=i<6;
        const double base=100+i;
        for(int frame=0;frame<3;++frame) run.decoded({center,base+.001*frame});
        if(run.usesPacing()!=paced) return false;
        run.presented({center,base},base+.01,paced);
        if(!run.startKey(base+.03)) return false;
        center=center==ChartCenter::black?ChartCenter::white:ChartCenter::black;
        const LatencyMarker changed{center,base+.07};
        run.decoded(changed);
        if(run.presented({center,base+.02},base+.08,paced)!=InputLatencyRun::Result::unchanged)
            return false; // This drawable contained a frame decoded before the key.
        if(run.presented(changed,base+.09,!paced)!=InputLatencyRun::Result::unchanged)
            return false; // Completion left over from the other policy.
        if(run.presented(changed,base+.10,paced)!=InputLatencyRun::Result::recorded) return false;
    }
    return run.complete();
}

int main(int argc,char **argv) {
    if(argc!=2) return 1;
    @autoreleasepool {
        NSString *path=[NSString stringWithUTF8String:argv[1]];
        if(![NSFileManager.defaultManager createFileAtPath:path contents:nil attributes:nil]) return 1;
        auto *log=[NSFileHandle fileHandleForWritingAtPath:path];
        if(!log) return 1;
        InputLatencyRun run(log);
        CVPixelBufferRef chart=chartBuffer();
        if(!chart || readLatencyChart(chart)!=ChartCenter::black || run.startKey(0.1)) return 1;
        DisplayFrames frames;
        for(int i=0;i<8;++i) frames.enqueue(chart,{ChartCenter::black,10.+i*.005});
        for(int i=5;i<8;++i) {
            LatencyMarker marker;
            auto frame=frames.take(marker,10.04,true);
            if(!frame || marker.decodedAt!=10.+i*.005) return 1;
            CVPixelBufferRelease(frame);
        }
        LatencyMarker marker;
        if(frames.take(marker,20.,true))return 1;
        frames.enqueue(chart,{ChartCenter::black,20.});
        if(frames.take(marker,20.005,true))return 1;
        auto single=frames.take(marker,20.018,true);
        if(!single)return 1;
        CVPixelBufferRelease(single);
        frames.enqueue(chart,{ChartCenter::black,21.});
        frames.enqueue(chart,{ChartCenter::white,21.01});
        auto fast=frames.take(marker,21.011,false);
        if(!fast||marker.center!=ChartCenter::white)return 1;
        CVPixelBufferRelease(fast);
        CVPixelBufferRelease(chart);
        if(!checkPolicies(run)) return 1;
        NSString *contents=[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nullptr];
        if(![contents hasPrefix:@"paced3,1,40.000,70.000\n"] ||
           ![contents hasSuffix:@"latest,6,40.000,70.000\n"]) return 1;
        puts("PASS  Three-frame limit, one-frame prefill, latest mode, chart detection and optical response");
    }
    return 0;
}
