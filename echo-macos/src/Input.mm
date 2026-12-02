#import "Echo.h"
#import <IOKit/hidsystem/IOLLEvent.h>
#include <algorithm>

static int virtualKey(unsigned k) {
    // Apple hardware positions, then the corresponding Windows VK.
    static const int table[128] = {
       0x41,0x53,0x44,0x46,0x48,0x47,0x5a,0x58,0x43,0x56,0xe2,0x42,0x51,0x57,0x45,0x52,
       0x59,0x54,0x31,0x32,0x33,0x34,0x36,0x35,0xbb,0x39,0x37,0xbd,0x38,0x30,0xdd,0x4f,
       0x55,0xdb,0x49,0x50,0x0d,0x4c,0x4a,0xde,0x4b,0xba,0xdc,0xbc,0xbf,0x4e,0x4d,0xbe,
       0x09,0x20,0xc0,0x08,0,0x1b,0xa3,0xa2,0xa0,0x14,0xa4,0xa2,0xa1,0xa5,0xa3,0,
       0x80,0x6e,0,0x6a,0,0x6b,0,0x0c,0,0,0,0x6f,0x0d,0,0x6d,0x81,
       0x82,0xbb,0x60,0x61,0x62,0x63,0x64,0x65,0x66,0x67,0x83,0x68,0x69,0,0,0,
       0x74,0x75,0x76,0x72,0x77,0x78,0,0x7a,0,0x7c,0x7f,0x7d,0,0x79,0x5d,0x7b,
       0,0x7e,0x2d,0x24,0x21,0x2e,0x73,0x23,0x71,0x22,0x70,0x25,0x27,0x28,0x26,0
    };
    return k<128?table[k]:0;
}
static NSUInteger deviceModifier(unsigned k) {
    switch(k) {
        case 54:return NX_DEVICERCMDKEYMASK; case 55:return NX_DEVICELCMDKEYMASK;
        case 56:return NX_DEVICELSHIFTKEYMASK; case 60:return NX_DEVICERSHIFTKEYMASK;
        case 59:return NX_DEVICELCTLKEYMASK; case 62:return NX_DEVICERCTLKEYMASK;
        case 58:return NX_DEVICELALTKEYMASK; case 61:return NX_DEVICERALTKEYMASK;
    }
    return 0;
}
@implementation InputView {
    NSMutableDictionary<NSNumber*,NSNumber*> *_keys;
    NSMutableSet<NSString*> *_buttons;
    NSAttributedString *_marked;
    BOOL _physical, _deferredV, _switchingWindows;
    NSTrackingArea *_tracking;
    NSCursor *_remoteCursor,*_invisibleCursor;
    CGFloat _wheelX,_wheelY;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)setRemoteCursorShape:(NSString *)shape visible:(BOOL)visible {
    NSCursor *cursor=NSCursor.arrowCursor;
    if(!visible) {
        if(!_invisibleCursor) {
            NSImage *blank=[NSImage imageWithSize:NSMakeSize(16,16) flipped:NO drawingHandler:^BOOL(NSRect rect) {
                [NSColor.clearColor setFill];
                NSRectFillUsingOperation(rect,NSCompositingOperationCopy);
                return YES;
            }];
            _invisibleCursor=[[NSCursor alloc] initWithImage:blank hotSpot:NSZeroPoint];
        }
        cursor=_invisibleCursor;
    } else if([shape isEqualToString:@"text"]) cursor=NSCursor.IBeamCursor;
    else if([shape isEqualToString:@"hand"]) cursor=NSCursor.pointingHandCursor;
    else if([shape isEqualToString:@"crosshair"]) cursor=NSCursor.crosshairCursor;
    else if([shape isEqualToString:@"resize_h"]) cursor=NSCursor.resizeLeftRightCursor;
    else if([shape isEqualToString:@"resize_v"]) cursor=NSCursor.resizeUpDownCursor;
    else if([shape isEqualToString:@"forbidden"]) cursor=NSCursor.operationNotAllowedCursor;
    if(_remoteCursor==cursor) return;
    _remoteCursor=cursor;
    [self.window invalidateCursorRectsForView:self];
    NSPoint point=[self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
    if(self.window.isKeyWindow && NSPointInRect(point,self.visibleRect)) [cursor set];
}
- (void)resetCursorRects {
    [super resetCursorRects];
    if(_remoteCursor) [self addCursorRect:self.visibleRect cursor:_remoteCursor];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if(_tracking) [self removeTrackingArea:_tracking];
    _tracking=[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved|NSTrackingActiveInKeyWindow|NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}
- (void)vk:(int)vk down:(BOOL)down {
    if(vk && self.sendInput) self.sendInput(@{@"type":@"key",@"vk":@(vk),@"down":@(down)});
}
- (void)hardware:(unsigned)k down:(BOOL)down repeat:(BOOL)repeat {
    if(!_keys) _keys=[NSMutableDictionary dictionary];
    NSNumber *slot=@(k); NSNumber *vk=@(virtualKey(k));
    if(!vk.intValue) return;
    if(down) {
        if(!_keys[slot]) {
            BOOL first=![[_keys allValues] containsObject:vk]; _keys[slot]=vk;
            if(first) [self vk:vk.intValue down:YES];
        } else if(repeat) [self vk:vk.intValue down:YES];
    } else if(_keys[slot]) {
        [_keys removeObjectForKey:slot]; if(![[_keys allValues] containsObject:vk]) [self vk:vk.intValue down:NO];
    }
}
- (void)releaseInputs {
    for(NSNumber *vk in [NSSet setWithArray:_keys.allValues?:@[]]) [self vk:vk.intValue down:NO];
    [_keys removeAllObjects]; [self unmarkText]; [self.inputContext discardMarkedText];
    for(NSString *button in _buttons) if(self.sendInput) self.sendInput(@{@"type":@"button",@"button":button,@"down":@NO});
    [_buttons removeAllObjects]; _deferredV=NO; _switchingWindows=NO;
}
- (void)sendClipboardPaste {
    NSArray *held=_keys.allValues;
    BOOL controlHeld=[held containsObject:@0xa2] || [held containsObject:@0xa3];
    if(!controlHeld) [self vk:0xa2 down:YES];
    [self vk:0x56 down:YES]; [self vk:0x56 down:NO];
    if(!controlHeld) [self vk:0xa2 down:NO];
}
- (void)syncModifier:(NSEventModifierFlags)mask left:(unsigned)left right:(unsigned)right event:(NSEvent *)e {
    BOOL leftDown=(e.modifierFlags & deviceModifier(left))!=0;
    BOOL rightDown=(e.modifierFlags & deviceModifier(right))!=0;
    if((e.modifierFlags & mask) && !leftDown && !rightDown) {
        // Some input sources report the modifier without a keyboard side.
        rightDown=(e.type==NSEventTypeFlagsChanged && e.keyCode==right) ||
                  (_keys[@(right)]!=nil && !_keys[@(left)]);
        leftDown=!rightDown;
    }
    if(leftDown && !_keys[@(left)]) [self hardware:left down:YES repeat:NO];
    if(rightDown && !_keys[@(right)]) [self hardware:right down:YES repeat:NO];
    if(!leftDown && _keys[@(left)]) [self hardware:left down:NO repeat:NO];
    if(!rightDown && _keys[@(right)]) [self hardware:right down:NO repeat:NO];
}
- (BOOL)sendMacNavigation:(int)arrow modifiers:(NSEventModifierFlags)flags {
    enum { End=0x23, Home=0x24, Left=0x25, Up=0x26, Right=0x27, Down=0x28 };
    if(_physical || arrow<Left || arrow>Down) return NO;
    NSEventModifierFlags chord=flags&(NSEventModifierFlagCommand|NSEventModifierFlagOption|NSEventModifierFlagControl);
    if(chord!=NSEventModifierFlagCommand && chord!=NSEventModifierFlagOption) return NO;

    BOOL option=chord==NSEventModifierFlagOption;
    int target=option?arrow:((arrow==Left || arrow==Up)?Home:End);
    BOOL needsControl=option || arrow==Up || arrow==Down;
    NSArray<NSNumber *> *held=_keys.allValues;
    NSMutableArray<NSNumber *> *changedControls=[NSMutableArray arrayWithCapacity:2];
    if(needsControl) {
        if(![held containsObject:@0xa2] && ![held containsObject:@0xa3]) [changedControls addObject:@0xa2];
    } else {
        // A held Command represents Windows Control. Home/End need it released
        // for this stroke, then back for the next shortcut or mouse click.
        for(NSNumber *control in @[@0xa2,@0xa3])
            if([held containsObject:control]) [changedControls addObject:control];
    }
    for(NSNumber *control in changedControls) [self vk:control.intValue down:needsControl];
    [self vk:target down:YES];
    if(![held containsObject:@(target)]) [self vk:target down:NO];
    for(NSNumber *control in changedControls.reverseObjectEnumerator) [self vk:control.intValue down:!needsControl];
    return YES;
}
- (void)keyEvent:(NSEvent *)e {
    unsigned k=e.keyCode;
    NSEventModifierFlags flags=e.modifierFlags;
    BOOL chord=(flags&(NSEventModifierFlagCommand|NSEventModifierFlagControl))!=0;
    [self syncModifier:NSEventModifierFlagCommand left:55 right:54 event:e];
    [self syncModifier:NSEventModifierFlagControl left:59 right:62 event:e];
    [self syncModifier:NSEventModifierFlagShift left:56 right:60 event:e];
    // Option normally belongs to the Mac input source. For the task switcher
    // hold Windows left Alt across Tab presses, including on AltGr layouts.
    if(!(flags&NSEventModifierFlagOption)) _switchingWindows=NO;
    else if(!_physical && !chord && k==48 && e.type==NSEventTypeKeyDown) _switchingWindows=YES;
    if(_switchingWindows) {
        if(_keys[@61]) [self hardware:61 down:NO repeat:NO];
        [self hardware:58 down:YES repeat:NO];
    } else if(_physical || chord) {
        [self syncModifier:NSEventModifierFlagOption left:58 right:61 event:e];
    } else {
        if(_keys[@58]) [self hardware:58 down:NO repeat:NO];
        if(_keys[@61]) [self hardware:61 down:NO repeat:NO];
    }
    if(e.type==NSEventTypeFlagsChanged) {
        if(k==57 && _physical) { [self vk:0x14 down:YES]; [self vk:0x14 down:NO]; }
        return;
    }
    if(k==9 && _deferredV) {
        if(e.type==NSEventTypeKeyUp) _deferredV=NO;
        return;
    }
    if(e.type==NSEventTypeKeyUp) { [self hardware:k down:NO repeat:NO]; return; }
    if((e.modifierFlags & (NSEventModifierFlagControl|NSEventModifierFlagOption)) ==
       (NSEventModifierFlagControl|NSEventModifierFlagOption)) {
        unichar cmd=k==53?'q':k==34?'i':k==46?'m':k==40?'k':k==4?'h':0;
        if(cmd) {
            if(!e.isARepeat) {
                [self releaseInputs]; if(cmd=='k') _physical=!_physical;
                if(self.shortcut) self.shortcut(cmd);
            }
            return;
        }
    }
    NSEventModifierFlags chordFlags=NSEventModifierFlagCommand|NSEventModifierFlagControl|NSEventModifierFlagOption|NSEventModifierFlagShift;
    if(k==9 && (e.modifierFlags&chordFlags)==NSEventModifierFlagCommand && self.beforePaste && self.beforePaste()) {
        _deferredV=YES; return;
    }
    int vk=virtualKey(k);
    if(!_switchingWindows && [self sendMacNavigation:vk modifiers:flags]) return;
    BOOL special=vk==0x08||vk==0x09||vk==0x0d||vk==0x1b||
                 (vk>=0x21 && vk<=0x2e)||(vk>=0x70 && vk<=0x87);
    if(_switchingWindows || chord || _physical || special) [self hardware:k down:YES repeat:e.isARepeat];
    else [self interpretKeyEvents:@[e]];
}
- (void)keyDown:(NSEvent *)e { [self keyEvent:e]; }
- (void)keyUp:(NSEvent *)e { [self keyEvent:e]; }
- (void)flagsChanged:(NSEvent *)e { [self keyEvent:e]; }
- (void)insertText:(id)string replacementRange:(NSRange)r {
    NSString *s=[string isKindOfClass:NSAttributedString.class]?[string string]:string;
    if(s.length && self.sendInput) self.sendInput(@{@"type":@"text",@"text":s});
    [self unmarkText];
}
- (void)setMarkedText:(id)s selectedRange:(NSRange)sel replacementRange:(NSRange)r {
    _marked=[s isKindOfClass:NSAttributedString.class]?s:[[NSAttributedString alloc] initWithString:s];
}
- (void)unmarkText { _marked=nil; }
- (BOOL)hasMarkedText { return _marked.length>0; }
- (NSRange)markedRange { return _marked?NSMakeRange(0,_marked.length):NSMakeRange(NSNotFound,0); }
- (NSRange)selectedRange { return NSMakeRange(0,0); }
- (NSArray *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)actual { return nil; }
- (NSUInteger)characterIndexForPoint:(NSPoint)p { return NSNotFound; }
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)actual {
    return [self.window convertRectToScreen:NSMakeRect(NSMidX(self.bounds),NSMidY(self.bounds),1,18)];
}
- (void)doCommandBySelector:(SEL)selector {}
- (void)move:(NSEvent *)e {
    if(!self.sendInput || self.streamWidth<=0 || self.streamHeight<=0) return;
    NSPoint p=[self convertPoint:e.locationInWindow fromView:nil]; NSSize b=self.bounds.size;
    double s=std::min(b.width/self.streamWidth,b.height/self.streamHeight);
    if(s<=0) return;
    double w=self.streamWidth*s,h=self.streamHeight*s;
    double x=std::clamp((p.x-(b.width-w)/2)/w,0.,1.);
    double y=std::clamp(1-(p.y-(b.height-h)/2)/h,0.,1.);
    self.sendInput(@{@"type":@"pointer",@"x":@(x),@"y":@(y)});
}
- (void)mouseMoved:(NSEvent *)e {[self move:e];}
- (void)mouseDragged:(NSEvent *)e {[self move:e];}
- (void)rightMouseDragged:(NSEvent *)e {[self move:e];}
- (void)otherMouseDragged:(NSEvent *)e {[self move:e];}
- (void)click:(NSEvent *)e button:(NSString *)name pressed:(BOOL)down {
    [self move:e]; if(!_buttons) _buttons=[NSMutableSet set];
    if(down) [_buttons addObject:name]; else [_buttons removeObject:name];
    if(self.sendInput) self.sendInput(@{@"type":@"button",@"button":name,@"down":@(down)});
}
- (void)mouseDown:(NSEvent *)e {[self click:e button:@"left" pressed:YES];}
- (void)mouseUp:(NSEvent *)e {[self click:e button:@"left" pressed:NO];}
- (void)rightMouseDown:(NSEvent *)e {[self click:e button:@"right" pressed:YES];}
- (void)rightMouseUp:(NSEvent *)e {[self click:e button:@"right" pressed:NO];}
- (void)otherMouseDown:(NSEvent *)e {if(e.buttonNumber==2) [self click:e button:@"middle" pressed:YES];}
- (void)otherMouseUp:(NSEvent *)e {if(e.buttonNumber==2) [self click:e button:@"middle" pressed:NO];}
- (void)scrollWheel:(NSEvent *)e {
    CGFloat scale=e.hasPreciseScrollingDeltas?4:120;
    _wheelX+=e.scrollingDeltaX*scale; _wheelY+=e.scrollingDeltaY*scale;
    int x=(int)_wheelX,y=(int)_wheelY; _wheelX-=x; _wheelY-=y;
    if((x||y)&&self.sendInput) self.sendInput(@{@"type":@"scroll",@"dx":@(x),@"dy":@(y)});
}
@end
