// Run the production connection state machine with in-memory TLS links. No device,
// window, network connection or Keychain item is accessed.
#define main EchoApplicationMain
#import "../src/main.mm"
#undef main

static void expect(BOOL condition, const char *message) {
    if (!condition) { fprintf(stderr, "%s\n", message); exit(1); }
}
@interface RecordingLink : EchoLink
@property NSMutableArray<NSDictionary *> *requests;
@property NSString *peerAddress, *peerPin;
@property NSUInteger peerPort;
@property BOOL ended;
@end
@implementation RecordingLink
- (instancetype)init { if ((self=[super init])) _requests=[NSMutableArray array]; return self; }
- (void)openHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)fingerprint {
    _peerAddress=host; _peerPort=port; _peerPin=fingerprint;
    self.onReady();
}
- (void)sendJSON:(NSDictionary *)msg { [_requests addObject:msg]; }
- (void)close { _ended=YES; }
@end

@interface ProbeEcho : EchoApp
@property NSMutableArray<RecordingLink *> *connections;
@property NSString *failure;
@property BOOL desktopVisible;
@end
@implementation ProbeEcho
- (instancetype)init {
    if ((self=[super init])) {
        _connections=[NSMutableArray array];
        [self setValue:@"match" forKey:@"profile"];
        [self setValue:@"saved-test-pairing" forKey:@"accessToken"];
        [self setValue:@"test.invalid" forKey:@"sessionHost"];
        [self setValue:@48770 forKey:@"port"];
        [self setValue:@"test-pin" forKey:@"fingerprint"];
        [self openSession];
    }
    return self;
}
- (EchoLink *)newSessionLink { RecordingLink *link=[RecordingLink new]; [self.connections addObject:link]; return link; }
- (void)showDesktop { _desktopVisible=YES; }
- (void)finish:(NSString *)reason { _failure=reason; [self setValue:@(SessionIdle) forKey:@"phase"]; }
@end

static void checkStart(ProbeEcho *app) {
    RecordingLink *link=app.connections.lastObject;
    NSDictionary *start=link.requests.lastObject;
    expect([start[@"op"] isEqual:@"start"] && [start[@"profile"] isEqual:@"retina"], "Expected the standard Retina start.");
    expect([start[@"token"] isEqual:@"saved-test-pairing"] && !start[@"pin"] && !start[@"width"] && !start[@"height"],
           "The authenticated fixed-size request was changed.");
    expect([link.peerAddress isEqual:@"test.invalid"] && link.peerPort==48770 && [link.peerPin isEqual:@"test-pin"],
           "The fallback changed the peer or certificate pin.");
    expect([[app valueForKey:@"profile"] isEqual:@"match"], "The user's display profile was lost.");
}
static NSDictionary *mode(NSInteger width, NSInteger height) {
    return @{@"width":@(width), @"height":@(height)};
}
static void checkModeSelection(ProbeEcho *app, NSArray *modes, NSSize expected) {
    NSDictionary *capabilities=@{@"min_width":@320, @"min_height":@200, @"max_width":@4096,
                                  @"max_height":@4096, @"max_pixels":@8294400, @"modes_known":@YES, @"modes":modes};
    [app setValue:capabilities forKey:@"matchCapabilities"];
    NSSize desired=NSMakeSize(1710,1074);
    expect(NSEqualSizes([app nearestPublishedMode:desired],expected), "The initial matched mode ignored aspect ratio, detail or distance.");
    expect([app canRequestSize:desired]==NSEqualSizes(desired,expected), "A substitute must never count as an exact mode.");
}
int main() {
    @autoreleasepool {
        ProbeEcho *legacy=[ProbeEcho new];
        RecordingLink *old=legacy.connections.firstObject;
        expect([old.requests isEqual:@[@{@"op":@"capabilities", @"token":@"saved-test-pairing"}]], "Expected authenticated capabilities.");
        [legacy event:@{@"op":@"error", @"message":@"Este Mac necesita emparejarse con Pulse."}];
        expect(legacy.connections.count==2 && old.ended, "An old host must receive one fresh pinned connection.");
        checkStart(legacy);
        old.onClose(@"closed");
        [legacy event:@{@"op":@"ready", @"width":@1920, @"height":@1080, @"codec":@"h264"}];
        expect(legacy.desktopVisible && [[legacy valueForKey:@"fitMessage"] containsString:@"1920 × 1080"] &&
               [[legacy valueForKey:@"fitMessage"] containsString:@"Update Pulse"], "The real size and update notice must remain visible.");
        [legacy applyFit];
        expect(legacy.connections.count==2 && legacy.connections.lastObject.requests.count==1, "Window changes must keep the working desktop.");

        ProbeEcho *advertised=[ProbeEcho new];
        [advertised event:@{@"op":@"capabilities", @"profiles":@[@"retina",@"desktop"]}];
        expect(advertised.connections.count==1 && advertised.connections.firstObject.requests.count==2,
               "An authenticated host that advertises its profiles accepts a direct start on its current link.");
        checkStart(advertised);
        [advertised event:@{@"op":@"error", @"message":@"Pairing no longer valid."}];
        expect([advertised.failure isEqual:@"Pairing no longer valid."] && advertised.connections.count==1 &&
               advertised.connections.firstObject.requests.count==2, "A real start rejection must be terminal.");

        ProbeEcho *modern=[ProbeEcho new];
        [modern event:@{@"op":@"error", @"code":@"pairing_required", @"message":@"Pair this Mac with Pulse first."}];
        expect([modern.failure isEqual:@"Pair this Mac with Pulse first."] && modern.connections.count==1 &&
               modern.connections.firstObject.requests.count==1, "A structured authentication error must be shown directly.");
        puts("Passed: older Pulse, authenticated Retina fallback, actual dimensions, rejected start and structured authentication errors.");
        checkModeSelection(modern,@[mode(1920,1080),mode(2560,1600)],NSMakeSize(2560,1600));
        checkModeSelection(modern,@[mode(1440,900),mode(1920,1080),mode(2560,1600)],NSMakeSize(2560,1600));
        checkModeSelection(modern,@[mode(2560,1600),mode(1920,1200),mode(1440,900)],NSMakeSize(1920,1200));
        checkModeSelection(modern,@[mode(1280,800),mode(1440,900)],NSMakeSize(1440,900));
        checkModeSelection(modern,@[mode(1280,720),mode(1920,1080)],NSMakeSize(1920,1080));
        checkModeSelection(modern,@[mode(1920,1080),mode(2560,1600),mode(1710,1074)],NSMakeSize(1710,1074));
        puts("Passed: 1710 × 1074 exact mode, similar aspect ratio, preserved detail and closest available dimensions.");
    }
}
