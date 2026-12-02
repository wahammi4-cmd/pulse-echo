#import "Echo.h"
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface StreamWindow : NSWindow
@end
@implementation StreamWindow
- (BOOL)canBecomeKeyWindow {return YES;}
- (BOOL)canBecomeMainWindow {return YES;}
@end

@interface EchoApp : NSObject <NSApplicationDelegate,NSWindowDelegate>
@end
@implementation EchoApp {
    NSWindow *_setup,*_screen;
    NSTextField *_host,*_pin,*_state,*_hud;
    NSPopUpButton *_mode;
    NSButton *_connect,*_clipboard,*_mic,*_rePair,*_importProfile;
    NSString *_fingerprint,*_profile,*_warning;
    NSUInteger _port,_w,_h;
    NSDictionary *_hostConfig;
    EchoLink *_link;
    EchoAudio *_audio;
    EchoVideo *_video;
    InputView *_input;
    NSTimer *_clock;
    NSArray<NSNumber *> *_prior;
    double _clockAt;
    NSInteger _change;
    BOOL _micOn,_micAccepted,_showStats,_requestingMic,_cursorHidden;
    NSUInteger _micGeneration;
    id _events;
    NSFileHandle *_metrics;
}
static NSTextField *label(NSString *s,CGFloat size) {
    NSTextField *v=[NSTextField wrappingLabelWithString:s];
    v.font=[NSFont systemFontOfSize:size]; return v;
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSMenu *bar=[[NSMenu alloc]init],*menu=[[NSMenu alloc]initWithTitle:@"Echo"];
    NSMenuItem *appItem=[[NSMenuItem alloc]init]; [bar addItem:appItem]; appItem.submenu=menu;
    [menu addItemWithTitle:@"Salir de Echo" action:@selector(terminate:) keyEquivalent:@"q"]; NSApp.mainMenu=bar;
    _hostConfig=EchoValidatedHostProfile([NSUserDefaults.standardUserDefaults dictionaryForKey:@"pulseHostProfile"]);
    if (!_hostConfig) {
        NSURL *legacy=[NSBundle.mainBundle URLForResource:@"host" withExtension:@"json"];
        if (legacy) _hostConfig=[self readProfile:legacy];
    }
    _fingerprint=_hostConfig[@"cert_sha256"] ?: @"";
    _port=[_hostConfig[@"port"] unsignedIntegerValue] ?: 48770;
    BOOL valid=_hostConfig!=nil;
    _setup=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,462,528)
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
    _importProfile=[NSButton buttonWithTitle:@"Importar perfil de Pulse…" target:self action:@selector(importProfile:)];
    [s addArrangedSubview:_importProfile]; [s addArrangedSubview:label(@"Dirección de Pulse",12)];
    _host=[NSTextField textFieldWithString:valid?([NSUserDefaults.standardUserDefaults stringForKey:@"lastHost"]?:_hostConfig[@"host"]):@""];
    [s addArrangedSubview:_host]; [_host.widthAnchor constraintEqualToAnchor:s.widthAnchor].active=YES;
    [s addArrangedSubview:label(@"Código de emparejamiento de Pulse",12)];
    _pin=[NSSecureTextField new]; _pin.placeholderString=@"Sólo para el primer emparejamiento";
    [s addArrangedSubview:_pin]; [_pin.widthAnchor constraintEqualToAnchor:s.widthAnchor].active=YES;
    [s addArrangedSubview:label(@"Pantalla y frecuencia",12)];
    _mode=[[NSPopUpButton alloc]initWithFrame:NSZeroRect pullsDown:NO];
    [_mode addItemsWithTitles:@[@"Retina bajo la cámara · 2560 × 1600 · 60 FPS",@"Panel completo · 2560 × 1664 · 60 FPS",
                                 @"Monitor externo 4K · 3840 × 2160 · 60 FPS",@"Escritorio actual del PC · 60 FPS"]];
    NSInteger idx=[NSUserDefaults.standardUserDefaults integerForKey:@"profile"]; if(idx>=0 && idx<4) [_mode selectItemAtIndex:idx];
    [s addArrangedSubview:_mode];
    _clipboard=[NSButton checkboxWithTitle:@"Compartir texto copiado durante la sesión" target:nil action:nil];
    _clipboard.state=NSControlStateValueOn; [s addArrangedSubview:_clipboard];
    _mic=[NSButton checkboxWithTitle:@"Enviar mi micrófono a Windows" target:nil action:nil]; [s addArrangedSubview:_mic];
    _connect=[NSButton buttonWithTitle:@"Conectar al escritorio" target:self action:@selector(connect:)];
    _connect.keyEquivalent=@"\r"; _connect.enabled=valid; [s addArrangedSubview:_connect];
    _rePair=[NSButton buttonWithTitle:@"Volver a emparejar con otro código" target:self action:@selector(pairAgain:)];
    _rePair.enabled=valid;
    [s addArrangedSubview:_rePair];
    _state=label(valid?@"Control + Opción + Esc sale del escritorio.":@"Importa el archivo host.json de tu PC para emparejar Echo.",12);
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
    choose.message=@"Selecciona el perfil que exportaste en tu PC desde Pulse.";
    [choose beginSheetModalForWindow:_setup completionHandler:^(NSModalResponse response) {
        if (response!=NSModalResponseOK) return;
        NSDictionary *profile=[self readProfile:choose.URL];
        if (!profile) { self->_state.stringValue=@"Perfil no válido. Exporta host.json desde Pulse y vuelve a seleccionarlo."; return; }
        self->_hostConfig=profile;
        self->_fingerprint=profile[@"cert_sha256"];
        self->_port=[profile[@"port"] unsignedIntegerValue];
        self->_host.stringValue=profile[@"host"];
        self->_pin.stringValue=@"";
        [NSUserDefaults.standardUserDefaults setObject:profile forKey:@"pulseHostProfile"];
        [NSUserDefaults.standardUserDefaults setObject:profile[@"host"] forKey:@"lastHost"];
        self->_connect.enabled=YES; self->_rePair.enabled=YES;
        self->_state.stringValue=@"Perfil importado. Abre Emparejar Mac en Pulse para obtener el primer código.";
        [self->_setup makeFirstResponder:self->_pin];
    }];
}
- (void)pairAgain:(id)sender { [self begin:YES]; }
- (void)connect:(id)sender { [self begin:NO]; }
- (void)begin:(BOOL)forcePair {
    if(_link) return;
    NSString *host=[_host.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!host.length || _fingerprint.length!=64) { _state.stringValue=@"Comprueba la dirección y el archivo host.json."; return;}
    NSString *token=forcePair?nil:EchoToken(_fingerprint);
    NSString *pin=_pin.stringValue;
    if(!token.length && (pin.length!=8 || [pin rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location!=NSNotFound)) {
        _state.stringValue=@"Abre Pulse en Windows e introduce su código de ocho cifras."; [_setup makeFirstResponder:_pin]; return;
    }
    [NSUserDefaults.standardUserDefaults setObject:host forKey:@"lastHost"];
    NSInteger idx=_mode.indexOfSelectedItem;
    _profile=@[@"retina",@"panel",@"4k",@"desktop"][idx];
    [NSUserDefaults.standardUserDefaults setInteger:idx forKey:@"profile"];
    _warning=nil; _state.stringValue=@"Conectando con Pulse…"; _connect.enabled=NO; _rePair.enabled=NO; _importProfile.enabled=NO;
    _link=[EchoLink new];
    __weak EchoApp *weakSelf=self; __weak EchoLink *weakLink=_link;
    _link.onReady=^{
        EchoApp *app=weakSelf; EchoLink *link=weakLink;
        if(!app || app->_link!=link) return;
        if(token.length) [link sendJSON:@{@"op":@"start",@"token":token,@"profile":app->_profile,
                                          @"clipboard":@(app->_clipboard.state==NSControlStateValueOn),
                                          @"bitrate":[app->_profile isEqualToString:@"4k"]?@50:@40}];
        else [link sendJSON:@{@"op":@"pair",@"pin":pin,@"name":@"Echo"}];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,45*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            EchoApp *a=weakSelf; EchoLink *l=weakLink;
            if(a && l && a->_link==l && !a->_screen) [a finish:@"Pulse no ha terminado de abrir el escritorio."];
        });
    };
    _link.onMessage=^(char type,NSData *body){
        EchoApp *a=weakSelf; if(!a || a->_link!=weakLink) return;
        if(type=='A') [a->_audio play:body];
        else {
            id obj=[NSJSONSerialization JSONObjectWithData:body options:0 error:nullptr];
            if([obj isKindOfClass:NSDictionary.class]) [a event:obj];
        }
    };
    _link.onClose=^(NSString *why){ EchoApp *a=weakSelf; if(a && a->_link==weakLink) [a finish:why]; };
    [_link openHost:host port:_port fingerprint:_fingerprint];
}
- (void)event:(NSDictionary *)d {
    NSString *op=d[@"op"]; NSString *msg=[d[@"message"] isKindOfClass:NSString.class]?d[@"message"]:@"";
    if([op isEqual:@"paired"]) {
        NSString *token=d[@"token"];
        if(![token isKindOfClass:NSString.class] || !token.length || !EchoSaveToken(_fingerprint,token)) {
            [self finish:@"El llavero no pudo guardar el emparejamiento."]; return;
        }
        [self finish:@"Emparejamiento guardado."]; _pin.stringValue=@""; [self begin:NO];
    } else if([op isEqual:@"error"]) [self finish:msg.length?msg:@"Pulse ha rechazado la solicitud."];
    else if([op isEqual:@"warning"]) { _warning=msg; _state.stringValue=msg; if(_screen) {_hud.hidden=NO; _hud.stringValue=msg;} }
    else if([op isEqual:@"mic_state"]) {
        _micAccepted=[d[@"enabled"] boolValue];
        if(!_micAccepted && _micOn) { [_audio stopMic]; _micOn=NO; }
    }
    else if([op isEqual:@"ready"] && !_screen) {
        _w=[d[@"width"] unsignedIntegerValue]; _h=[d[@"height"] unsignedIntegerValue];
        if(!_w||!_h||_w>8192||_h>8192 || ![d[@"codec"] isEqual:@"h264"]) { [self finish:@"Perfil o códec incompatible."]; return; }
        [self showDesktop];
        if ([d[@"notice"] isKindOfClass:NSString.class] && [d[@"notice"] length]) _warning=d[@"notice"];
    } else if([d[@"type"] isEqual:@"clip"] && _screen && _clipboard.state==NSControlStateValueOn &&
              [d[@"text"] isKindOfClass:NSString.class]) {
        NSPasteboard *p=NSPasteboard.generalPasteboard; [p clearContents];
        [p setString:d[@"text"] forType:NSPasteboardTypeString]; _change=p.changeCount;
    }
}
- (void)clipboardTick {
    if(!_screen || _clipboard.state!=NSControlStateValueOn) return;
    NSPasteboard *p=NSPasteboard.generalPasteboard; if(p.changeCount==_change) return;
    _change=p.changeCount; NSString *s=[p stringForType:NSPasteboardTypeString];
    if(s && [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]<=500000) [_link sendJSON:@{@"type":@"clip",@"text":s}];
}
- (void)showDesktop {
    NSScreen *display=_setup.screen?:NSScreen.mainScreen;
    NSRect frame=display.frame;
    _screen=[[StreamWindow alloc]initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
                                        backing:NSBackingStoreBuffered defer:NO screen:nil];
    [_screen setFrame:frame display:NO]; _screen.backgroundColor=NSColor.blackColor; _screen.delegate=self;
    _screen.releasedWhenClosed=NO; _screen.acceptsMouseMovedEvents=YES;
    _screen.collectionBehavior=NSWindowCollectionBehaviorMoveToActiveSpace;
    [NSApp setPresentationOptions:NSApplicationPresentationHideDock|NSApplicationPresentationHideMenuBar];
    NSRect image=_screen.contentView.bounds;
    if([_profile isEqual:@"retina"]) image.size.height-=display.safeAreaInsets.top;
    _input=[[InputView alloc]initWithFrame:image device:MTLCreateSystemDefaultDevice()];
    _input.streamWidth=_w; _input.streamHeight=_h;
    [_screen.contentView addSubview:_input]; _video=[[EchoVideo alloc]initWithView:_input];
    if(!_video) { [self finish:@"Metal no pudo abrir la GPU del Mac."]; return; }
    _audio=[EchoAudio new]; _showStats=YES;
    __weak EchoApp *weakSelf=self; __weak EchoLink *active=_link;
    _input.sendInput=^(NSDictionary *d){[active sendJSON:d];};
    _input.beforePaste=^{[weakSelf clipboardTick];};
    _input.shortcut=^(unichar code){[weakSelf shortcut:code];};
    _video.failure=^(NSString *s){dispatch_async(dispatch_get_main_queue(),^{EchoApp *a=weakSelf;if(a && a->_link==active)[a finish:s];});};
    EchoVideo *receiver=_video;
    _link.onVideo=^(NSData *bytes){[receiver feed:bytes];};
    _audio.micBytes=^(NSData *d){[active send:'M' data:d];};
    _hud=[NSTextField labelWithString:@"Esperando imagen de Pulse…"];
    _hud.font=[NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium];
    _hud.drawsBackground=YES; _hud.backgroundColor=[NSColor colorWithWhite:0 alpha:.75]; _hud.textColor=NSColor.whiteColor;
    _hud.frame=NSMakeRect(12,12,MIN(780.,image.size.width-24),24); [_screen.contentView addSubview:_hud];
    _prior=@[@0,@0,@0]; _clockAt=CACurrentMediaTime(); _change=NSPasteboard.generalPasteboard.changeCount;
    _events=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown|NSEventMaskKeyUp|NSEventMaskFlagsChanged
        handler:^NSEvent *(NSEvent *e){
        EchoApp *a=weakSelf;
        if(a && a->_screen.isKeyWindow) { [a->_input keyEvent:e]; return nil; } return e;
    }];
    _clock=[NSTimer scheduledTimerWithTimeInterval:.15 repeats:YES block:^(NSTimer *timer){[weakSelf tick];}];
    [[NSRunLoop mainRunLoop] addTimer:_clock forMode:NSRunLoopCommonModes];
    [_setup orderOut:nil]; [_screen makeKeyAndOrderFront:nil]; [_screen makeFirstResponder:_input];
    if(!_cursorHidden){[NSCursor hide];_cursorHidden=YES;}
    [self startMetrics];
    if(_mic.state==NSControlStateValueOn) [self changeMic];
}
- (void)startMetrics {
    NSURL *dir=[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Echo"] isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nullptr];
    NSURL *f=[dir URLByAppendingPathComponent:@"ultima-sesion.csv"];
    NSData *header=[@"segundos,ancho,alto,fps_recibidos,fps_decodificados,fps_presentados\n" dataUsingEncoding:NSUTF8StringEncoding];
    if([header writeToURL:f options:NSDataWritingAtomic error:nullptr]) {
        _metrics=[NSFileHandle fileHandleForWritingToURL:f error:nullptr]; [_metrics seekToEndOfFile];
    }
}
- (void)tick {
    [self clipboardTick]; double now=CACurrentMediaTime(),dt=now-_clockAt;
    if(dt<1 || !_video) return; _clockAt=now;
    CGSize pixels=_video.decodedSize;
    if(pixels.width<=0 || pixels.height<=0) return;
    _w=(NSUInteger)pixels.width; _h=(NSUInteger)pixels.height;
    _input.streamWidth=_w; _input.streamHeight=_h;
    NSArray<NSNumber *> *c=[_video counts]; double fps[3];
    for(int i=0;i<3;i++) fps[i]=(c[i].doubleValue-_prior[i].doubleValue)/dt; _prior=c;
    _hud.hidden=!_showStats; _hud.stringValue=[NSString stringWithFormat:
        @" %lu×%lu   ↓ %.1f   Dec. %.1f   Pantalla %.1f FPS   Micro %@   ⌃⌥Esc salir ",
        (unsigned long)_w,(unsigned long)_h,fps[0],fps[1],fps[2],_micOn?(_micAccepted?@"sí":@"conectando"):@"no"];
    if(_warning.length && _showStats) { _hud.stringValue=_warning; _warning=nil; }
    NSString *row=[NSString stringWithFormat:@"%.3f,%lu,%lu,%.2f,%.2f,%.2f\n",now,(unsigned long)_w,(unsigned long)_h,fps[0],fps[1],fps[2]];
    if(_metrics) { NSError *err=nil; [_metrics writeData:[row dataUsingEncoding:NSUTF8StringEncoding] error:&err]; if(err) _metrics=nil; }
}
- (void)changeMic {
    if(_micOn) { _micOn=NO; _micAccepted=NO; [_audio stopMic]; [_link sendJSON:@{@"op":@"mic",@"enabled":@NO}]; return; }
    if(_requestingMic) return;
    _requestingMic=YES; NSUInteger g=++_micGeneration;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted){
        dispatch_async(dispatch_get_main_queue(),^{
            if(g!=self->_micGeneration || !self->_screen) return;
            self->_requestingMic=NO;
            if(!granted) { self->_warning=@"Micrófono denegado. Autoriza Echo en Privacidad y seguridad → Micrófono."; return; }
            [self->_link sendJSON:@{@"op":@"mic",@"enabled":@YES}];
            NSError *error=nil; self->_micOn=[self->_audio startMic:&error];
            if(!self->_micOn) {
                self->_warning=error.localizedDescription?:@"No hay entrada de micrófono disponible.";
                [self->_link sendJSON:@{@"op":@"mic",@"enabled":@NO}];
            }
        });
    }];
}
- (void)shortcut:(unichar)c {
    if(c=='q') {[_link sendJSON:@{@"op":@"stop"}]; [self finish:@"Sesión finalizada."]; }
    if(c=='i') {_showStats=!_showStats; _hud.hidden=!_showStats;}
    if(c=='m') [self changeMic];
    if(c=='k') _warning=@"Modo de teclado alternado entre texto y teclas físicas.";
    if(c=='h') [NSApp hide:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    if(_screen) [_screen makeKeyAndOrderFront:nil]; else [_setup makeKeyAndOrderFront:nil];
    return YES;
}
- (void)windowDidResignKey:(NSNotification *)n {
    if(n.object==_screen) { [_input releaseInputs]; if(_cursorHidden){[NSCursor unhide];_cursorHidden=NO;} }
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    if(n.object==_screen && !_cursorHidden){[NSCursor hide];_cursorHidden=YES;}
}
- (void)finish:(NSString *)reason {
    EchoLink *old=_link; old.onVideo=nil; _link=nil;
    [_input releaseInputs]; [old close];
    if(_events) {[NSEvent removeMonitor:_events];_events=nil;}
    [_clock invalidate]; _clock=nil; ++_micGeneration; _requestingMic=NO; _micOn=NO; _micAccepted=NO;
    [_audio stop]; _audio=nil; _input.paused=YES; _input.delegate=nil; [_video stop]; _video=nil;
    [_metrics closeFile]; _metrics=nil;
    if(_cursorHidden){[NSCursor unhide];_cursorHidden=NO;}
    if(_screen){_screen.delegate=nil; [_screen orderOut:nil]; [_screen close]; _screen=nil; _input=nil; _hud=nil;}
    [NSApp setPresentationOptions:NSApplicationPresentationDefault];
    _connect.enabled=YES; _rePair.enabled=YES; _importProfile.enabled=YES; _state.stringValue=reason;
    [_setup makeKeyAndOrderFront:nil];
}
- (BOOL)windowShouldClose:(NSWindow *)window { if(window==_setup) {[NSApp terminate:nil]; return NO;} return YES;}
- (void)applicationWillTerminate:(NSNotification *)n { if(_link) {[_link sendJSON:@{@"op":@"stop"}]; [_audio stop]; [_video stop]; [_link close];} }
@end
int main(int argc,const char **argv) {
    @autoreleasepool {
        NSApplication *app=NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) EchoApp *delegate=[EchoApp new];
        app.delegate=delegate; [app run];
    }
    return 0;
}
