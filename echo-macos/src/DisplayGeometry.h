#pragma once
#import <AppKit/AppKit.h>
#include <cmath>

// Screen geometry is in AppKit points. The match profile requests one Windows
// pixel per usable point, independently of the Metal drawable's backing scale.
static inline NSRect EchoSafeDisplayRect(NSRect frame, NSEdgeInsets insets) {
    return NSMakeRect(NSMinX(frame)+insets.left, NSMinY(frame)+insets.bottom,
                      MAX(0,frame.size.width-insets.left-insets.right),
                      MAX(0,frame.size.height-insets.top-insets.bottom));
}

static inline NSSize EchoMatchSize(NSSize content) {
    return NSMakeSize(2.0*std::floor(content.width/2.0),2.0*std::floor(content.height/2.0));
}
