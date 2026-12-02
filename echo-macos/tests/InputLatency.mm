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
        const bool fifo=i<6;
        const double base=100+i;
        for(int frame=0;frame<3;++frame) run.decoded({center,base+.001*frame});
        if(run.usesFifo()!=fifo) return false;
        run.presented({center,base},base+.01,fifo);
        if(!run.startKey(base+.03)) return false;
        center=center==ChartCenter::black?ChartCenter::white:ChartCenter::black;
        const LatencyMarker changed{center,base+.07};
        run.decoded(changed);
        if(run.presented({center,base+.02},base+.08,fifo)!=InputLatencyRun::Result::unchanged)
            return false; // This drawable contained a frame decoded before the key.
        if(run.presented(changed,base+.09,!fifo)!=InputLatencyRun::Result::unchanged)
            return false; // Completion left over from the other policy.
        if(run.presented(changed,base+.10,fifo)!=InputLatencyRun::Result::recorded) return false;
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
        for(int i=0;i<8;++i) run.enqueue(chart,{ChartCenter::black,double(i)});
        for(int i=2;i<8;++i) {
            LatencyMarker marker;
            auto frame=run.take(marker);
            if(!frame || marker.decodedAt!=i) return 1;
            CVPixelBufferRelease(frame);
        }
        CVPixelBufferRelease(chart);
        if(!checkPolicies(run)) return 1;
        NSString *contents=[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nullptr];
        if(![contents hasPrefix:@"fifo6,1,40.000,70.000\n"] ||
           ![contents hasSuffix:@"latest,6,40.000,70.000\n"]) return 1;
        puts("PASS  Chart detection, bounded FIFO and optical response for both playback policies");
    }
    return 0;
}
