#import "FileClipboard.h"

// The peer coordinates with this process through temporary marker files. A unique
// pasteboard exercises native file URLs without reading or changing the user's clipboard.
static void require(BOOL value, const char *message) {
    if (!value) { fprintf(stderr, "%s\n", message); exit(1); }
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        require(argc == 4 || argc == 5, "Expected a temporary directory, port and certificate fingerprint.");
        NSURL *root = [NSURL fileURLWithFileSystemRepresentation:argv[1] isDirectory:YES relativeToURL:nil];
        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        NSArray<NSURL *> *source = @[[root URLByAppendingPathComponent:@"FromMac" isDirectory:YES],
                                     [root URLByAppendingPathComponent:@"empty.txt"]];
        EchoFileClipboard *files = [[EchoFileClipboard alloc] initWithPasteboard:board
                                                               cacheDirectory:[root URLByAppendingPathComponent:@"cache" isDirectory:YES]];
        __weak EchoFileClipboard *weakFiles = files;
        void (^connect)(void) = ^{
            [weakFiles startWithHost:@"127.0.0.1" port:(NSUInteger)atoi(argv[2])
                        fingerprint:[NSString stringWithUTF8String:argv[3]] token:@"fixture" session:@"1234567890abcdef1234567890abcdef"];
        };
        if (argc == 5) {
            __block BOOL disconnected = NO;
            files.status = ^(BOOL incoming, NSString *status, NSTimeInterval duration) {
                if ([status hasPrefix:@"File sharing disconnected"]) disconnected = YES;
            };
            connect();
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
            while (!disconnected && deadline.timeIntervalSinceNow > 0)
                [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.02]];
            require(disconnected, "The unpinned server was accepted.");
            [files stop]; [board releaseGlobally]; return 0;
        }
        __block NSUInteger pastes = 0, publications = 0, sends = 0;
        __block BOOL replace = NO, replaced = NO, refusedStale = NO;
        void (^mark)(NSString *) = ^(NSString *name) {
            require([[NSData data] writeToURL:[root URLByAppendingPathComponent:name] atomically:YES], "Could not mark progress.");
        };
        void (^copyFiles)(BOOL) = ^(BOOL abandon) {
            [board clearContents];
            require([board writeObjects:source], "Could not publish test source URLs.");
            NSArray *urls = EchoPasteboardFileURLs(board);
            require(urls.count == 2, "Native file URL enumeration lost a root.");
            require([weakFiles deferPasteOfURLs:urls change:board.changeCount completion:^{ ++pastes; mark(@"paste-sent"); }],
                    "The first Command-V should wait for Windows.");
            if (abandon) [weakFiles cancelPendingPaste];
        };
        files.published = ^(NSInteger change) {
            ++publications;
            NSArray<NSURL *> *urls = EchoPasteboardFileURLs(board);
            require(change == board.changeCount && urls.count == 2, "The complete Windows selection was not published.");
            NSURL *folder = nil, *empty = nil;
            for (NSURL *url in urls) {
                if ([url.lastPathComponent isEqual:@"Remote"]) folder = url;
                if ([url.lastPathComponent isEqual:@"Blank.txt"]) empty = url;
            }
            NSData *actual = [NSData dataWithContentsOfURL:[folder URLByAppendingPathComponent:@"Nested/message.txt"]];
            require([actual isEqual:[@"from Windows" dataUsingEncoding:NSUTF8StringEncoding]], "Received file contents differ.");
            require([[NSData dataWithContentsOfURL:empty] isEqual:[NSData data]], "Received empty file differs.");
            require([NSFileManager.defaultManager fileExistsAtPath:[folder URLByAppendingPathComponent:@"Empty"].path],
                    "The empty Windows folder was lost.");
            replace = YES;
        };
        files.status = ^(BOOL incoming, NSString *status, NSTimeInterval duration) {
            if (!incoming && [status isEqual:@"Ready to paste in Windows."]) ++sends;
            if (incoming && replace && !replaced && [status hasPrefix:@"Receiving from Windows"]) {
                replaced = YES; [board clearContents];
                require([board setString:@"newer local text" forType:NSPasteboardTypeString], "Test clipboard replacement failed.");
                [weakFiles localCopy:@[] change:board.changeCount];
                mark(@"local-copy-changed");
            }
            if (incoming && [status hasPrefix:@"Kept the newer Mac clipboard"]) {
                require([[board stringForType:NSPasteboardTypeString] isEqual:@"newer local text"], "A stale transfer overwrote the clipboard.");
                refusedStale = YES;
                copyFiles(YES);
            }
        };
        connect();
        copyFiles(NO);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:25];
        while (sends < 2 && deadline.timeIntervalSinceNow > 0) {
            @autoreleasepool { [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.02]]; }
        }
        require(sends == 2 && pastes == 1 && publications == 1 && refusedStale,
                "The transfer, deferred-paste or stale-clipboard checks did not complete.");
        require(![files deferPasteOfURLs:EchoPasteboardFileURLs(board) change:board.changeCount completion:^{}],
                "An acknowledged clipboard should paste immediately.");
        [files stop]; files.published = nil; files.status = nil;
        [board releaseGlobally];
        return 0;
    }
}
