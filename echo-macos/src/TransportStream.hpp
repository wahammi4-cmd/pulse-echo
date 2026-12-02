#pragma once
#include <algorithm>
#include <cstdint>
#include <functional>
#include <vector>

// Pulse muxes one H.264 access unit into each video PES using libavformat.
// TLS delivers an ordered byte stream; neither TLS frames nor TS packets
// are assumed to end on picture or NAL boundaries.
class TransportStream {
    using Bytes = std::vector<uint8_t>;
    Bytes pending, picture;
    int videoPID = -1, sequence = -1;
    bool collecting = false;
    std::function<void(const Bytes&)> deliver;
    void packet(const uint8_t* p) {
        if ((p[1] & 0x80) || !(p[3] & 0x10)) return;
        int pid = ((p[1] & 31) << 8) | p[2];
        size_t start = 4;
        if (p[3] & 0x20) start += 1u + p[4];
        if (start >= 188) return;
        const uint8_t* data = p + start;
        size_t size = 188 - start;
        bool begins = (p[1] & 0x40) != 0;
        bool videoStart = begins && size >= 9 && data[0]==0 && data[1]==0 &&
                          data[2]==1 && (data[3] & 0xf0)==0xe0;
        if (videoPID < 0 && videoStart) videoPID = pid;
        if (pid != videoPID) return;
        int cc = p[3] & 15;
        if (cc == sequence) return;
        if (sequence >= 0 && cc != ((sequence + 1) & 15)) {
            picture.clear(); collecting = false;
        }
        sequence = cc;
        if (begins) {
            flush();
            size_t header = videoStart ? 9u + data[8] : size + 1;
            if (header > size) return;
            collecting = true; data += header; size -= header;
        }
        if (collecting && picture.size() + size <= 8u*1024*1024)
            picture.insert(picture.end(), data, data+size);
        else { collecting = false; picture.clear(); }
    }
public:
    explicit TransportStream(std::function<void(const Bytes&)> callback): deliver(std::move(callback)) {}
    void feed(const uint8_t* data, size_t count) {
        pending.insert(pending.end(), data, data+count);
        size_t pos = 0;
        while (pos + 188 <= pending.size()) {
            if (pending[pos] == 0x47) { packet(pending.data()+pos); pos += 188; }
            else ++pos;
        }
        pending.erase(pending.begin(), pending.begin()+pos);
    }
    void flush() { if (collecting && !picture.empty()) deliver(picture); collecting=false; picture.clear(); }
    template<class F> static void nalUnits(const Bytes& bytes, F visit) {
        size_t start = 0, zeros = 0; bool active = false;
        for (size_t i=0; i<bytes.size(); ++i) {
            if (bytes[i]==0) { ++zeros; continue; }
            if (bytes[i]==1 && zeros>=2) {
                size_t end = i - zeros;
                if (active && end>start) visit(bytes.data()+start,end-start);
                active=true; start=i+1;
            }
            zeros=0;
        }
        size_t end=bytes.size()-zeros;
        if (active && end>start) visit(bytes.data()+start,end-start);
    }
};
