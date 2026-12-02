#import "ClipboardFiles.h"
#include <cstdio>
#include <cstdlib>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {
NSString *const identifier = @"41535554-4A47-40C5-91AC-000000000001";
NSString *const emptyDigest = @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
NSString *const abcDigest = @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

void check(bool condition, NSString *label, NSUInteger line) {
    if (condition) return;
    fprintf(stderr, "FAIL %s (line %lu)\n", label.UTF8String, (unsigned long)line);
    exit(1);
}
#define CHECK(condition, label) check((condition), (label), __LINE__)

NSURL *child(NSURL *parent, NSString *name) {
    return [parent URLByAppendingPathComponent:name];
}
NSURL *folder(NSURL *parent, NSString *name) {
    NSURL *url = child(parent, name);
    NSError *error = nil;
    CHECK([NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:NO
          attributes:@{NSFilePosixPermissions:@0700} error:&error], error.localizedDescription);
    return url;
}
void writeFile(NSURL *url, NSData *data) {
    NSError *error = nil;
    CHECK([data writeToURL:url options:0 error:&error], error.localizedDescription);
}
NSArray<NSString *> *names(NSURL *url) {
    NSError *error = nil;
    NSArray *found = [NSFileManager.defaultManager contentsOfDirectoryAtPath:url.path error:&error];
    CHECK(found != nil, error.localizedDescription);
    return found;
}
BOOL exists(NSURL *url) { return [NSFileManager.defaultManager fileExistsAtPath:url.path]; }
void setAge(NSURL *url, NSTimeInterval seconds) {
    NSDate *date = [NSDate dateWithTimeIntervalSinceNow:-seconds];
    NSError *error = nil;
    CHECK([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:date}
                                         ofItemAtPath:url.path error:&error],error.localizedDescription);
}
NSMutableData *sample(NSUInteger size) {
    NSMutableData *data = [NSMutableData dataWithLength:size];
    auto *p = static_cast<uint8_t *>(data.mutableBytes);
    for (NSUInteger i=0; i<size; ++i) p[i] = static_cast<uint8_t>((i*67) ^ (i>>8));
    return data;
}
NSDictionary *offer(NSArray *roots, NSNumber *entries, NSNumber *bytes) {
    return @{@"id":identifier, @"roots":roots, @"entries":entries, @"bytes":bytes};
}
NSDictionary *dir(NSString *name) { return @{@"kind":@"dir", @"path":name}; }
NSDictionary *file(NSString *name, NSNumber *bytes) {
    return @{@"kind":@"file", @"path":name, @"size":bytes};
}
EchoFileReceiver *fresh(NSURL *cache, NSArray *roots, NSNumber *entries, NSNumber *bytes) {
    NSError *error = nil;
    EchoFileReceiver *r = [EchoFileReceiver receiverWithOffer:offer(roots,entries,bytes) cacheDirectory:cache error:&error];
    CHECK(r != nil, error.localizedDescription);
    return r;
}
BOOL send(EchoFileSelection *selection, EchoFileReceiver *receiver, EchoFileCancellation stopped,
          NSUInteger *chunks, NSError **error) {
    return [selection sendWithEntry:^BOOL(NSDictionary *entry, NSError **out) {
        return [receiver acceptEntry:entry error:out];
    } fileData:^BOOL(NSData *chunk, NSError **out) {
        if (chunks) ++*chunks;
        CHECK(chunk.length>0 && chunk.length<=65536, @"file chunks must be bounded");
        return [receiver appendData:chunk error:out];
    } fileEnd:^BOOL(NSString *end, NSError **out) {
        return [receiver endFileWithSHA256:end error:out];
    } cancelled:stopped error:error];
}

void roundTrip(NSURL *fixtures) {
    NSURL *source = folder(fixtures,@"source");
    NSURL *tree = folder(source,@"Project");
    NSURL *nested = folder(tree,@"nested");
    folder(nested,@"Empty folder");
    NSString *accent = @"caf\u00e9.txt";
    NSData *abc = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *large = sample(131097);
    writeFile(child(nested,accent), abc);
    writeFile(child(tree,@"large.bin"), large);
    NSURL *empty = child(source,@"empty.bin");
    writeFile(empty,[NSData data]);
    NSError *error = nil;
    NSArray *selectionURLs = @[tree, empty];
    EchoFileSelection *selection = [EchoFileSelection selectionWithURLs:selectionURLs error:&error];
    CHECK(selection != nil, error.localizedDescription);
    CHECK([selection.offer[@"entries"] isEqual:@6] && [selection.offer[@"bytes"] isEqual:@(large.length + abc.length)],
          @"manifest totals include empty folders and zero-byte files");
    CHECK([selection.identifier isEqual:selection.identifier.lowercaseString], @"wire UUID is canonical lowercase");

    NSURL *cache = folder(fixtures,@"round-trip-cache");
    NSURL *sentinel = child(cache,@"keep-me.txt");
    writeFile(sentinel, abc);
    NSArray<NSURL *> *roots = nil;
    @autoreleasepool {
        EchoFileReceiver *receiver = [EchoFileReceiver receiverWithOffer:selection.offer cacheDirectory:cache error:&error];
        CHECK(receiver != nil, error.localizedDescription);
        EchoCleanFileCache(cache,@[]);
        CHECK(names(cache).count==2, @"cleanup keeps active staging");
        NSUInteger chunks = 0;
        CHECK(send(selection, receiver, nil, &chunks, &error), error.localizedDescription);
        CHECK(chunks==4, @"large payload spans multiple 64 KiB chunks");
        roots = [receiver completeWithIdentifier:selection.identifier error:&error];
        CHECK(roots.count==2, error.localizedDescription);
        CHECK([roots[0].lastPathComponent isEqual:@"Project"] && [roots[1].lastPathComponent isEqual:@"empty.bin"],
              @"return original root order for Finder");
        setAge(roots[0].URLByDeletingLastPathComponent,8*24*3600);
        EchoCleanFileCache(cache,@[]);
        CHECK(exists(roots[0]), @"protect completed files until the clipboard owns their URLs");
        [receiver cancel];
    }
    CHECK([[NSData dataWithContentsOfURL:child(roots[0],@"large.bin")] isEqual:large], @"binary content round trip");
    CHECK([[NSData dataWithContentsOfURL:child(child(roots[0],@"nested"),accent)] isEqual:abc], @"Unicode name and contents");
    CHECK(names(child(child(roots[0],@"nested"),@"Empty folder")).count==0, @"preserve empty folder");
    CHECK([[NSData dataWithContentsOfURL:roots[1]] isEqual:NSData.data], @"preserve empty file");
    EchoCleanFileCache(cache,@[child(roots[0],@"large.bin")]);
    CHECK(exists(roots[1]), @"a protected clipboard URL also preserves its sibling roots");
    setAge(roots[0].URLByDeletingLastPathComponent,0);
    EchoCleanFileCache(cache,@[]);
    CHECK(exists(roots[0]), @"recent completed files survive a clipboard change while Finder pastes");
    setAge(roots[0].URLByDeletingLastPathComponent,8*24*3600);
    EchoCleanFileCache(cache,@[sentinel]);
    CHECK(!exists(roots[0]) && exists(sentinel), @"cleanup removes only unprotected transfer directories");
}

void rejectOffer(NSURL *cache, NSDictionary *bad) {
    NSError *error = nil;
    CHECK(![EchoFileReceiver receiverWithOffer:bad cacheDirectory:cache error:&error] && error!=nil,
          @"reject malformed offer");
}
void invalidOffers(NSURL *fixtures) {
    NSURL *cache = folder(fixtures,@"invalid-offers");
    NSMutableDictionary *badID = [offer(@[@"a"],@1,@0) mutableCopy];
    badID[@"id"] = @"invalid";
    rejectOffer(cache,badID);
    for (NSArray *roots in @[@[], @[@"a",@"A"], @[@"\u00e9",@"e\u0301"], @[@"a/b"], @[@".."], @[@"CON"], @[@"com\u00b9.txt"]]) {
        rejectOffer(cache,offer(roots,@2,@0));
    }
    for (NSNumber *entries in @[@0,@-1,@100001,@YES,@1.0]) rejectOffer(cache,offer(@[@"a"],entries,@0));
    for (NSNumber *bytes in @[@-1,@YES,@0.5,@9007199254740992ULL])
        rejectOffer(cache,offer(@[@"a"],@1,bytes));
    struct statfs volume{};
    CHECK(statfs(cache.fileSystemRepresentation,&volume)==0,@"read fixture volume capacity");
    if ((__uint128_t)volume.f_bavail*volume.f_bsize<9007199254740991ULL)
        rejectOffer(cache,offer(@[@"a"],@1,@9007199254740991ULL));
    NSString *longName = [@"a" stringByPaddingToLength:256 withString:@"a" startingAtIndex:0];
    rejectOffer(cache,offer(@[longName],@1,@0));
    CHECK(names(cache).count==0, @"invalid offers leave no staging");
}

void invalidEntries(NSURL *fixtures) {
    NSURL *cache = folder(fixtures,@"invalid-entries");
    NSURL *outside = child(fixtures,@"escaped.txt");
    for (NSString *path in @[@"root/../escaped.txt",@"/root/x",@"root//x",@"root/./x",@"root/x\\y",
                             @"root/C:foo",@"root/x.",@"root/x ",@"root/NUL.txt",@"root/LPT3",
                             @"root/aux .txt",@"root/other/item",@"ROOT/alias",@"new",@"root/x\u0001y"]) {
        NSError *error = nil;
        EchoFileReceiver *r = fresh(cache,@[@"root"],@2,@0);
        CHECK([r acceptEntry:dir(@"root") error:&error],error.localizedDescription);
        CHECK(![r acceptEntry:file(path,@0) error:&error] && error,@"reject unsupported or undeclared path");
        CHECK(names(cache).count==0 && !exists(outside),@"no partial or escaped files");
    }
    for (NSDictionary *bad in @[@{@"kind":@"dir",@"path":@"root",@"size":@0},
                                 @{@"kind":@"symlink",@"path":@"root"},
                                 @{@"kind":@"file",@"path":@"root"},
                                 file(@"root",@-1),file(@"root",@YES),file(@"root",@4),
                                 @{@"kind":@"file",@"path":@"root",@"size":@0,@"id":@"other"}]) {
        EchoFileReceiver *r = fresh(cache,@[@"root"],@1,@3);
        NSError *error = nil;
        CHECK(![r acceptEntry:bad error:&error] && error,@"reject wrong transfer, size or entry kind");
    }
    NSError *error = nil;
    EchoFileReceiver *r = fresh(cache,@[@"root"],@3,@0);
    CHECK([r acceptEntry:dir(@"root") error:&error] && [r acceptEntry:dir(@"root/Caf\u00e9") error:&error],error.localizedDescription);
    CHECK(![r acceptEntry:file(@"root/cafe\u0301",@0) error:&error],@"reject Unicode and case collisions");
    r = fresh(cache,@[@"root"],@2,@0);
    CHECK([r acceptEntry:file(@"root",@0) error:&error] && [r endFileWithSHA256:emptyDigest error:&error],error.localizedDescription);
    CHECK(![r acceptEntry:file(@"root/x",@0) error:&error],@"a file cannot parent another entry");
    r = fresh(cache,@[@"root"],@3,@0);
    CHECK([r acceptEntry:dir(@"root") error:&error] && [r acceptEntry:dir(@"root/Sub") error:&error],error.localizedDescription);
    CHECK(![r acceptEntry:file(@"root/sub/x",@0) error:&error],@"exact parent spelling is required");
    r = fresh(cache,@[@"root"],@1,@0);
    CHECK(![r completeWithIdentifier:identifier error:&error],@"offered entry missing");
    r = fresh(cache,@[@"root",@"missing"],@2,@0);
    CHECK([r acceptEntry:dir(@"root") error:&error] && [r acceptEntry:dir(@"root/sub") error:&error],error.localizedDescription);
    CHECK(![r completeWithIdentifier:identifier error:&error],@"every advertised root must appear");
    CHECK(names(cache).count==0,@"rejected manifests leave no staging");
}

void invalidData(NSURL *fixtures) {
    NSURL *cache = folder(fixtures,@"invalid-data");
    NSError *error = nil;
    NSData *abc = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
    for (NSData *data in @[NSData.data, sample(4), sample(65537)]) {
        EchoFileReceiver *r = fresh(cache,@[@"a"],@1,@3);
        CHECK([r acceptEntry:file(@"a",@3) error:&error],error.localizedDescription);
        CHECK(![r appendData:data error:&error],@"reject an empty, excessive or oversized chunk");
    }
    EchoFileReceiver *r = fresh(cache,@[@"a"],@1,@3);
    CHECK(![r appendData:abc error:&error],@"reject data outside a file");
    r = fresh(cache,@[@"a"],@1,@3);
    CHECK([r acceptEntry:file(@"a",@3) error:&error],error.localizedDescription);
    CHECK(![r endFileWithSHA256:abcDigest error:&error],@"reject truncated file");
    r = fresh(cache,@[@"a"],@1,@3);
    CHECK([r acceptEntry:file(@"a",@3) error:&error] && [r appendData:abc error:&error],error.localizedDescription);
    CHECK(![r endFileWithSHA256:emptyDigest error:&error],@"reject digest mismatch");
    r = fresh(cache,@[@"a"],@1,@3);
    CHECK([r acceptEntry:file(@"a",@3) error:&error] && [r appendData:abc error:&error] &&
          [r endFileWithSHA256:abcDigest.uppercaseString error:&error],error.localizedDescription);
    CHECK(![r completeWithIdentifier:NSUUID.UUID.UUIDString error:&error],@"reject wrong completion ID");
    r = fresh(cache,@[@"a"],@1,@3);
    CHECK([r acceptEntry:file(@"a",@0) error:&error] && [r endFileWithSHA256:emptyDigest error:&error],error.localizedDescription);
    CHECK(![r completeWithIdentifier:identifier error:&error],@"require advertised aggregate size");
    r = fresh(cache,@[@"a"],@1,@0);
    CHECK([r acceptEntry:file(@"a",@0) error:&error],error.localizedDescription);
    CHECK(![r completeWithIdentifier:identifier error:&error],@"even an empty file must close with a digest");
    CHECK(names(cache).count==0,@"rejected data leaves no staging");
}

void sourceChanges(NSURL *fixtures) {
    NSURL *source = folder(fixtures,@"changing-source");
    NSURL *cache = folder(fixtures,@"changing-cache");
    NSURL *regular = child(source,@"regular.bin");
    writeFile(regular,sample(196608));
    NSURL *alias = child(source,@"alias");
    NSError *error = nil;
    CHECK(symlink(regular.fileSystemRepresentation,alias.fileSystemRepresentation)==0,@"create a fixture link");
    CHECK(![EchoFileSelection selectionWithURLs:@[alias] error:&error],@"reject selected symbolic link");
    CHECK(![EchoFileSelection selectionWithURLs:@[source] error:&error],@"reject a symbolic link inside a selection");
    CHECK(unlink(alias.fileSystemRepresentation)==0,@"remove fixture symbolic link");
    CHECK(link(regular.fileSystemRepresentation,alias.fileSystemRepresentation)==0,@"create a hard-link fixture");
    CHECK(![EchoFileSelection selectionWithURLs:@[regular] error:&error],@"reject selected hard-linked files");
    CHECK(unlink(alias.fileSystemRepresentation)==0,@"remove fixture hard link");
    CHECK(mkfifo(alias.fileSystemRepresentation,0600)==0,@"create a named pipe fixture");
    CHECK(![EchoFileSelection selectionWithURLs:@[alias] error:&error],@"reject FIFO without opening it");
    CHECK(unlink(alias.fileSystemRepresentation)==0,@"remove fixture pipe");
    NSArray *duplicates = @[regular,regular];
    CHECK(![EchoFileSelection selectionWithURLs:duplicates error:&error],@"reject duplicate local roots");
    NSURL *other = folder(fixtures,@"other");
    NSURL *childInOther = child(other,@"data");
    writeFile(childInOther,NSData.data);
    CHECK(symlink(other.fileSystemRepresentation,alias.fileSystemRepresentation)==0,@"create a symlinked parent fixture");
    CHECK(![EchoFileSelection selectionWithURLs:@[child(alias,@"data")] error:&error],@"never follow symlinked local parents");
    CHECK(unlink(alias.fileSystemRepresentation)==0,@"remove fixture parent link");
    for (NSUInteger i=0; i<25; ++i) writeFile(child(source,[@(i) stringValue]),NSData.data);
    __block NSUInteger enumerationChecks = 0;
    CHECK(![EchoFileSelection selectionWithURLs:@[source] cancelled:^BOOL {return ++enumerationChecks==6;}
                                           error:&error] && enumerationChecks==6,@"cancel metadata enumeration");

    EchoFileSelection *s = [EchoFileSelection selectionWithURLs:@[regular] error:&error];
    CHECK(s!=nil,error.localizedDescription);
    EchoFileReceiver *r = [EchoFileReceiver receiverWithOffer:s.offer cacheDirectory:cache error:&error];
    NSUInteger chunks = 0;
    NSUInteger *progress = &chunks;
    CHECK(!send(s,r,^BOOL{return *progress>=1;},&chunks,&error) && chunks==1,@"stop immediately after a cancelled data chunk");
    [r cancel];
    r = [EchoFileReceiver receiverWithOffer:s.offer cacheDirectory:cache error:&error];
    __block NSUInteger queued = 0;
    error = nil;
    BOOL written = [s sendWithEntry:^BOOL(NSDictionary *entry,NSError **out) {
        return [r acceptEntry:entry error:out];
    } fileData:^BOOL(NSData *,NSError **out) {
        *out = [NSError errorWithDomain:@"TestSink" code:7 userInfo:nil];
        ++queued; return NO;
    } fileEnd:^BOOL(NSString *,NSError **) {
        CHECK(false,@"file_end must not follow a failed write"); return NO;
    } cancelled:nil error:&error];
    CHECK(!written && queued==1 && [error.domain isEqual:@"TestSink"] && error.code==7,
          @"failed synchronous sink stops after one buffer and preserves its error");
    [r cancel];
    r = [EchoFileReceiver receiverWithOffer:s.offer cacheDirectory:cache error:&error];
    NSData *changed = sample(17);
    writeFile(regular,changed);
    CHECK(!send(s,r,nil,nullptr,&error),@"reject a file modified after manifest preparation");
    [r cancel];

    NSURL *sub = folder(source,@"sub");
    NSURL *inside = child(sub,@"data");
    writeFile(inside,changed);
    s = [EchoFileSelection selectionWithURLs:@[inside] error:&error];
    CHECK(s!=nil,error.localizedDescription);
    NSURL *moved = child(source,@"moved");
    CHECK(rename(sub.fileSystemRepresentation,moved.fileSystemRepresentation)==0,@"rename selected parent");
    CHECK(symlink(other.fileSystemRepresentation,sub.fileSystemRepresentation)==0,@"replace selected parent with a link");
    r = [EchoFileReceiver receiverWithOffer:s.offer cacheDirectory:cache error:&error];
    CHECK(!send(s,r,nil,nullptr,&error),@"reject a parent swapped after selection");
    [r cancel];
    CHECK(names(cache).count==0,@"explicit cancellation removes partial files");
}

void cacheIsolation(NSURL *fixtures) {
    NSURL *outside = folder(fixtures,@"outside");
    NSURL *cache = folder(fixtures,@"isolated-cache");
    NSURL *fakeTransfer = child(cache,[@"transfer-" stringByAppendingString:NSUUID.UUID.UUIDString]);
    NSURL *sentinel = child(outside,@"sentinel");
    writeFile(sentinel,NSData.data);
    CHECK(symlink(outside.fileSystemRepresentation,fakeTransfer.fileSystemRepresentation)==0,@"create an unrelated cache link");
    EchoCleanFileCache(cache,@[]);
    CHECK(exists(sentinel) && exists(fakeTransfer),@"cleanup must skip cache symlinks");
    NSURL *untrustedCache = child(fixtures,@"cache-link");
    CHECK(symlink(cache.fileSystemRepresentation,untrustedCache.fileSystemRepresentation)==0,@"create a cache symlink fixture");
    NSError *error = nil;
    CHECK(![EchoFileReceiver receiverWithOffer:offer(@[@"a"],@1,@0) cacheDirectory:untrustedCache error:&error],
          @"cache directory must not follow a link");
    CHECK(chmod(cache.fileSystemRepresentation,0755)==0,@"make fixture cache readable by others");
    CHECK(![EchoFileReceiver receiverWithOffer:offer(@[@"a"],@1,@0) cacheDirectory:cache error:&error],
          @"require a private staging cache");
    CHECK(chmod(cache.fileSystemRepresentation,0700)==0,@"restore private fixture cache");
    EchoFileReceiver *r = fresh(cache,@[@"root"],@2,@0);
    CHECK([r acceptEntry:dir(@"root") error:&error],error.localizedDescription);
    NSString *stage = nil;
    for (NSString *item in names(cache)) if ([item hasPrefix:@".receiving-"]) stage=item;
    CHECK(stage!=nil,@"staging exists while receiving");
    NSURL *root = child(child(cache,stage),@"root");
    CHECK(rmdir(root.fileSystemRepresentation)==0 &&
          symlink(outside.fileSystemRepresentation,root.fileSystemRepresentation)==0,@"swap fixture destination with a link");
    CHECK(![r acceptEntry:file(@"root/item",@0) error:&error],@"refuse swapped destination directory");
    CHECK(!exists(child(outside,@"item")) && exists(sentinel),@"keep out-of-tree fixture untouched");
}
} // namespace

int main(int argc, char **argv) {
    if (argc!=2) return 1;
    @autoreleasepool {
        NSURL *fixtures = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]] isDirectory:YES];
        roundTrip(fixtures);
        invalidOffers(fixtures);
        invalidEntries(fixtures);
        invalidData(fixtures);
        sourceChanges(fixtures);
        cacheIsolation(fixtures);
    }
    puts("PASS  Multiple files, nested and empty folders, 64 KiB chunks and SHA-256");
    puts("PASS  Manifest validation, cancellations, source changes and private cache isolation");
    return 0;
}
