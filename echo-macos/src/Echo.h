#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MetalKit/MetalKit.h>

typedef void (^JSONSender)(NSDictionary *);
@interface EchoLink : NSObject
@property (copy) void (^onReady)(void);
@property (copy) void (^onMessage)(char, NSData *);
@property (atomic, copy) void (^onVideo)(NSData *);
@property (copy) void (^onClose)(NSString *);
- (void)openHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)fingerprint;
- (void)sendJSON:(NSDictionary *)dict;
- (void)send:(char)kind data:(NSData *)data;
- (void)close;
@end

@interface EchoVideo : NSObject <MTKViewDelegate>
@property (copy) void (^failure)(NSString *);
@property (copy) void (^latencyStatus)(NSString *);
- (instancetype)initWithView:(MTKView *)view;
- (void)feed:(NSData *)data;
- (void)beginLatencyMeasurement;
- (void)noteLatencyKeyDown;
- (void)stop;
- (NSArray<NSNumber *> *)counts;
@property (readonly) CGSize decodedSize;
@end

@interface EchoAudio : NSObject
@property (copy) void (^micBytes)(NSData *);
- (void)play:(NSData *)data;
- (BOOL)startMic:(NSError **)error;
- (void)stopMic;
- (void)stop;
@end

@interface InputView : MTKView <NSTextInputClient>
@property (copy) JSONSender sendInput;
@property (copy) void (^shortcut)(unichar);
@property (copy) BOOL (^beforePaste)(void); // YES defers this Command-V.
@property NSInteger streamWidth, streamHeight;
- (void)keyEvent:(NSEvent *)e;
- (void)sendClipboardPaste;
- (void)releaseInputs;
- (void)setRemoteCursorShape:(NSString *)shape visible:(BOOL)visible;
@end
NSString *EchoToken(NSString *fingerprint);
BOOL EchoSaveToken(NSString *fingerprint, NSString *token);
NSDictionary *EchoValidatedHostProfile(id value);
