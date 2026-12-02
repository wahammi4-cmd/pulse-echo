#pragma once
#import <Foundation/Foundation.h>

@interface EchoFileChannel : NSObject
@property (copy) void (^connected)(void);
@property (copy) void (^received)(char type, NSData *data);
@property (copy) void (^closed)(void);
- (instancetype)initWithReceiveQueue:(dispatch_queue_t)queue;
- (void)openHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)fingerprint;
// Both writes wait for Network.framework to accept the frame. Use worker queues.
- (BOOL)sendJSON:(NSDictionary *)message error:(NSError **)error;
- (BOOL)sendData:(NSData *)chunk error:(NSError **)error;
- (void)close;
@end
