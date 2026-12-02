#import "Echo.h"
#import "DisplayGeometry.h"
#import "FileClipboard.h"
#import "ClipboardFiles.h"
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <algorithm>

@interface StreamWindow : NSWindow
@end
@implementation StreamWindow
- (BOOL)canBecomeKeyWindow {return YES;}
- (BOOL)canBecomeMainWindow {return YES;}
@end

@interface EchoApp : NSObject <NSApplicationDelegate,NSWindowDelegate>
@end
typedef NS_ENUM(NSUInteger, SessionPhase) {
    SessionIdle, SessionPairing, SessionCapabilities, SessionStarting, SessionStreaming, SessionStoppingForResize
};
@implementation EchoApp {
    NSWindow *_setup,*_screen;
    NSTextField *_host,*_pin,*_state,*_hud,*_fitBanner;
    NSPopUpButton *_mode;
    NSButton *_connect,*_clipboard,*_shareFiles,*_mic,*_rePair,*_importProfile,*_windowed;
    NSString *_fingerprint,*_profile,*_warning,*_sessionHost,*_accessToken,*_fitMessage,*_latencyMessage;
    NSUInteger _port,_w,_h;
    NSDictionary *_hostConfig,*_matchCapabilities;
    EchoLink *_link;
    EchoFileClipboard *_files;
    NSString *_fileStatus[2];
    NSTimeInterval _fileUntil[2];
    EchoAudio *_audio;
    EchoVideo *_video;
    InputView *_input;
    NSTimer *_clock,*_resizeTimer;
    NSArray<NSNumber *> *_prior;
    double _clockAt,_latencyUntil;
    NSInteger _change,_remoteFileChange;
    BOOL _micOn,_micAccepted,_showStats,_requestingMic,_cursorHidden,_localCursor,_wantMic;
    BOOL _startFullScreen,_changingFullScreen,_restoreSize,_hadDesktop,_legacyRetina;
    SessionPhase _phase;
    NSSize _requestedSize,_lastGoodSize,_failedViewport;
    NSUInteger _micGeneration;
    id _events;
    NSFileHandle *_metrics;
}
static NSTextField *label(NSString *s,CGFloat size) {
    NSTextField *v=[NSTextField wrappingLabelWithString:s];
    v.font=[NSFont systemFontOfSize:size]; return v;
}
static NSString *dimensions(NSSize size) {
    return [NSString stringWithFormat:@"%.0f × %.0f",size.width,size.height];
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSMenu *bar=[[NSMenu alloc]init],*menu=[[NSMenu alloc]initWithTitle:@"Echo"];
    NSMenuItem *appItem=[[NSMenuItem alloc]init]; [bar addItem:appItem]; appItem.submenu=menu;
    NSMenuItem *measure=[menu addItemWithTitle:@"Measure input latency…" action:@selector(measureLatency:) keyEquivalent:@"l"];
    measure.target=self; measure.keyEquivalentModifierMask=NSEventModifierFlagControl|NSEventModifierFlagOption;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit Echo" action:@selector(terminate:) keyEquivalent:@"q"]; NSApp.mainMenu=bar;
    _hostConfig=EchoValidatedHostProfile([NSUserDefaults.standardUserDefaults dictionaryForKey:@"pulseHostProfile"]);
    if (!_hostConfig) {
        NSURL *legacy=[NSBundle.mainBundle URLForResource:@"host" withExtension:@"json"];
        if (legacy) _hostConfig=[self readProfile:legacy];
    }
    _fingerprint=_hostConfig[@"cert_sha256"] ?: @"";
    _port=[_hostConfig[@"port"] unsignedIntegerValue] ?: 48770;
    BOOL valid=_hostConfig!=nil;
    _remoteFileChange=-1;
    _setup=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,462,555)
         styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable
         backing:NSBackingStoreBuffered defer:NO];
    _setup.title=@"Echo"; _setup.releasedWhenClosed=NO; _setup.delegate=self;
    NSStackView *s=[[NSStackView alloc]initWithFrame:NSZeroRect];
    s.orientation=NSUserInterfaceLayoutOrientationVertical; s.alignment=NSLayoutAttributeLeading; s.spacing=8;
    s.translatesAutoresizingMaskIntoConstraints=NO; [_setup.contentView addSubview:s];
    [NSLayoutConstraint activateConstraints:@[
        [s.leadingAnchor constraintEqualToAnchor:_setup.contentView.leadingAnchor constant:27],
        [s.trailingAnchor constraintEqualToAnchor:_setup.contentView.trailingAnchor constant:-27],
        [s.topAnchor constraintEqualToAnchor:_setup.contentView.topAnchor constant:22]
    ]];
    NSTextField *title=label(@"Echo",29); title.font=[NSFont systemFontOfSize:29 weight:NSFontWeightSemibold];
    [s addArrangedSubview:title];
    _importProfile=[NSButton buttonWithTitle:@"Import Pulse profile…" target:self action:@selector(importProfile:)];
    [s addArrangedSubview:_importProfile]; [s addArrangedSubview:label(@"Pulse address",12)];
    _host=[NSTextField textFieldWithString:valid?([NSUserDefaults.standardUserDefaults stringForKey:@"lastHost"]?:_hostConfig[@"host"]):@""];
    [s addArrangedSubview:_host]; [_host.widthAnchor constraintEqualToAnchor:s.widthAnchor].active=YES;
    [s addArrangedSubview:label(@"Pulse pairing code",12)];
    _pin=[NSSecureTextField new]; _pin.placeholderString=@"Only needed for the first pairing";
    [s addArrangedSubview:_pin]; [_pin.widthAnchor constraintEqualToAnchor:s.widthAnchor].active=YES;
    [s addArrangedSubview:label(@"Display profile",12)];
    _mode=[[NSPopUpButton alloc]initWithFrame:NSZeroRect pullsDown:NO];
    [_mode addItemsWithTitles:@[@"Retina below the camera · 2560 × 1600 · 60 FPS",@"Full panel · 2560 × 1664 · 60 FPS",
                                 @"External 4K monitor · 3840 × 2160 · 60 FPS",@"Current PC desktop · 60 FPS",
                                 @"Match my Mac · 60 FPS"]];
    NSInteger idx=[NSUserDefaults.standardUserDefaults integerForKey:@"profile"]; if(idx>=0 && idx<_mode.numberOfItems) [_mode selectItemAtIndex:idx];
    _mode.target=self; _mode.action=@selector(modeChanged:);
    [s addArrangedSubview:_mode];
    _windowed=[NSButton checkboxWithTitle:@"Open in a window" target:nil action:nil];
    _windowed.state=[NSUserDefaults.standardUserDefaults boolForKey:@"matchWindowed"]?NSControlStateValueOn:NSControlStateValueOff;
    [s addArrangedSubview:_windowed]; [self modeChanged:nil];
    _clipboard=[NSButton checkboxWithTitle:@"Share copied text during the session" target:nil action:nil];
    _clipboard.state=NSControlStateValueOn; [s addArrangedSubview:_clipboard];
    _shareFiles=[NSButton checkboxWithTitle:@"Share copied files and folders" target:self action:@selector(filePreferenceChanged:)];
    _shareFiles.state=[NSUserDefaults.standardUserDefaults boolForKey:@"shareCopiedFiles"]?NSControlStateValueOn:NSControlStateValueOff;
    [s addArrangedSubview:_shareFiles];
    _mic=[NSButton checkboxWithTitle:@"Send my microphone to Windows" target:nil action:nil]; [s addArrangedSubview:_mic];
    _connect=[NSButton buttonWithTitle:@"Connect to desktop" target:self action:@selector(connect:)];
    _connect.keyEquivalent=@"\r"; _connect.enabled=valid; [s addArrangedSubview:_connect];
    _rePair=[NSButton buttonWithTitle:@"Pair again with a new code" target:self action:@selector(pairAgain:)];
    _rePair.enabled=valid;
    [s addArrangedSubview:_rePair];
    _state=label(valid?@"Control + Option + Esc leaves the desktop.":@"Import host.json from your PC to pair Echo.",12);
    [s addArrangedSubview:_state];
    [_state.widthAnchor constraintEqualToAnchor:s.widthAnchor].active=YES;
    [_setup center]; [_setup makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
}
- (NSDictionary *)readProfile:(NSURL *)url {
    NSNumber *length=nil;
    if (![url getResourceValue:&length forKey:NSURLFileSizeKey error:nullptr] || length.unsignedLongLongValue>16384) return nil;
    NSData *data=[NSData dataWithContentsOfURL:url];
    id json=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr]:nil;
    return EchoValidatedHostProfile(json);
}
- (void)importProfile:(id)sender {
    if (_link) return;
    NSOpenPanel *choose=NSOpenPanel.openPanel;
    choose.allowedContentTypes=@[UTTypeJSON];
    choose.message=@"Select the host profile exported by Pulse on your PC.";
    [choose beginSheetModalForWindow:_setup completionHandler:^(NSModalResponse response) {
        if (response!=NSModalResponseOK) return;
        NSDictionary *profile=[self readProfile:choose.URL];
        if (!profile) { self->_state.stringValue=@"Invalid profile. Export host.json from Pulse and select it again."; return; }
        self->_hostConfig=profile;
        self->_fingerprint=profile[@"cert_sha256"];
        self->_port=[profile[@"port"] unsignedIntegerValue];
        self->_host.stringValue=profile[@"host"];
        self->_pin.stringValue=@"";
        [NSUserDefaults.standardUserDefaults setObject:profile forKey:@"pulseHostProfile"];
        [NSUserDefaults.standardUserDefaults setObject:profile[@"host"] forKey:@"lastHost"];
        self->_connect.enabled=YES; self->_rePair.enabled=YES;
        self->_state.stringValue=@"Profile imported. Connect with your existing pairing, or enter a new code from Pulse.";
        [self->_setup makeFirstResponder:self->_pin];
    }];
}
- (void)pairAgain:(id)sender { [self begin:YES]; }
- (void)connect:(id)sender { [self begin:NO]; }
- (void)filePreferenceChanged:(id)sender {
    [NSUserDefaults.standardUserDefaults setBool:_shareFiles.state==NSControlStateValueOn forKey:@"shareCopiedFiles"];
}
- (void)modeChanged:(id)sender { _windowed.hidden=(_mode.indexOfSelectedItem!=4); }
- (BOOL)isMatch { return [_profile isEqualToString:@"match"]; }
- (void)begin:(BOOL)forcePair {
    if(_link) return;
    NSString *host=[_host.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!host.length || _fingerprint.length!=64) { _state.stringValue=@"Check the address and import a valid host profile."; return; }
    NSString *token=forcePair?nil:EchoToken(_fingerprint);
    NSString *pin=_pin.stringValue;
    if(!token.length && (pin.length!=8 || [pin rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location!=NSNotFound)) {
        _state.stringValue=@"Click Pair Mac in Pulse and enter the eight-digit code here."; [_setup makeFirstResponder:_pin]; return;
    }
    _sessionHost=host; _accessToken=token; _legacyRetina=NO;
    NSInteger idx=_mode.indexOfSelectedItem;
    _profile=@[@"retina",@"panel",@"4k",@"desktop",@"match"][idx];
    _startFullScreen=[self isMatch] && _windowed.state!=NSControlStateValueOn;
    _wantMic=(_mic.state==NSControlStateValueOn);
    _showStats=[NSUserDefaults.standardUserDefaults boolForKey:@"showSessionStatistics"];
    [NSUserDefaults.standardUserDefaults setObject:host forKey:@"lastHost"];
    [NSUserDefaults.standardUserDefaults setInteger:idx forKey:@"profile"];
    [NSUserDefaults.standardUserDefaults setBool:_windowed.state==NSControlStateValueOn forKey:@"matchWindowed"];
    _warning=nil; _state.stringValue=@"Connecting to Pulse…";
    _connect.enabled=NO; _rePair.enabled=NO; _importProfile.enabled=NO;
    _mode.enabled=NO; _windowed.enabled=NO;
    _host.enabled=NO; _pin.enabled=NO; _mic.enabled=NO; _clipboard.enabled=NO; _shareFiles.enabled=NO;
    [self openSession];
}
- (EchoLink *)newSessionLink { return [EchoLink new]; }
- (void)openSession {
    _phase=!_accessToken.length?SessionPairing:([self isMatch] && !_legacyRetina?SessionCapabilities:SessionStarting);
    _link=[self newSessionLink];
    __weak EchoApp *weakSelf=self; __weak EchoLink *weakLink=_link;
    _link.onReady=^{
        EchoApp *app=weakSelf; EchoLink *link=weakLink;
        if(!app || app->_link!=link) return;
        switch(app->_phase) {
            case SessionPairing: [link sendJSON:@{@"op":@"pair",@"pin":app->_pin.stringValue,@"name":@"Echo"}]; break;
            case SessionCapabilities: [link sendJSON:@{@"op":@"capabilities",@"token":app->_accessToken}]; break;
            case SessionStarting: [app sendStart]; break;
            default: break;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,45*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            EchoApp *a=weakSelf; EchoLink *l=weakLink;
            if(a && l && a->_link==l && a->_phase!=SessionStreaming && a->_phase!=SessionStoppingForResize)
                [a finish:@"Pulse timed out while preparing the desktop."];
        });
    };
    _link.onMessage=^(char type,NSData *body){
        EchoApp *a=weakSelf; if(!a || a->_link!=weakLink) return;
        if(type=='A') { if(a->_phase==SessionStreaming) [a->_audio play:body]; }
        else {
            id obj=[NSJSONSerialization JSONObjectWithData:body options:0 error:nullptr];
            if([obj isKindOfClass:NSDictionary.class]) [a event:obj];
        }
    };
    _link.onClose=^(NSString *why){
        EchoApp *a=weakSelf; EchoLink *l=weakLink;
        if(!a || !l || a->_link!=l) return;
        if(a->_phase==SessionStoppingForResize) {
            a->_link=nil;
            [a openSession];
        } else if(a->_phase==SessionStarting && a->_hadDesktop && [a isMatch] && !a->_legacyRetina &&
                  !a->_restoreSize && !NSEqualSizes(a->_lastGoodSize,a->_requestedSize)) {
            a->_failedViewport=a->_requestedSize; a->_restoreSize=YES; a->_link=nil;
            [a setFitMessage:[NSString stringWithFormat:@"Reconnecting at %@…",dimensions(a->_lastGoodSize)]];
            [a openSession];
        } else [a finish:why];
    };
    [_link openHost:_sessionHost port:_port fingerprint:_fingerprint];
}
- (void)sendStart {
    NSUInteger bitrate=[_profile isEqualToString:@"4k"]?50:40;
    NSString *wireProfile=_legacyRetina?@"retina":_profile;
    NSMutableDictionary *request=[@{@"op":@"start",@"token":_accessToken,@"profile":wireProfile,
        @"clipboard":@(_clipboard.state==NSControlStateValueOn),@"local_cursor":@YES} mutableCopy];
    if(_shareFiles.state==NSControlStateValueOn) request[@"file_clipboard"]=@YES;
    if([self isMatch] && !_legacyRetina) {
        request[@"width"]=@((NSUInteger)_requestedSize.width); request[@"height"]=@((NSUInteger)_requestedSize.height);
        bitrate=(NSUInteger)std::clamp(std::ceil(40.0*_requestedSize.width*_requestedSize.height/(2560.0*1600.0)),8.0,80.0);
    }
    request[@"bitrate"]=@(bitrate);
    _phase=SessionStarting;
    [_link sendJSON:request];
}
- (void)setFitMessage:(NSString *)message {
    _fitMessage=message; [self updateBanner];
}
- (void)updateBanner {
    NSTimeInterval now=CACurrentMediaTime();
    NSMutableArray<NSString *> *lines=[NSMutableArray arrayWithCapacity:4];
    if(_latencyMessage.length && now<_latencyUntil) [lines addObject:_latencyMessage];
    for(NSUInteger i=0;i<2;++i)
        if(_fileStatus[i].length && (!_fileUntil[i] || now<_fileUntil[i])) [lines addObject:_fileStatus[i]];
    if(_showStats && _fitMessage.length) [lines addObject:_fitMessage];
    NSString *message=[lines componentsJoinedByString:@"\n"];
    if(![_fitBanner.stringValue isEqualToString:message]) {
        _fitBanner.stringValue=message; [self layoutDesktop];
    }
    _fitBanner.hidden=!message.length;
}
- (void)measureLatency:(id)sender {
    if(_phase==SessionStreaming) [_video beginLatencyMeasurement];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if(item.action==@selector(measureLatency:)) return _phase==SessionStreaming && _video!=nil;
    return YES;
}
static BOOL validMatchSize(NSSize size,NSDictionary *caps) {
    return size.width>0 && size.height>0 && size.width>=[caps[@"min_width"] integerValue] &&
           size.height>=[caps[@"min_height"] integerValue] && size.width<=[caps[@"max_width"] integerValue] &&
           size.height<=[caps[@"max_height"] integerValue] && size.width*size.height<=[caps[@"max_pixels"] doubleValue];
}
- (NSSize)nearestPublishedMode:(NSSize)desired {
    id modes=_matchCapabilities[@"modes"];
    if(![modes isKindOfClass:NSArray.class] || desired.width<=0 || desired.height<=0) return NSZeroSize;
    NSSize best=NSZeroSize; double bestError=INFINITY;
    NSInteger bestRank=3;
    const double aspectTolerance=std::log1p(.02);
    for(id item in modes) {
        if(![item isKindOfClass:NSDictionary.class] || ![item[@"width"] isKindOfClass:NSNumber.class] ||
           ![item[@"height"] isKindOfClass:NSNumber.class]) continue;
        NSSize size=NSMakeSize([item[@"width"] integerValue],[item[@"height"] integerValue]);
        if(!NSEqualSizes(size,EchoMatchSize(size)) || !validMatchSize(size,_matchCapabilities)) continue;
        double widthError=std::log(size.width/desired.width),heightError=std::log(size.height/desired.height);
        BOOL similarAspect=std::abs(widthError-heightError)<=aspectTolerance;
        BOOL coversViewport=size.width>=desired.width && size.height>=desired.height;
        NSInteger rank=similarAspect?(coversViewport?0:1):2;
        double error=std::hypot(widthError,heightError);
        if(rank<bestRank || (rank==bestRank && error<bestError)) {best=size; bestRank=rank; bestError=error;}
    }
    return best;
}
- (BOOL)canRequestSize:(NSSize)size {
    if(!validMatchSize(size,_matchCapabilities)) return NO;
    return ![_matchCapabilities[@"modes_known"] boolValue] || NSEqualSizes([self nearestPublishedMode:size],size);
}
- (void)reportUnmatched:(NSSize)desired actual:(NSSize)actual {
    [self setFitMessage:[NSString stringWithFormat:@"Windows display: %@ at 60 Hz. The requested size (%@) is unavailable.",dimensions(actual),dimensions(desired)]];
}
- (void)startLegacyRetinaOnNewLink:(BOOL)reconnect {
    if(_legacyRetina || _phase!=SessionCapabilities || !_accessToken.length) return;
    _legacyRetina=YES; _restoreSize=NO; _matchCapabilities=nil;
    _state.stringValue=@"Connecting with the Retina profile. Update Pulse on Windows to use Match my Mac.";
    [self setFitMessage:_state.stringValue];
    if(reconnect) {
        // Older servers close the connection after rejecting the unknown capabilities request.
        EchoLink *previous=_link; _link=nil; [previous close];
        [self openSession];
    } else [self sendStart];
}
- (void)reportLegacySize:(NSSize)actual {
    _lastGoodSize=actual;
    [self setFitMessage:[NSString stringWithFormat:@"Using the Retina profile at %@. Update Pulse on Windows to use Match my Mac.",dimensions(actual)]];
}
- (void)startMatching:(NSDictionary *)d {
    id caps=d[@"match"];
    id profiles=d[@"profiles"];
    if(([profiles isKindOfClass:NSArray.class] && ![profiles containsObject:@"match"]) || (!profiles && !caps)) {
        [self startLegacyRetinaOnNewLink:NO]; return;
    }
    if(![profiles isKindOfClass:NSArray.class] || ![caps isKindOfClass:NSDictionary.class]) {
        [self finish:@"Pulse returned invalid display capabilities."]; return;
    }
    for(NSString *key in @[@"min_width",@"min_height",@"max_width",@"max_height",@"max_pixels",@"alignment",@"fps"])
        if(![caps[key] isKindOfClass:NSNumber.class]) { [self finish:@"Pulse returned invalid display capabilities."]; return; }
    if(![caps[@"modes_known"] isKindOfClass:NSNumber.class] ||
       [caps[@"alignment"] integerValue]!=2 || [caps[@"fps"] integerValue]!=60 ||
       ([caps[@"modes_known"] boolValue] && ![caps[@"modes"] isKindOfClass:NSArray.class])) {
        [self finish:@"Pulse returned unsupported display capabilities."]; return;
    }
    _matchCapabilities=caps;
    if(!_screen) [self createDesktopWindow];
    NSSize desired=[self currentFitTarget];
    if(_restoreSize) {
        _requestedSize=_lastGoodSize;
    } else if([self canRequestSize:desired]) {
        _requestedSize=desired;
        [self setFitMessage:_hadDesktop?@"Adjusting the Windows desktop…":nil];
    } else {
        _failedViewport=desired;
        _requestedSize=_hadDesktop?_lastGoodSize:[self nearestPublishedMode:desired];
        if(_requestedSize.width<=0) {
            [self finish:[NSString stringWithFormat:@"The Windows virtual display needs a %@ mode at 60 Hz. See the Pulse display guide.",dimensions(desired)]];
            return;
        }
        [self setFitMessage:[NSString stringWithFormat:@"Requesting %@ at 60 Hz. The requested size (%@) is unavailable.",
                             dimensions(_requestedSize),dimensions(desired)]];
    }
    [self sendStart];
}
- (void)event:(NSDictionary *)d {
    NSString *op=d[@"op"]; NSString *msg=[d[@"message"] isKindOfClass:NSString.class]?d[@"message"]:@"";
    if([op isEqual:@"paired"] && _phase==SessionPairing) {
        NSString *token=d[@"token"];
        if(![token isKindOfClass:NSString.class] || !token.length || !EchoSaveToken(_fingerprint,token)) {
            [self finish:@"The keychain could not save the pairing."]; return;
        }
        EchoLink *old=_link; _link=nil; [old close];
        _pin.stringValue=@""; _accessToken=token; [self openSession];
    } else if([op isEqual:@"error"]) {
        if(_phase==SessionCapabilities && !d[@"code"] && !_legacyRetina) {
            [self startLegacyRetinaOnNewLink:YES]; return;
        }
        if(_phase==SessionStarting && _hadDesktop && [self isMatch] && !_legacyRetina && !_restoreSize && !NSEqualSizes(_lastGoodSize,_requestedSize)) {
            _failedViewport=_requestedSize; _restoreSize=YES;
            [self setFitMessage:[NSString stringWithFormat:@"Pulse could not switch to %@. Restoring %@.",dimensions(_requestedSize),dimensions(_lastGoodSize)]];
            [self waitForResizeClose]; // Pulse closes after reporting a start error.
        } else {
            [self finish:msg.length?msg:@"Pulse rejected the request."];
        }
    } else if([op isEqual:@"capabilities"] && _phase==SessionCapabilities) [self startMatching:d];
    else if([op isEqual:@"warning"]) { _warning=msg; _state.stringValue=msg; if(_screen && _showStats) _hud.stringValue=msg; }
    else if([op isEqual:@"cursor"] && _phase==SessionStreaming && _localCursor &&
            [d[@"shape"] isKindOfClass:NSString.class] && [d[@"visible"] isKindOfClass:NSNumber.class]) {
        [_input setRemoteCursorShape:d[@"shape"] visible:[d[@"visible"] boolValue]];
    } else if([op isEqual:@"mic_state"] && _phase==SessionStreaming) {
        _micAccepted=[d[@"enabled"] boolValue];
        if(!_micAccepted && _micOn) { [_audio stopMic]; _micOn=NO; _wantMic=NO; }
    } else if([op isEqual:@"ready"] && _phase==SessionStarting) {
        if(![d[@"width"] isKindOfClass:NSNumber.class] || ![d[@"height"] isKindOfClass:NSNumber.class]) {
            [self finish:@"Pulse returned an invalid desktop size."]; return;
        }
        _w=[d[@"width"] unsignedIntegerValue]; _h=[d[@"height"] unsignedIntegerValue];
        if(!_w||!_h||_w>8192||_h>8192 || ![d[@"codec"] isEqual:@"h264"]) { [self finish:@"Unsupported display profile or codec."]; return; }
        _localCursor=[d[@"local_cursor"] isKindOfClass:NSNumber.class] && [d[@"local_cursor"] boolValue];
        _phase=SessionStreaming;
        if(_legacyRetina) [self reportLegacySize:NSMakeSize(_w,_h)];
        else if([self isMatch]) {
            _lastGoodSize=NSMakeSize(_w,_h);
            NSSize desired=[self currentFitTarget];
            if(!NSEqualSizes(_lastGoodSize,_requestedSize) || _restoreSize) {
                _failedViewport=_restoreSize?_failedViewport:_requestedSize;
                [self setFitMessage:[NSString stringWithFormat:@"Windows is using %@. Requested: %@.",dimensions(_lastGoodSize),dimensions(_failedViewport)]];
            } else if(NSEqualSizes(desired,_lastGoodSize)) {
                _failedViewport=NSZeroSize; [self setFitMessage:nil];
            } else if(NSEqualSizes(desired,_failedViewport)) {
                [self reportUnmatched:desired actual:_lastGoodSize];
            }
            _restoreSize=NO;
        }
        [self showDesktop];
        if(_phase==SessionStreaming) [self startFileClipboard:d];
        if ([d[@"notice"] isKindOfClass:NSString.class] && [d[@"notice"] length]) _warning=d[@"notice"];
    } else if([d[@"type"] isEqual:@"clip"] && _phase==SessionStreaming && _clipboard.state==NSControlStateValueOn &&
              [d[@"text"] isKindOfClass:NSString.class]) {
        NSPasteboard *p=NSPasteboard.generalPasteboard; [p clearContents];
        [p setString:d[@"text"] forType:NSPasteboardTypeString]; _change=p.changeCount;
        [_files localCopy:@[] change:_change]; _remoteFileChange=-1;
    }
}
- (void)setFileStatus:(BOOL)incoming message:(NSString *)message duration:(NSTimeInterval)duration {
    NSUInteger slot=incoming?1:0;
    _fileStatus[slot]=message;
    _fileUntil[slot]=duration>0?CACurrentMediaTime()+duration:0;
    [self updateBanner];
}
- (void)startFileClipboard:(NSDictionary *)ready {
    if(_shareFiles.state!=NSControlStateValueOn) return;
    id session=ready[@"file_session"];
    NSCharacterSet *nonHex=[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet;
    if(![ready[@"file_clipboard"] isEqual:@1] || ![session isKindOfClass:NSString.class] || [session length]!=32 ||
       [session rangeOfCharacterFromSet:nonHex].location!=NSNotFound) {
        [self setFileStatus:NO message:@"This version of Pulse does not support file sharing. Update Pulse on Windows." duration:15]; return;
    }
    _files=[[EchoFileClipboard alloc] initWithPasteboard:NSPasteboard.generalPasteboard cacheDirectory:EchoFileCacheDirectory()];
    __weak EchoApp *weakSelf=self; __weak EchoFileClipboard *active=_files;
    _files.status=^(BOOL incoming,NSString *message,NSTimeInterval duration) {
        EchoApp *app=weakSelf;
        if(app && app->_files==active && app->_phase==SessionStreaming)
            [app setFileStatus:incoming message:message duration:duration];
    };
    _files.published=^(NSInteger change) {
        EchoApp *app=weakSelf;
        if(app && app->_files==active) {app->_change=change; app->_remoteFileChange=change;}
    };
    [_files startWithHost:_sessionHost port:_port fingerprint:_fingerprint token:_accessToken session:session];
}
- (void)clipboardTick {
    if(_phase!=SessionStreaming || (_clipboard.state!=NSControlStateValueOn && !_files)) return;
    NSPasteboard *p=NSPasteboard.generalPasteboard; if(p.changeCount==_change) return;
    NSInteger change=p.changeCount;
    BOOL hasFiles=EchoPasteboardHasFileURLs(p);
    NSArray<NSURL *> *urls=(hasFiles && _files)?EchoPasteboardFileURLs(p):@[];
    NSString *text=(!hasFiles && _clipboard.state==NSControlStateValueOn)?[p stringForType:NSPasteboardTypeString]:nil;
    if(p.changeCount!=change) return;
    _change=change; _remoteFileChange=-1;
    [_files localCopy:urls change:change];
    if(text && [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]<=500000) [_link sendJSON:@{@"type":@"clip",@"text":text}];
}
- (BOOL)preparePaste {
    [self clipboardTick];
    NSPasteboard *p=NSPasteboard.generalPasteboard;
    NSInteger change=p.changeCount;
    if(_shareFiles.state!=NSControlStateValueOn || change==_remoteFileChange || !EchoPasteboardHasFileURLs(p)) return NO;
    if(!_files) {
        [self setFileStatus:NO message:@"File sharing is unavailable. Update Pulse and reconnect Echo." duration:12]; return YES;
    }
    NSArray<NSURL *> *urls=EchoPasteboardFileURLs(p);
    if(p.changeCount!=change) return YES;
    __weak EchoApp *weakSelf=self; __weak EchoLink *active=_link;
    return [_files deferPasteOfURLs:urls change:change completion:^{
        EchoApp *app=weakSelf;
        if(app && app->_phase==SessionStreaming && app->_link==active && NSApp.isActive &&
           app->_screen.isKeyWindow && app->_screen.firstResponder==app->_input) [app->_input sendClipboardPaste];
    }];
}
- (void)createDesktopWindow {
    NSScreen *display=_setup.screen?:NSScreen.mainScreen;
    if([self isMatch]) {
        NSWindowStyleMask style=NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable;
        NSRect available=display.visibleFrame;
        CGFloat titleHeight=[NSWindow frameRectForContentRect:NSZeroRect styleMask:style].size.height;
        NSSize initial=EchoMatchSize(NSMakeSize(MIN(1280.,available.size.width),MIN(800.,available.size.height-titleHeight)));
        _screen=[[StreamWindow alloc] initWithContentRect:NSMakeRect(0,0,initial.width,initial.height)
                styleMask:style backing:NSBackingStoreBuffered defer:NO];
        _screen.title=@"Windows desktop"; _screen.contentMinSize=NSMakeSize(320,200);
        _screen.collectionBehavior=NSWindowCollectionBehaviorFullScreenPrimary;
        NSSize outer=_screen.frame.size;
        [_screen setFrameOrigin:NSMakePoint(floor(NSMidX(available)-outer.width/2),floor(NSMidY(available)-outer.height/2))];
    } else {
        NSRect frame=display.frame;
        _screen=[[StreamWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
                                backing:NSBackingStoreBuffered defer:NO screen:nil];
        [_screen setFrame:frame display:NO];
        _screen.collectionBehavior=NSWindowCollectionBehaviorMoveToActiveSpace;
    }
    _screen.backgroundColor=NSColor.blackColor; _screen.delegate=self;
    _screen.releasedWhenClosed=NO; _screen.acceptsMouseMovedEvents=YES;
}
- (NSRect)videoRect {
    NSView *content=_screen.contentView;
    NSRect bounds=content.bounds;
    BOOL safe=[_profile isEqualToString:@"retina"] || ([self isMatch] && (_screen.styleMask&NSWindowStyleMaskFullScreen));
    if(!safe) return bounds;
    NSScreen *display=_screen.screen?:NSScreen.mainScreen;
    NSRect desktop=EchoSafeDisplayRect(display.frame,display.safeAreaInsets);
    NSRect safeInWindow=[_screen convertRectFromScreen:desktop];
    return NSIntersectionRect(bounds,[content convertRect:safeInWindow fromView:nil]);
}
- (NSSize)currentFitTarget {
    if(_startFullScreen) {
        NSScreen *display=_screen.screen?:(_setup.screen?:NSScreen.mainScreen);
        return EchoMatchSize(EchoSafeDisplayRect(display.frame,display.safeAreaInsets).size);
    }
    return EchoMatchSize([self videoRect].size);
}
- (void)layoutDesktop {
    if(!_input) return;
    NSRect rect=[self videoRect];
    if(NSIsEmptyRect(rect)) return;
    _input.frame=rect;
    CGFloat width=MAX(0.,MIN(900.,rect.size.width-24.));
    _hud.frame=NSMakeRect(NSMinX(rect)+12,NSMinY(rect)+12,width,24);
    CGFloat bannerHeight=[_fitBanner.cell cellSizeForBounds:NSMakeRect(0,0,width,CGFLOAT_MAX)].height;
    _fitBanner.frame=NSMakeRect(NSMinX(rect)+12,NSMinY(rect)+40,width,MIN(MAX(0.,rect.size.height-40),MAX(24.,ceil(bannerHeight))));
}
- (void)scheduleFit {
    [_resizeTimer invalidate]; _resizeTimer=nil;
    if(![self isMatch] || _legacyRetina || _phase!=SessionStreaming || !_hadDesktop || _changingFullScreen ||
       _startFullScreen || _screen.inLiveResize || _screen.isMiniaturized) return;
    __weak EchoApp *weakSelf=self;
    _resizeTimer=[NSTimer timerWithTimeInterval:.35 repeats:NO block:^(NSTimer *timer){[weakSelf applyFit];}];
    [NSRunLoop.mainRunLoop addTimer:_resizeTimer forMode:NSRunLoopCommonModes];
}
- (void)applyFit {
    _resizeTimer=nil;
    if(_legacyRetina || _phase!=SessionStreaming || _screen.inLiveResize || _changingFullScreen || _screen.isMiniaturized) return;
    NSSize desired=[self currentFitTarget];
    if(NSEqualSizes(desired,_lastGoodSize)) {
        _failedViewport=NSZeroSize; [self setFitMessage:nil]; return;
    }
    if(NSEqualSizes(desired,_failedViewport)) return;
    if(![self canRequestSize:desired]) {
        _failedViewport=desired; [self reportUnmatched:desired actual:_lastGoodSize]; return;
    }
    _failedViewport=NSZeroSize;
    [self setFitMessage:[NSString stringWithFormat:@"Adjusting Windows to %@…",dimensions(desired)]];
    // Release held keys through the old connection before stopping capture.
    [self pauseMedia];
    [self waitForResizeClose];
    [_link sendJSON:@{@"op":@"stop"}];
}
- (void)waitForResizeClose {
    _phase=SessionStoppingForResize;
    __weak EchoApp *weakSelf=self; __weak EchoLink *old=_link;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        EchoApp *app=weakSelf;
        if(app && app->_phase==SessionStoppingForResize && app->_link==old)
            [app finish:@"Pulse did not finish releasing the previous display. Reconnect to continue."];
    });
}
- (void)geometryChanged {
    [self layoutDesktop]; [self scheduleFit];
}
- (void)windowDidResize:(NSNotification *)n { if(n.object==_screen) [self geometryChanged]; }
- (void)windowDidEndLiveResize:(NSNotification *)n { if(n.object==_screen) [self geometryChanged]; }
- (void)windowDidChangeScreen:(NSNotification *)n { if(n.object==_screen) [self geometryChanged]; }
- (void)windowDidDeminiaturize:(NSNotification *)n { if(n.object==_screen) [self geometryChanged]; }
- (void)applicationDidChangeScreenParameters:(NSNotification *)n { if(_screen) [self geometryChanged]; }
- (void)windowWillEnterFullScreen:(NSNotification *)n { if(n.object==_screen) _changingFullScreen=YES; }
- (void)windowWillExitFullScreen:(NSNotification *)n { if(n.object==_screen) _changingFullScreen=YES; }
- (void)finishFullScreenChange {
    _changingFullScreen=NO; _startFullScreen=NO;
    if([self isMatch] && _screen) {
        BOOL windowed=(_screen.styleMask&NSWindowStyleMaskFullScreen)==0;
        _windowed.state=windowed?NSControlStateValueOn:NSControlStateValueOff;
        [NSUserDefaults.standardUserDefaults setBool:windowed forKey:@"matchWindowed"];
    }
    [self geometryChanged];
}
- (void)windowDidEnterFullScreen:(NSNotification *)n { if(n.object==_screen) [self finishFullScreenChange]; }
- (void)windowDidExitFullScreen:(NSNotification *)n { if(n.object==_screen) [self finishFullScreenChange]; }
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window { if(window==_screen) [self finishFullScreenChange]; }
- (void)windowDidFailToExitFullScreen:(NSWindow *)window { if(window==_screen) [self finishFullScreenChange]; }
- (void)showDesktop {
    BOOL first=!_hadDesktop;
    _hadDesktop=YES;
    if(!_screen) [self createDesktopWindow];
    if(![self isMatch]) [NSApp setPresentationOptions:NSApplicationPresentationHideDock|NSApplicationPresentationHideMenuBar];
    __weak EchoApp *weakSelf=self; __weak EchoLink *active=_link;
    if(first) {
        _input=[[InputView alloc] initWithFrame:[self videoRect] device:MTLCreateSystemDefaultDevice()];
        [_screen.contentView addSubview:_input];
        _hud=[NSTextField labelWithString:@"Waiting for video from Pulse…"];
        _hud.hidden=!_showStats; _hud.font=[NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium];
        _hud.drawsBackground=YES; _hud.backgroundColor=[NSColor colorWithWhite:0 alpha:.75]; _hud.textColor=NSColor.whiteColor;
        [_screen.contentView addSubview:_hud];
        _fitBanner=[NSTextField wrappingLabelWithString:@""];
        _fitBanner.textColor=NSColor.whiteColor; _fitBanner.drawsBackground=YES;
        _fitBanner.backgroundColor=[NSColor colorWithWhite:0 alpha:.78]; _fitBanner.hidden=YES;
        [_screen.contentView addSubview:_fitBanner];
        _events=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown|NSEventMaskKeyUp|NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *event) {
            EchoApp *app=weakSelf;
            if(!app || !app->_screen.isKeyWindow) return event;
            if(event.type==NSEventTypeKeyDown && event.keyCode!=9) [app->_files cancelPendingPaste];
            NSEventModifierFlags flags=event.modifierFlags & (NSEventModifierFlagCommand|NSEventModifierFlagControl|NSEventModifierFlagShift|NSEventModifierFlagOption);
            if(event.type!=NSEventTypeFlagsChanged && flags==(NSEventModifierFlagControl|NSEventModifierFlagOption) &&
               [event.charactersIgnoringModifiers.lowercaseString isEqual:@"l"]) {
                if(event.type==NSEventTypeKeyDown && !event.isARepeat) [app measureLatency:nil];
                return nil;
            }
            if([app isMatch] && event.type!=NSEventTypeFlagsChanged) {
                NSString *key=event.charactersIgnoringModifiers.lowercaseString;
                if(flags==(NSEventModifierFlagCommand|NSEventModifierFlagControl) && [key isEqual:@"f"]) {
                    if(event.type==NSEventTypeKeyDown && !event.isARepeat) [app->_screen toggleFullScreen:nil];
                    return nil;
                }
                if(flags==NSEventModifierFlagCommand && [key isEqual:@"m"] && !(app->_screen.styleMask&NSWindowStyleMaskFullScreen)) {
                    if(event.type==NSEventTypeKeyDown && !event.isARepeat) [app->_screen performMiniaturize:nil];
                    return nil;
                }
            }
            [app->_input keyEvent:event]; return nil;
        }];
        _change=NSPasteboard.generalPasteboard.changeCount;
        [self startMetrics];
    }
    _input.streamWidth=_w; _input.streamHeight=_h;
    _video=[[EchoVideo alloc] initWithView:_input];
    if(!_video) { [self finish:@"Metal could not open the Mac GPU."]; return; }
    _audio=[EchoAudio new];
    __weak EchoVideo *activeVideo=_video;
    _input.sendInput=^(NSDictionary *d){
        EchoApp *app=weakSelf;
        if(app && ([d[@"type"] isEqual:@"text"] || [d[@"type"] isEqual:@"scroll"] ||
           (([d[@"type"] isEqual:@"button"] || [d[@"type"] isEqual:@"key"]) && [d[@"down"] boolValue])))
            [app->_files cancelPendingPaste];
        if([d[@"type"] isEqual:@"key"] && [d[@"vk"] integerValue]==119 && [d[@"down"] boolValue])
            [activeVideo noteLatencyKeyDown];
        [active sendJSON:d];
    };
    _input.beforePaste=^BOOL{return [weakSelf preparePaste];};
    _input.shortcut=^(unichar code){[weakSelf shortcut:code];};
    _video.failure=^(NSString *s){dispatch_async(dispatch_get_main_queue(),^{EchoApp *a=weakSelf;if(a && a->_link==active)[a finish:s];});};
    _video.latencyStatus=^(NSString *status){
        dispatch_async(dispatch_get_main_queue(),^{
            EchoApp *app=weakSelf;
            if(!app || app->_link!=active || app->_phase!=SessionStreaming) return;
            app->_latencyMessage=status; app->_latencyUntil=CACurrentMediaTime()+15; [app updateBanner];
        });
    };
    EchoVideo *receiver=_video;
    _link.onVideo=^(NSData *bytes){[receiver feed:bytes];};
    _audio.micBytes=^(NSData *d){[active send:'M' data:d];};
    [_input setRemoteCursorShape:@"arrow" visible:_localCursor];
    [self layoutDesktop];
    _prior=@[@0,@0,@0]; _clockAt=CACurrentMediaTime();
    _clock=[NSTimer timerWithTimeInterval:.15 repeats:YES block:^(NSTimer *timer){[weakSelf tick];}];
    [NSRunLoop.mainRunLoop addTimer:_clock forMode:NSRunLoopCommonModes];
    if(first) {
        [_setup orderOut:nil]; [NSApp activateIgnoringOtherApps:YES];
        [_screen makeKeyAndOrderFront:nil]; [_screen makeFirstResponder:_input];
        if(_startFullScreen) { _changingFullScreen=YES; [_screen toggleFullScreen:nil]; }
    }
    [self updateCursorVisibility];
    if(_wantMic) [self startMic];
    [self scheduleFit];
}
- (void)startMetrics {
    NSURL *dir=[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Echo"] isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nullptr];
    NSURL *f=[dir URLByAppendingPathComponent:@"latest-session.csv"];
    NSData *header=[@"seconds,width,height,received_fps,decoded_fps,presented_fps\n" dataUsingEncoding:NSUTF8StringEncoding];
    if([header writeToURL:f options:NSDataWritingAtomic error:nullptr]) {
        _metrics=[NSFileHandle fileHandleForWritingToURL:f error:nullptr]; [_metrics seekToEndOfFile];
    }
}
- (void)tick {
    [self clipboardTick]; [self updateBanner]; double now=CACurrentMediaTime(),dt=now-_clockAt;
    if(dt<1 || !_video) return; _clockAt=now;
    CGSize pixels=_video.decodedSize;
    if(pixels.width<=0 || pixels.height<=0) return;
    _w=(NSUInteger)pixels.width; _h=(NSUInteger)pixels.height;
    if(_legacyRetina && !NSEqualSizes(pixels,_lastGoodSize)) [self reportLegacySize:pixels];
    else if([self isMatch] && !NSEqualSizes(pixels,_lastGoodSize)) {
        _lastGoodSize=pixels; _failedViewport=[self currentFitTarget];
        [self setFitMessage:[NSString stringWithFormat:@"Windows is sending %@. The Mac viewport is %@.",dimensions(pixels),dimensions(_failedViewport)]];
    }
    _input.streamWidth=_w; _input.streamHeight=_h;
    NSArray<NSNumber *> *c=[_video counts]; double fps[3];
    for(int i=0;i<3;i++) fps[i]=(c[i].doubleValue-_prior[i].doubleValue)/dt; _prior=c;
    _hud.hidden=!_showStats; _hud.stringValue=[NSString stringWithFormat:
        @" %lu×%lu   ↓ %.1f   Dec. %.1f   Display %.1f FPS   Mic %@   ⌃⌥Esc exit ",
        (unsigned long)_w,(unsigned long)_h,fps[0],fps[1],fps[2],_micOn?(_micAccepted?@"on":@"connecting"):@"off"];
    if(_warning.length && _showStats) { _hud.stringValue=_warning; _warning=nil; }
    NSString *row=[NSString stringWithFormat:@"%.3f,%lu,%lu,%.2f,%.2f,%.2f\n",now,(unsigned long)_w,(unsigned long)_h,fps[0],fps[1],fps[2]];
    if(_metrics) { NSError *err=nil; [_metrics writeData:[row dataUsingEncoding:NSUTF8StringEncoding] error:&err]; if(err) _metrics=nil; }
}
- (void)changeMic {
    if(_phase!=SessionStreaming || _requestingMic) return;
    _wantMic=!_wantMic;
    if(!_wantMic) { _micOn=NO; _micAccepted=NO; [_audio stopMic]; [_link sendJSON:@{@"op":@"mic",@"enabled":@NO}]; return; }
    [self startMic];
}
- (void)startMic {
    if(_micOn || _requestingMic || !_wantMic) return;
    _requestingMic=YES; NSUInteger g=++_micGeneration;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted){
        dispatch_async(dispatch_get_main_queue(),^{
            if(g!=self->_micGeneration || self->_phase!=SessionStreaming) return;
            self->_requestingMic=NO;
            if(!granted) { self->_wantMic=NO; self->_warning=@"Allow Echo in System Settings → Privacy & Security → Microphone."; return; }
            [self->_link sendJSON:@{@"op":@"mic",@"enabled":@YES}];
            NSError *error=nil; self->_micOn=[self->_audio startMic:&error];
            if(!self->_micOn) {
                self->_wantMic=NO; self->_warning=error.localizedDescription?:@"No microphone input is available.";
                [self->_link sendJSON:@{@"op":@"mic",@"enabled":@NO}];
            }
        });
    }];
}
- (void)shortcut:(unichar)c {
    if(c=='q') {[_input releaseInputs]; [_link sendJSON:@{@"op":@"stop"}]; [self finish:@"Session ended."]; }
    if(c=='i') {
        _showStats=!_showStats;
        [NSUserDefaults.standardUserDefaults setBool:_showStats forKey:@"showSessionStatistics"];
        _hud.hidden=!_showStats; [self updateBanner];
    }
    if(c=='m') [self changeMic];
    if(c=='k') _warning=@"Keyboard input switched between text and physical keys.";
    if(c=='h') [NSApp hide:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    if(_hadDesktop) {
        if(_screen.isMiniaturized) [_screen deminiaturize:nil];
        [_screen makeKeyAndOrderFront:nil];
    } else [_setup makeKeyAndOrderFront:nil];
    return YES;
}
- (void)updateCursorVisibility {
    // Match uses a view-local transparent cursor for hosts that still draw it in the video.
    // The title bar and resize handles always keep their normal system cursors.
    BOOL hide=(_phase==SessionStreaming && _screen.isKeyWindow && !_localCursor && ![self isMatch]);
    if(hide && !_cursorHidden) { [NSCursor hide]; _cursorHidden=YES; }
    if(!hide && _cursorHidden) { [NSCursor unhide]; _cursorHidden=NO; }
}
- (void)windowDidResignKey:(NSNotification *)n {
    if(n.object==_screen) { [_files cancelPendingPaste]; [_input releaseInputs]; if(_cursorHidden){[NSCursor unhide];_cursorHidden=NO;} }
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    if(n.object==_screen) [self updateCursorVisibility];
}
- (void)pauseMedia {
    [_files stop]; _files=nil; _fileStatus[0]=nil; _fileStatus[1]=nil;
    [_input releaseInputs]; _input.sendInput=nil; _input.beforePaste=nil;
    _link.onVideo=nil; _audio.micBytes=nil;
    [_clock invalidate]; _clock=nil; ++_micGeneration; _requestingMic=NO; _micOn=NO; _micAccepted=NO;
    [_audio stop]; _audio=nil; _input.paused=YES; _input.delegate=nil; [_video stop]; _video=nil;
    [_input setRemoteCursorShape:@"arrow" visible:YES];
    if(_cursorHidden){[NSCursor unhide];_cursorHidden=NO;}
    _localCursor=NO;
    _latencyMessage=nil; _latencyUntil=0; [self updateBanner];
}
- (void)finish:(NSString *)reason {
    _phase=SessionIdle;
    [_resizeTimer invalidate]; _resizeTimer=nil;
    [self pauseMedia]; EchoLink *old=_link; _link=nil; [old close];
    if(_events) {[NSEvent removeMonitor:_events];_events=nil;}
    [_metrics closeFile]; _metrics=nil;
    if(_screen){_screen.delegate=nil; [_screen orderOut:nil]; [_screen close]; _screen=nil; _input=nil; _hud=nil; _fitBanner=nil;}
    _hadDesktop=NO; _restoreSize=NO; _startFullScreen=NO; _changingFullScreen=NO; _wantMic=NO; _legacyRetina=NO;
    _requestedSize=NSZeroSize; _lastGoodSize=NSZeroSize; _failedViewport=NSZeroSize;
    _matchCapabilities=nil; _accessToken=nil; _sessionHost=nil; _fitMessage=nil;
    [NSApp setPresentationOptions:NSApplicationPresentationDefault];
    _connect.enabled=(_hostConfig!=nil); _rePair.enabled=(_hostConfig!=nil); _importProfile.enabled=YES;
    _mode.enabled=YES; _windowed.enabled=YES; _host.enabled=YES; _pin.enabled=YES;
    _mic.enabled=YES; _clipboard.enabled=YES; _shareFiles.enabled=YES; _state.stringValue=reason;
    [_setup makeKeyAndOrderFront:nil];
}
- (BOOL)windowShouldClose:(NSWindow *)window {
    if(window==_setup) { [NSApp terminate:nil]; return NO; }
    if(window==_screen) { [self shortcut:'q']; return NO; }
    return YES;
}
- (void)applicationWillTerminate:(NSNotification *)n { [_files stop]; if(_link) {[_link sendJSON:@{@"op":@"stop"}]; [_audio stop]; [_video stop]; [_link close];} }
@end
int main(int argc,const char **argv) {
    @autoreleasepool {
        NSApplication *app=NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) EchoApp *delegate=[EchoApp new];
        app.delegate=delegate; [app run];
    }
    return 0;
}
