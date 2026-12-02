#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef BOOL (^EchoFileCancellation)(void);
typedef BOOL (^EchoFileEntrySender)(NSDictionary *entry, NSError **error);
typedef BOOL (^EchoFileDataSender)(NSData *chunk, NSError **error);
typedef BOOL (^EchoFileEndSender)(NSString *sha256, NSError **error);

// Build and send a selection on a worker queue. Each sender must finish writing its
// message before returning, so a large file cannot build an unbounded network queue.
@interface EchoFileSelection : NSObject
@property (readonly, copy) NSString *identifier;
@property (readonly, copy) NSDictionary *offer;
+ (nullable instancetype)selectionWithURLs:(NSArray<NSURL *> *)urls error:(NSError **)error;
+ (nullable instancetype)selectionWithURLs:(NSArray<NSURL *> *)urls
                                cancelled:(nullable EchoFileCancellation)cancelled error:(NSError **)error;
- (BOOL)sendWithEntry:(EchoFileEntrySender)entry fileData:(EchoFileDataSender)data
              fileEnd:(EchoFileEndSender)end cancelled:(nullable EchoFileCancellation)cancelled
                error:(NSError **)error;
@end

// Call the receiver's methods on a single file queue. Keep the receiver alive
// until the returned root URLs have been placed on the pasteboard.
@interface EchoFileReceiver : NSObject
+ (nullable instancetype)receiverWithOffer:(NSDictionary *)offer cacheDirectory:(NSURL *)directory
                                    error:(NSError **)error;
- (BOOL)acceptEntry:(NSDictionary *)entry error:(NSError **)error;
- (BOOL)appendData:(NSData *)data error:(NSError **)error;
- (BOOL)endFileWithSHA256:(NSString *)sha256 error:(NSError **)error;
- (nullable NSArray<NSURL *> *)completeWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (void)cancel;
@end

FOUNDATION_EXPORT NSURL *EchoFileCacheDirectory(void);
// Keeps active transfers, clipboard URLs and completed selections from the past
// seven days so a Finder paste can finish even if the clipboard changes.
FOUNDATION_EXPORT void EchoCleanFileCache(NSURL *directory, NSArray<NSURL *> *protectedURLs);

NS_ASSUME_NONNULL_END
