#pragma once
#import <AppKit/AppKit.h>

BOOL EchoPasteboardHasFileURLs(NSPasteboard *board);
NSArray<NSURL *> *EchoPasteboardFileURLs(NSPasteboard *board);

@interface EchoFileClipboard : NSObject
// Called on the main queue. A duration of zero keeps a progress message visible.
@property (copy) void (^status)(BOOL receiving, NSString *message, NSTimeInterval duration);
@property (copy) void (^published)(NSInteger change);
- (instancetype)initWithPasteboard:(NSPasteboard *)board cacheDirectory:(NSURL *)cache;
- (void)startWithHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)fingerprint
                token:(NSString *)token session:(NSString *)session;
- (void)localCopy:(NSArray<NSURL *> *)urls change:(NSInteger)change;
- (BOOL)deferPasteOfURLs:(NSArray<NSURL *> *)urls change:(NSInteger)change completion:(dispatch_block_t)paste;
- (void)cancelPendingPaste;
- (void)stop;
@end
