#import "Echo.h"
#import <IOKit/hidsystem/IOLLEvent.h>
#include <cstdio>

static NSEvent *key(NSEventType type, unsigned short code, NSEventModifierFlags flags, BOOL repeat=NO) {
    return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags timestamp:0
        windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:repeat keyCode:code];
}

static BOOL checkTaskSwitcher(InputView *input) {
    // Positive virtual keys are presses. Negative keys are releases, in wire order.
    NSMutableArray<NSNumber *> *events=[NSMutableArray array];
    input.sendInput=^(NSDictionary *event) {
        int vk=[event[@"vk"] intValue];
        [events addObject:@([event[@"down"] boolValue]?vk:-vk)];
    };
    auto tap=[&](unsigned short code,NSEventModifierFlags flags) {
        [input keyEvent:key(NSEventTypeKeyDown,code,flags)];
        [input keyEvent:key(NSEventTypeKeyUp,code,flags)];
    };
    auto expect=[&](NSArray<NSNumber *> *expected) {
        BOOL match=[events isEqual:expected];
        if(!match) NSLog(@"Task switcher sent %@, expected %@",events,expected);
        [events removeAllObjects];
        return match;
    };
    const NSEventModifierFlags option=NSEventModifierFlagOption, shift=NSEventModifierFlagShift;
    for(NSNumber *side in @[@(NX_DEVICELALTKEYMASK),@(NX_DEVICERALTKEYMASK),@0]) {
        NSEventModifierFlags flags=option|side.unsignedIntegerValue;
        unsigned short optionKey=side.unsignedIntegerValue==NX_DEVICERALTKEYMASK?61:58;
        [input keyEvent:key(NSEventTypeFlagsChanged,optionKey,flags)];
        if(!expect(@[])) return NO;
        tap(48,flags);
        [input keyEvent:key(NSEventTypeKeyDown,48,flags)];
        [input keyEvent:key(NSEventTypeKeyDown,48,flags,YES)];
        [input keyEvent:key(NSEventTypeKeyUp,48,flags)];
        [input keyEvent:key(NSEventTypeFlagsChanged,56,flags|shift)];
        tap(48,flags|shift);
        [input keyEvent:key(NSEventTypeFlagsChanged,56,flags)];
        tap(123,flags); // Left navigates the open selector.
        tap(53,flags);  // Escape cancels it.
        [input keyEvent:key(NSEventTypeFlagsChanged,optionKey,0)];
        tap(48,0);
        if(!expect(@[@0xa4,@9,@-9,@9,@9,@-9,@0xa0,@9,@-9,@-0xa0,
                     @0x25,@-0x25,@0x1b,@-0x1b,@-0xa4,@9,@-9])) return NO;
    }
    // Both Option keys can hold the same switcher. Release Option before Tab.
    tap(48,option|NX_DEVICERALTKEYMASK);
    [input keyEvent:key(NSEventTypeFlagsChanged,58,option|NX_DEVICELALTKEYMASK|NX_DEVICERALTKEYMASK)];
    [input keyEvent:key(NSEventTypeFlagsChanged,61,option|NX_DEVICELALTKEYMASK)];
    [input keyEvent:key(NSEventTypeKeyDown,48,option|NX_DEVICELALTKEYMASK)];
    [input keyEvent:key(NSEventTypeFlagsChanged,58,0)];
    [input keyEvent:key(NSEventTypeKeyUp,48,0)];
    if(!expect(@[@0xa4,@9,@-9,@9,@-0xa4,@-9])) return NO;

    tap(48,option|shift); // Reverse as the very first stroke.
    [input keyEvent:key(NSEventTypeFlagsChanged,56,option)];
    [input releaseInputs]; // Focus lost while Option is still physically down.
    tap(123,option);       // Word navigation resumes when focus returns.
    [input keyEvent:key(NSEventTypeFlagsChanged,58,0)];
    return expect(@[@0xa0,@0xa4,@9,@-9,@-0xa0,@-0xa4,@0xa2,@0x25,@-0x25,@-0xa2]);
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        InputView *input=[[InputView alloc] initWithFrame:NSMakeRect(0,0,32,32) device:MTLCreateSystemDefaultDevice()];
        if(!checkTaskSwitcher(input)) return 1;
        puts("PASS  Option-Tab, reverse, held Option, either side, key repeat, Escape and focus loss");
        NSMutableSet<NSNumber *> *held=[NSMutableSet set];
        NSMutableArray<NSArray *> *strokes=[NSMutableArray array];
        __block BOOL valid=YES;
        input.sendInput=^(NSDictionary *event) {
            if(![event[@"type"] isEqual:@"key"]) { valid=NO; return; }
            NSNumber *vk=event[@"vk"];
            if([event[@"down"] boolValue]) {
                if(vk.intValue<0xa0 || vk.intValue>0xa5) {
                    BOOL ctrl=[held containsObject:@0xa2] || [held containsObject:@0xa3];
                    BOOL shift=[held containsObject:@0xa0] || [held containsObject:@0xa1];
                    BOOL alt=[held containsObject:@0xa4] || [held containsObject:@0xa5];
                    [strokes addObject:@[vk,@(ctrl),@(shift),@(alt)]];
                }
                [held addObject:vk];
            } else {
                if(![held containsObject:vk]) valid=NO;
                [held removeObject:vk];
            }
        };
        const unsigned short hardware[]={123,124,125,126}; // Left, Right, Down, Up
        const int arrows[]={0x25,0x27,0x28,0x26}, ends[]={0x24,0x23,0x23,0x24};
        NSEventModifierFlags command=NSEventModifierFlagCommand, option=NSEventModifierFlagOption;
        // Real AppKit arrow events can carry both NumericPad and Function flags.
        NSEventModifierFlags arrowFlags=NSEventModifierFlagNumericPad|NSEventModifierFlagFunction;
        for(unsigned i=0;i<4;++i) {
            for(NSNumber *modifier in @[@0,@(option|NX_DEVICELALTKEYMASK),@(option|NX_DEVICERALTKEYMASK),
                    @(command|NX_DEVICELCMDKEYMASK),@(command|NX_DEVICERCMDKEYMASK),
                    @(command|NX_DEVICELCMDKEYMASK|NX_DEVICERCMDKEYMASK)]) {
                for(NSNumber *select in @[@NO,@YES]) {
                    NSEventModifierFlags flags=modifier.unsignedIntegerValue|(select.boolValue?NSEventModifierFlagShift:0);
                    [input keyEvent:key(NSEventTypeFlagsChanged,56,flags)];
                    [input keyEvent:key(NSEventTypeKeyDown,hardware[i],flags|arrowFlags)];
                    [input keyEvent:key(NSEventTypeKeyDown,hardware[i],flags|arrowFlags,YES)];
                    [input keyEvent:key(NSEventTypeKeyUp,hardware[i],flags|arrowFlags)];
                    if(flags&command) {
                        // The next key and mouse action still see the original side(s) of Command.
                        if([held containsObject:@0xa2] != !!(flags&NX_DEVICELCMDKEYMASK) ||
                           [held containsObject:@0xa3] != !!(flags&NX_DEVICERCMDKEYMASK)) return 1;
                        [input keyEvent:key(NSEventTypeKeyDown,8,flags)];
                        [input keyEvent:key(NSEventTypeKeyUp,8,flags)];
                    }
                    [input keyEvent:key(NSEventTypeFlagsChanged,55,0)];
                    NSArray *expected=@[@((flags&command)?ends[i]:arrows[i]),@((flags&option)!=0 || ((flags&command)!=0 && i>=2)),select,@NO];
                    NSMutableArray *sequence=[NSMutableArray arrayWithObjects:expected,expected,nil];
                    if(flags&command) [sequence addObject:@[@0x43,@YES,select,@NO]];
                    if(!valid || held.count || ![strokes isEqual:sequence]) {
                        NSLog(@"Unexpected navigation for key %u with flags %lu: %@",hardware[i],(unsigned long)flags,strokes);
                        return 1;
                    }
                    [strokes removeAllObjects];
                }
            }
        }
        // Release focus mid-chord. No synthetic modifier or arrow may remain down.
        [input keyEvent:key(NSEventTypeKeyDown,123,command|NSEventModifierFlagShift)];
        [input releaseInputs];
        if(!valid || held.count) return 1;
        [strokes removeAllObjects];

        // Physical mode forwards actual key positions, including a separate numeric keypad.
        [input keyEvent:key(NSEventTypeKeyDown,40,NSEventModifierFlagControl|option)];
        [input keyEvent:key(NSEventTypeKeyUp,40,0)];
        for(unsigned short code : {123,86}) {
            [input keyEvent:key(NSEventTypeKeyDown,code,arrowFlags)];
            [input keyEvent:key(NSEventTypeKeyUp,code,arrowFlags)];
        }
        [input keyEvent:key(NSEventTypeKeyDown,123,option|NX_DEVICERALTKEYMASK)];
        [input keyEvent:key(NSEventTypeKeyUp,123,option|NX_DEVICERALTKEYMASK)];
        [input keyEvent:key(NSEventTypeFlagsChanged,61,0)];
        if(!valid || held.count || ![strokes isEqual:@[@[@0x25,@NO,@NO,@NO],@[@0x64,@NO,@NO,@NO],@[@0x25,@NO,@NO,@YES]]]) return 1;
        puts("PASS  Dedicated arrows, both sides of Command and Option, Shift selection, repeats, focus loss and the physical keypad");
    }
    return 0;
}
