#import "FileClipboard.h"
#import "ClipboardFiles.h"
#import "FileChannel.h"

BOOL EchoPasteboardHasFileURLs(NSPasteboard *board) {
    return [board availableTypeFromArray:@[NSPasteboardTypeFileURL, @"NSFilenamesPboardType"]] != nil;
}
NSArray<NSURL *> *EchoPasteboardFileURLs(NSPasteboard *board) {
    if (!EchoPasteboardHasFileURLs(board)) return @[];
    return [board readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}] ?: @[];
}

static NSString *canonicalID(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] != 36) return nil;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:value];
    return uuid && [uuid.UUIDString caseInsensitiveCompare:value] == NSOrderedSame ? uuid.UUIDString.lowercaseString : nil;
}
static NSString *progressText(BOOL incoming, unsigned long long bytes, unsigned long long total,
                              NSUInteger count, NSUInteger entries) {
    NSString *action = incoming ? @"Receiving from Windows" : @"Sending to Windows";
    if (!total) return [NSString stringWithFormat:@"%@ · %lu of %lu items", action,
                        (unsigned long)count, (unsigned long)entries];
    return [NSString stringWithFormat:@"%@ · %@ of %@", action,
            [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile],
            [NSByteCountFormatter stringFromByteCount:(long long)total countStyle:NSByteCountFormatterCountStyleFile]];
}

@interface EchoLocalCopy : NSObject
@property (copy) NSArray<NSURL *> *urls;
@property (copy) NSString *identifier;
@property NSInteger change;
@property BOOL started, acknowledged, failed;
@property (atomic) BOOL cancelled, completionIssued;
@property (copy) dispatch_block_t paste;
@end
@implementation EchoLocalCopy
@end

@interface EchoFileClipboard ()
@property (atomic) BOOL stopped;
@end

@implementation EchoFileClipboard {
    NSPasteboard *_board;
    NSURL *_cache;
    dispatch_queue_t _receive, _send;
    EchoFileChannel *_channel;
    // Main queue: the latest user selection and any corresponding paste command.
    EchoLocalCopy *_local;
    BOOL _ready, _unavailable;
    // Receive queue: the session handshake, staging and storage counters.
    BOOL _authenticated, _rejected;
    EchoFileReceiver *_receiver;
    NSString *_incomingID;
    NSInteger _incomingChange;
    NSUInteger _receivedEntries, _totalEntries;
    unsigned long long _receivedBytes, _totalBytes;
    NSTimeInterval _lastReceivedProgress;
}
@synthesize stopped = _stopped;
- (instancetype)initWithPasteboard:(NSPasteboard *)board cacheDirectory:(NSURL *)cache {
    if ((self = [super init])) {
        _board = board; _cache = [cache copy];
        _receive = dispatch_queue_create("Echo.files.receive", DISPATCH_QUEUE_SERIAL);
        _send = dispatch_queue_create("Echo.files.send", DISPATCH_QUEUE_SERIAL);
        _channel = [[EchoFileChannel alloc] initWithReceiveQueue:_receive];
    }
    return self;
}
- (void)say:(BOOL)incoming message:(NSString *)message duration:(NSTimeInterval)duration {
    if (!self.stopped && self.status) self.status(incoming, message, duration);
}
- (void)startWithHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)fingerprint
                token:(NSString *)token session:(NSString *)session {
    __weak EchoFileClipboard *weakSelf = self;
    NSArray<NSURL *> *protectedURLs = EchoPasteboardFileURLs(_board);
    dispatch_async(_send, ^{ EchoCleanFileCache(self->_cache, protectedURLs); });
    _channel.connected = ^{
        EchoFileClipboard *files = weakSelf;
        if (!files || files.stopped) return;
        if (![files->_channel sendJSON:@{@"op":@"files", @"token":token, @"session":session} error:nullptr])
            [files->_channel close];
    };
    _channel.received = ^(char type, NSData *data) { [weakSelf receiveType:type data:data]; };
    _channel.closed = ^{
        EchoFileClipboard *files = weakSelf;
        if (!files) return;
        [files resetIncoming];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (files.stopped) return;
            files->_ready = NO; files->_unavailable = YES;
            files->_local.cancelled = YES; files->_local.paste = nil;
            [files say:YES message:@"" duration:0];
            [files say:NO message:@"File sharing disconnected. Reconnect Echo to share files." duration:15];
        });
    };
    [_channel openHost:host port:port fingerprint:fingerprint];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        EchoFileClipboard *files = weakSelf;
        if (files && !files.stopped && !files->_ready && !files->_unavailable) [files->_channel close];
    });
}
- (void)localCopy:(NSArray<NSURL *> *)urls change:(NSInteger)change {
    if (_local && _local.change == change) return;
    if (self.stopped) return;
    dispatch_async(_receive, ^{
        if (self->_incomingID && !self->_rejected && change > self->_incomingChange)
            [self rejectIncoming:@"Kept the newer Mac clipboard. Copy the Windows selection again to share it."];
    });
    _local.cancelled = YES; _local.paste = nil;
    if (_local && !_unavailable) [self say:NO message:@"" duration:0];
    _local = nil;
    if (!urls.count) return;
    EchoLocalCopy *copy = [EchoLocalCopy new];
    copy.urls = urls; copy.change = change; _local = copy;
    if (!_unavailable) [self say:NO message:@"Preparing files for Windows…" duration:0];
    [self startLocalIfReady];
}
- (BOOL)deferPasteOfURLs:(NSArray<NSURL *> *)urls change:(NSInteger)change completion:(dispatch_block_t)paste {
    [self localCopy:urls change:change];
    if (_local.acknowledged) return NO;
    if (!_local || _unavailable || _local.failed || self.stopped) {
        [self say:NO message:@"Files are unavailable in Windows. Reconnect if needed, then copy the items again." duration:12];
    } else {
        _local.paste = paste;
    }
    return YES;
}
- (void)cancelPendingPaste { _local.paste = nil; }
- (void)startLocalIfReady {
    EchoLocalCopy *copy = _local;
    if (!_ready || !copy || copy.started || copy.cancelled || self.stopped) return;
    copy.started = YES;
    dispatch_async(_send, ^{ @autoreleasepool { [self sendSelection:copy]; } });
}
- (void)sendSelection:(EchoLocalCopy *)copy {
    EchoFileCancellation cancelled = ^BOOL { return copy.cancelled || self.stopped; };
    NSError *error = nil;
    EchoFileSelection *selection = [EchoFileSelection selectionWithURLs:copy.urls cancelled:cancelled error:&error];
    if (cancelled()) return;
    NSString *identifier = selection.identifier;
    if (identifier) dispatch_sync(dispatch_get_main_queue(), ^{ copy.identifier = identifier; });
    NSMutableDictionary *offer = [selection.offer mutableCopy];
    offer[@"op"] = @"offer";
    BOOL offered = selection && !cancelled() && [_channel sendJSON:offer error:&error];
    __block NSUInteger entries = 0;
    __block unsigned long long bytes = 0;
    __block NSTimeInterval lastProgress = 0;
    void (^progress)(void) = ^{
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (now - lastProgress < .35) return;
        lastProgress = now;
        NSString *message = progressText(NO, bytes, [offer[@"bytes"] unsignedLongLongValue], entries,
                                         [offer[@"entries"] unsignedIntegerValue]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_local == copy && !copy.cancelled && !copy.acknowledged) [self say:NO message:message duration:0];
        });
    };
    BOOL sent = offered && [selection sendWithEntry:^BOOL(NSDictionary *entry, NSError **out) {
        NSMutableDictionary *message = [entry mutableCopy]; message[@"op"] = @"entry";
        if (![self->_channel sendJSON:message error:out]) return NO;
        ++entries; progress(); return YES;
    } fileData:^BOOL(NSData *chunk, NSError **out) {
        if (![self->_channel sendData:chunk error:out]) return NO;
        bytes += chunk.length; progress(); return YES;
    } fileEnd:^BOOL(NSString *digest, NSError **out) {
        return [self->_channel sendJSON:@{@"op":@"file_end", @"sha256":digest} error:out];
    } cancelled:cancelled error:&error];
    if (sent && !cancelled()) {
        copy.completionIssued = YES;
        sent = [_channel sendJSON:@{@"op":@"complete", @"id":identifier} error:&error];
        if (sent) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_local == copy && !copy.cancelled && !copy.acknowledged)
                    [self say:NO message:@"Waiting for Windows to confirm the files…" duration:0];
            });
            __weak EchoFileClipboard *weakSelf = self;
            __weak EchoLocalCopy *weakCopy = copy;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                EchoFileClipboard *files = weakSelf;
                EchoLocalCopy *pending = weakCopy;
                if (files && pending && files->_local == pending && !pending.acknowledged && !pending.cancelled && !pending.failed) {
                    pending.failed = YES; pending.paste = nil;
                    [files say:NO message:@"Windows did not confirm the files. Copy the selection again." duration:15];
                }
            });
            return;
        }
    }
    if (offered && !self.stopped)
        [_channel sendJSON:@{@"op":@"abort", @"id":identifier, @"message":@"The source selection was cancelled."} error:nullptr];
    NSString *why = error.localizedDescription ?: @"The selected items could not be read.";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_local == copy && !copy.cancelled) {
            copy.failed = YES; copy.paste = nil;
            [self say:NO message:why duration:15];
        }
    });
}
- (void)handleReceipt:(NSDictionary *)message {
    NSString *identifier = canonicalID(message[@"id"]);
    id accepted = message[@"ok"];
    if (!identifier || ![accepted isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)accepted) != CFBooleanGetTypeID()) { [_channel close]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        EchoLocalCopy *copy = self->_local;
        if (self.stopped || !copy || ![identifier isEqual:copy.identifier] || copy.cancelled || copy.failed || copy.acknowledged) return;
        if (![accepted boolValue]) {
            copy.cancelled = YES; copy.failed = YES; copy.paste = nil;
            [self say:NO message:@"Windows could not put these files on its clipboard. Check Echo and Pulse, then copy again." duration:15];
            return;
        }
        if (!copy.completionIssued) return;
        copy.acknowledged = YES;
        dispatch_block_t paste = copy.paste;
        copy.paste = nil;
        if (self->_board.changeCount != copy.change) return;
        [self say:NO message:@"Ready to paste in Windows." duration:12];
        if (paste) paste();
    });
}
- (void)resetIncoming {
    [_receiver cancel]; _receiver = nil;
    _incomingID = nil; _rejected = NO;
}
- (void)rejectIncoming:(NSString *)display {
    if (_rejected) return;
    _rejected = YES;
    [_receiver cancel]; _receiver = nil;
    [_channel sendJSON:@{@"op":@"receipt", @"id":_incomingID, @"ok":@NO,
                         @"message":@"The destination clipboard could not accept this selection."} error:nullptr];
    dispatch_async(dispatch_get_main_queue(), ^{ [self say:YES message:display duration:15]; });
}
- (void)incomingProgress {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - _lastReceivedProgress < .35) return;
    _lastReceivedProgress = now;
    NSString *message = progressText(YES, _receivedBytes, _totalBytes, _receivedEntries, _totalEntries);
    dispatch_async(dispatch_get_main_queue(), ^{ [self say:YES message:message duration:0]; });
}
- (void)beginIncoming:(NSDictionary *)offer {
    NSString *identifier = canonicalID(offer[@"id"]);
    if (!identifier || (_incomingID && !_rejected)) { [_channel close]; return; }
    [self resetIncoming];
    _incomingID = identifier;
    dispatch_sync(dispatch_get_main_queue(), ^{ self->_incomingChange = self->_board.changeCount; });
    NSError *error = nil;
    _receiver = [EchoFileReceiver receiverWithOffer:offer cacheDirectory:_cache error:&error];
    if (!_receiver) { [self rejectIncoming:error.localizedDescription ?: @"The Windows file selection is invalid."]; return; }
    _receivedEntries = 0; _receivedBytes = 0; _lastReceivedProgress = 0;
    _totalBytes = [offer[@"bytes"] unsignedLongLongValue]; _totalEntries = [offer[@"entries"] unsignedIntegerValue];
    [self incomingProgress];
}
- (void)finishIncoming:(NSString *)identifier {
    __block BOOL current = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{ current = !self.stopped && self->_board.changeCount == self->_incomingChange; });
    if (!current) {
        [self rejectIncoming:@"Kept the newer Mac clipboard. Copy the Windows selection again to share it."];
        [self resetIncoming]; return;
    }
    NSError *error = nil;
    NSArray<NSURL *> *urls = [_receiver completeWithIdentifier:identifier error:&error];
    if (!urls.count) {
        [self rejectIncoming:error.localizedDescription ?: @"Echo could not verify the received files."];
    } else {
        __block BOOL published = NO;
        __block BOOL superseded = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            if (self.stopped) return;
            superseded = self->_board.changeCount != self->_incomingChange;
            if (superseded) return;
            [self->_board clearContents];
            published = [self->_board writeObjects:urls];
            if (self.published) self.published(self->_board.changeCount);
            [self cancelPendingPaste];
            if (published) [self say:YES message:@"Ready to paste in Finder." duration:15];
        });
        if (published) [_channel sendJSON:@{@"op":@"receipt", @"id":identifier, @"ok":@YES} error:nullptr];
        else [self rejectIncoming:superseded ? @"Kept the newer Mac clipboard. Copy the Windows selection again to share it."
                                             : @"Echo could not put the files on the Mac clipboard."];
    }
    // The receiver keeps a lease until the native URLs have been published.
    [self resetIncoming];
}
- (void)receiveType:(char)type data:(NSData *)data {
    if (self.stopped) return;
    NSDictionary *message = type == 'J' ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr] : nil;
    if (type == 'J' && ![message isKindOfClass:NSDictionary.class]) { [_channel close]; return; }
    id op = message[@"op"];
    if (!_authenticated) {
        if (![op isEqual:@"files_ready"] || ![message[@"version"] isEqual:@1]) { [_channel close]; return; }
        _authenticated = YES;
        dispatch_async(dispatch_get_main_queue(), ^{ if (!self.stopped) { self->_ready = YES; [self startLocalIfReady]; } });
        return;
    }
    if ([op isEqual:@"receipt"]) { [self handleReceipt:message]; return; }
    if ([op isEqual:@"offer"]) { [self beginIncoming:message]; return; }
    if ([op isEqual:@"abort"]) {
        if (_incomingID && [canonicalID(message[@"id"]) isEqual:_incomingID]) {
            if (!_rejected) dispatch_async(dispatch_get_main_queue(), ^{
                [self say:YES message:@"Windows cancelled this file selection." duration:8];
            });
            [self resetIncoming];
        }
        return;
    }
    if (!_incomingID) { [_channel close]; return; }
    if ([op isEqual:@"complete"]) {
        if (![canonicalID(message[@"id"]) isEqual:_incomingID]) { [_channel close]; return; }
        if (_rejected) [self resetIncoming]; else [self finishIncoming:_incomingID];
        return;
    }
    if (_rejected) return; // Discard any pieces already in flight until complete or abort.
    NSError *error = nil;
    BOOL ok = NO;
    if (type == 'F') { ok = [_receiver appendData:data error:&error]; _receivedBytes += data.length; }
    else if ([op isEqual:@"entry"]) { ok = [_receiver acceptEntry:message error:&error]; ++_receivedEntries; }
    else if ([op isEqual:@"file_end"] && [message[@"sha256"] isKindOfClass:NSString.class])
        ok = [_receiver endFileWithSHA256:message[@"sha256"] error:&error];
    if (!ok) [self rejectIncoming:error.localizedDescription ?: @"Echo received an invalid file transfer."];
    else [self incomingProgress];
}
- (void)stop {
    self.stopped = YES; _local.cancelled = YES; _local.paste = nil;
    [_channel close];
    dispatch_async(_receive, ^{ [self resetIncoming]; });
}
@end
