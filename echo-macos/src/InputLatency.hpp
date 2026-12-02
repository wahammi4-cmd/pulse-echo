#pragma once
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <deque>
#include <vector>

// Only the opt-in diagnostic reads these five luma samples. No pixels are retained in the log.
enum class ChartCenter { absent, transition, black, white };

inline ChartCenter readLatencyChart(CVPixelBufferRef pixel) {
    if(CVPixelBufferGetPixelFormatType(pixel)!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
       CVPixelBufferGetPlaneCount(pixel)<1 ||
       CVPixelBufferLockBaseAddress(pixel,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess)
        return ChartCenter::absent;
    auto *plane=static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixel,0));
    const size_t width=CVPixelBufferGetWidthOfPlane(pixel,0),height=CVPixelBufferGetHeightOfPlane(pixel,0);
    const size_t stride=CVPixelBufferGetBytesPerRowOfPlane(pixel,0);
    ChartCenter result=ChartCenter::absent;
    if(plane && width>=32 && height>=20) {
        const uint8_t *row=plane+(height/10)*stride;
        const std::array<int,4> reference={235,16,126,71};
        bool valid=true;
        for(size_t i=0;i<reference.size();++i)
            if(std::abs(row[width*(i+1)/16]-reference[i])>6) valid=false;
        if(valid) {
            int center=plane[(height/2)*stride+width/2];
            if(center<25) result=ChartCenter::black;
            else if(center>226) result=ChartCenter::white;
            else result=ChartCenter::transition;
        }
    }
    CVPixelBufferUnlockBaseAddress(pixel,kCVPixelBufferLock_ReadOnly);
    return result;
}

struct LatencyMarker {
    ChartCenter center=ChartCenter::absent;
    double decodedAt=0;
};

// A single spare frame absorbs ordinary capture / network jitter. Capping the
// entire queue at three bounds the response delay even during a burst.
class DisplayFrames {
    struct Frame { CVPixelBufferRef pixel; LatencyMarker marker; };
    std::deque<Frame> frames;
    bool primed=false;
    void drop() { CVPixelBufferRelease(frames.front().pixel);frames.pop_front(); }
public:
    DisplayFrames()=default;
    DisplayFrames(const DisplayFrames&)=delete;
    DisplayFrames& operator=(const DisplayFrames&)=delete;
    ~DisplayFrames(){ clear(); }
    void clear(){ while(!frames.empty())drop();primed=false; }
    void enqueue(CVPixelBufferRef pixel,LatencyMarker marker) {
        if(frames.size()==3)drop();
        frames.push_back({CVPixelBufferRetain(pixel),marker});
    }
    CVPixelBufferRef take(LatencyMarker &marker,double now,bool paced) {
        if(frames.empty()){primed=false;return nullptr;}
        while(frames.size()>1 && (!paced || now-frames.front().marker.decodedAt>.065))drop();
        if(paced && !primed && frames.size()==1 && now-frames.front().marker.decodedAt<1./60.)
            return nullptr;
        primed=paced;
        auto frame=frames.front();frames.pop_front();marker=frame.marker;return frame.pixel;
    }
};

struct LatencySample {
    double decodedMs;
    double displayedMs;
};

class InputLatencyRun {
    std::vector<LatencySample> samples;
    __strong NSFileHandle *file;
    unsigned markedFrames=0;
    ChartCenter lastDecoded=ChartCenter::absent,lastShown=ChartCenter::absent,target=ChartCenter::absent;
    double lastDecodedAt=0,lastShownAt=0,sentAt=0,firstChangeAt=0,allowKeyAfter=0;

public:
    static constexpr size_t perPolicy=6;
    explicit InputLatencyRun(NSFileHandle *log): file(log) {}
    InputLatencyRun(const InputLatencyRun&)=delete;
    InputLatencyRun& operator=(const InputLatencyRun&)=delete;
    ~InputLatencyRun() { [file closeAndReturnError:nullptr]; }

    bool hasChart() const { return markedFrames>=3; }
    bool usesPacing() const { return hasChart() && samples.size()<perPolicy; }
    bool complete() const { return samples.size()==2*perPolicy; }
    double pendingKey() const { return sentAt; }
    void abandonKey(double now) { sentAt=0; firstChangeAt=0; allowKeyAfter=now+.30; }

    void decoded(LatencyMarker frame) {
        if(frame.center==ChartCenter::absent) {markedFrames=0;return;}
        if(markedFrames<3) ++markedFrames;
        lastDecoded=frame.center;lastDecodedAt=frame.decodedAt;
        if(sentAt>0 && firstChangeAt==0 && frame.decodedAt>=sentAt && frame.center==target)
            firstChangeAt=frame.decodedAt;
    }

    bool startKey(double now) {
        // A second press can reverse the square before its first transition reaches the display.
        if(sentAt>0) {abandonKey(now);return false;}
        if(!hasChart() || now<allowKeyAfter || now-lastShownAt>.40 || now-lastDecodedAt>.40 ||
           lastDecoded!=lastShown || (lastShown!=ChartCenter::white && lastShown!=ChartCenter::black))
            return false;
        target=lastShown==ChartCenter::white?ChartCenter::black:ChartCenter::white;
        sentAt=now;firstChangeAt=0;
        return true;
    }

    // Old drawable completions can arrive after a switch to another playback policy.
    enum class Result { unchanged, recorded, writeError };
    Result presented(LatencyMarker frame,double time,bool paced) {
        if(!hasChart() || paced!=usesPacing() || time<=lastShownAt) return Result::unchanged;
        lastShown=frame.center;lastShownAt=time;
        if(sentAt<=0 || firstChangeAt<=0 || frame.center!=target || frame.decodedAt<sentAt ||
           time<firstChangeAt) return Result::unchanged;
        LatencySample sample={(firstChangeAt-sentAt)*1000,(time-sentAt)*1000};
        size_t index=samples.size()%perPolicy+1;
        NSString *line=[NSString stringWithFormat:@"%@,%zu,%.3f,%.3f\n",
                        paced?@"paced3":@"latest",index,sample.decodedMs,sample.displayedMs];
        NSData *data=[line dataUsingEncoding:NSUTF8StringEncoding];
        if(![file writeData:data error:nullptr]) return Result::writeError;
        samples.push_back(sample);
        sentAt=0;firstChangeAt=0;allowKeyAfter=time+.17;
        if(samples.size()==perPolicy) {
            lastShown=ChartCenter::absent;lastShownAt=0;
        }
        return Result::recorded;
    }

    NSString *progress() const {
        if(complete()) {
            auto median=[this](size_t start) {
                std::array<double,perPolicy> times;
                for(size_t i=0;i<perPolicy;++i)times[i]=samples[start+i].displayedMs;
                std::sort(times.begin(),times.end());
                return (times[perPolicy/2-1]+times[perPolicy/2])*.5;
            };
            return [NSString stringWithFormat:@"Median input to display was %.0f ms with display pacing and %.0f ms with the latest frame.",
                    median(0),median(perPolicy)];
        }
        return [NSString stringWithFormat:@"%@ %zu/%zu. Press F8 once and wait for this count to change.",
                samples.size()<perPolicy?@"Display pacing":@"Latest frame",samples.size()%perPolicy,perPolicy];
    }
};
