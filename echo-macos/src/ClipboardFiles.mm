#import "ClipboardFiles.h"
#import <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <fcntl.h>
#include <removefile.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cmath>
#include <cstring>
#include <ctime>

namespace {
constexpr uint64_t maxEntries=100000;
constexpr uint64_t maxBytes=(1ULL<<53)-1;
constexpr size_t chunkBytes=65536;
constexpr time_t cacheRetention=7*24*60*60;
constexpr int dirFlags=O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC;

class FileDescriptor {
public:
    int fd=-1;
    explicit FileDescriptor(int value=-1):fd(value) {}
    FileDescriptor(const FileDescriptor&)=delete;
    FileDescriptor& operator=(const FileDescriptor&)=delete;
    ~FileDescriptor() { reset(); }
    void reset(int value=-1) { if(fd>=0) close(fd); fd=value; }
    int release() { int value=fd; fd=-1; return value; }
};

// Entry and chunk loops drain their own autorelease pools. Retain a failure
// until we are back in the calling pool before assigning the Cocoa out parameter.
struct PendingError {
    NSError * __autoreleasing *output;
    NSError * __strong stored=nil;
    explicit PendingError(NSError **destination):output(destination) {}
    ~PendingError() { if(output && stored) *output=stored; }
};
template<typename ErrorSlot>
bool fail(ErrorSlot error, NSString *message) {
    if(error) *error=[NSError errorWithDomain:@"EchoClipboardFiles" code:1
                                     userInfo:@{NSLocalizedDescriptionKey:message}];
    return false;
}
template<typename ErrorSlot>
bool systemError(ErrorSlot error, NSString *operation, int code) {
    return fail(error,[NSString stringWithFormat:@"%@ (%s).",operation,strerror(code)]);
}
bool wholeNumber(id number,uint64_t limit,uint64_t &value) {
    if(![number isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)number)==CFBooleanGetTypeID() ||
       CFNumberIsFloatType((__bridge CFNumberRef)number)) return false;
    double d=[number doubleValue];
    if(!std::isfinite(d) || d<0 || d>limit || std::floor(d)!=d) return false;
    value=[number unsignedLongLongValue];
    return value<=limit && [number compare:@(value)]==NSOrderedSame;
}
bool isUUID(id text) {
    if(![text isKindOfClass:NSString.class] || [text length]!=36) return false;
    NSUUID *uuid=[[NSUUID alloc] initWithUUIDString:text];
    return uuid && [text caseInsensitiveCompare:uuid.UUIDString]==NSOrderedSame;
}
NSString *collisionKey(NSString *name) {
    static NSLocale *locale;
    static dispatch_once_t once;
    dispatch_once(&once,^{locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];});
    return [[name stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:locale] precomposedStringWithCanonicalMapping];
}
NSString *safeName(id raw) {
    if(![raw isKindOfClass:NSString.class] || [raw length]>255) return nil;
    NSString *name=[raw precomposedStringWithCanonicalMapping];
    if(!name.length || name.length>255 || [name hasSuffix:@"."] || [name hasSuffix:@" "]) return nil;
    static NSCharacterSet *forbidden;
    static NSSet<NSString *> *reserved;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        NSMutableCharacterSet *set=[NSMutableCharacterSet characterSetWithRange:NSMakeRange(0,32)];
        [set addCharactersInString:@"/\\:*?\"<>|"];
        forbidden=[set copy];
        NSMutableSet *devices=[NSMutableSet setWithArray:@[@"CON",@"PRN",@"AUX",@"NUL",@"CLOCK$",@"CONIN$",@"CONOUT$"]];
        for(NSString *prefix in @[@"COM",@"LPT"])
            for(NSString *digit in @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"¹",@"²",@"³"])
                [devices addObject:[prefix stringByAppendingString:digit]];
        reserved=[devices copy];
    });
    if([name rangeOfCharacterFromSet:forbidden].location!=NSNotFound || ![name canBeConvertedToEncoding:NSUTF8StringEncoding]) return nil;
    NSString *stem=[name componentsSeparatedByString:@"."].firstObject;
    while([stem hasSuffix:@" "]) stem=[stem substringToIndex:stem.length-1];
    stem=stem.uppercaseString;
    return [reserved containsObject:stem]?nil:name;
}
NSArray<NSString *> *safeComponents(id path) {
    if(![path isKindOfClass:NSString.class] || ![path length] || [path length]>32767) return nil;
    NSMutableArray *parts=[NSMutableArray array];
    for(NSString *part in [path componentsSeparatedByString:@"/"]) {
        NSString *name=safeName(part);
        if(!name)return nil;
        [parts addObject:name];
    }
    return parts;
}
bool localURL(NSURL *url) {
    return [url isKindOfClass:NSURL.class] && url.isFileURL &&
           (!url.host.length || [url.host caseInsensitiveCompare:@"localhost"]==NSOrderedSame) && url.path.isAbsolutePath;
}
NSString *systemPath(NSString *path) {
    if([path isEqual:@"/var"] || [path isEqual:@"/tmp"] || [path hasPrefix:@"/var/"] || [path hasPrefix:@"/tmp/"])
        return [@"/private" stringByAppendingString:path];
    return path;
}
// Start at the filesystem root and open each directory without following links.
// /var and /tmp are system aliases in the read-only macOS system volume.
int openLocalPath(NSString *path,int finalFlags,bool createDirectories=false) {
    if(!path.isAbsolutePath) {errno=EINVAL;return -1;}
    NSArray<NSString *> *parts=systemPath(path).pathComponents;
    FileDescriptor current(open("/",dirFlags));
    for(NSUInteger i=1;current.fd>=0 && i<parts.count;++i) {
        NSString *name=parts[i];
        if(!name.length || [name isEqual:@"."] || [name isEqual:@".."] ||
           [name rangeOfString:@"\0"].location!=NSNotFound) {errno=EINVAL;return -1;}
        const char *nameBytes=name.fileSystemRepresentation;
        if(!nameBytes){errno=EINVAL;return -1;}
        int flags=i+1==parts.count?finalFlags:dirFlags;
        int child=openat(current.fd,nameBytes,flags);
        if(child<0 && errno==ENOENT && createDirectories) {
            if(mkdirat(current.fd,nameBytes,0700)<0 && errno!=EEXIST)return -1;
            child=openat(current.fd,nameBytes,flags);
        }
        if(child<0) return -1;
        current.reset(child);
    }
    return current.release();
}
int openCache(NSURL *url,bool create) {
    if(!localURL(url) || url.path.pathComponents.count<2) {errno=EINVAL;return -1;}
    FileDescriptor fd(openLocalPath(url.path,dirFlags,create));
    struct stat info{};
    if(fd.fd<0 || fstat(fd.fd,&info)<0) return -1;
    if(info.st_uid!=geteuid() || (info.st_mode&0077)) {errno=EACCES;return -1;}
    return fd.release();
}
int openParent(int root,NSArray<NSString *> *parts) {
    FileDescriptor current(fcntl(root,F_DUPFD_CLOEXEC,0));
    for(NSUInteger i=0;current.fd>=0 && i+1<parts.count;++i) {
        int next=openat(current.fd,parts[i].fileSystemRepresentation,dirFlags);
        if(next<0) return -1;
        current.reset(next);
    }
    return current.release();
}
bool unchanged(const struct stat &before,const struct stat &after) {
    return before.st_dev==after.st_dev && before.st_ino==after.st_ino && before.st_mode==after.st_mode &&
           before.st_size==after.st_size && before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec &&
           before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec && before.st_ctimespec.tv_sec==after.st_ctimespec.tv_sec &&
           before.st_ctimespec.tv_nsec==after.st_ctimespec.tv_nsec;
}
NSString *finishDigest(CC_SHA256_CTX &ctx) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest,&ctx);
    static const char hex[]="0123456789abcdef";
    char text[CC_SHA256_DIGEST_LENGTH*2+1]{};
    for(size_t i=0;i<sizeof(digest);++i) { text[2*i]=hex[digest[i]>>4]; text[2*i+1]=hex[digest[i]&15]; }
    return [NSString stringWithUTF8String:text];
}
}

@interface EchoLocalFile : NSObject {
@public
    NSString *localPath,*wirePath;
    struct stat snapshot;
}
@end

@implementation EchoFileReceiver {
    FileDescriptor _cache,_directory,_file;
    NSURL *_cacheURL;
    NSString *_identifier,*_stage,*_published;
    NSArray<NSString *> *_roots;
    NSDictionary<NSString *,NSString *> *_rootNames;
    NSMutableSet<NSString *> *_used;
    NSMutableDictionary<NSString *,NSString *> *_directories;
    uint64_t _expectedBytes,_expectedEntries,_declaredBytes,_writtenBytes,_left;
    CC_SHA256_CTX _hash;
}
+ (instancetype)receiverWithOffer:(NSDictionary *)offer cacheDirectory:(NSURL *)cache error:(NSError **)outError {
    PendingError pending(outError);
    auto error=&pending.stored;
    if(![offer isKindOfClass:NSDictionary.class] || !isUUID(offer[@"id"]) || ![offer[@"roots"] isKindOfClass:NSArray.class]) {
        fail(error,@"Invalid clipboard file offer.");return nil;
    }
    EchoFileReceiver *r=[self new];
    NSArray *names=offer[@"roots"];
    if(!wholeNumber(offer[@"bytes"],maxBytes,r->_expectedBytes) || !wholeNumber(offer[@"entries"],maxEntries,r->_expectedEntries) ||
       !names.count || names.count>r->_expectedEntries) {
        fail(error,@"The clipboard file offer exceeds its limits.");return nil;
    }
    NSMutableArray *roots=[NSMutableArray arrayWithCapacity:names.count];
    NSMutableDictionary *lookup=[NSMutableDictionary dictionaryWithCapacity:names.count];
    for(id raw in names) @autoreleasepool {
        NSString *name=safeName(raw);
        NSString *key=name?collisionKey(name):nil;
        if(!name || lookup[key]) {fail(error,@"The offer has an invalid or duplicate root name.");return nil;}
        [roots addObject:name];lookup[key]=name;
    }
    r->_identifier=[offer[@"id"] lowercaseString];r->_roots=[roots copy];r->_rootNames=[lookup copy];
    r->_used=[NSMutableSet set];r->_directories=[NSMutableDictionary dictionary];r->_cacheURL=[cache copy];
    r->_cache.reset(openCache(cache,true));
    if(r->_cache.fd<0) {systemError(error,@"Could not open Echo's private file cache",errno);return nil;}
    struct statfs volume{};
    if(fstatfs(r->_cache.fd,&volume)<0) {systemError(error,@"Could not check free disk space",errno);return nil;}
    if((__uint128_t)volume.f_bavail*volume.f_bsize<r->_expectedBytes) {
        fail(error,@"There is not enough free disk space for this transfer.");return nil;
    }
    if(flock(r->_cache.fd,LOCK_EX)<0) {systemError(error,@"Could not lock the clipboard cache",errno);return nil;}
    NSString *suffix=NSUUID.UUID.UUIDString;
    NSString *stage=[@".receiving-" stringByAppendingString:suffix];
    bool created=mkdirat(r->_cache.fd,stage.fileSystemRepresentation,0700)==0;
    if(created) {
        r->_stage=stage;
        r->_published=[@"transfer-" stringByAppendingString:suffix];
        r->_directory.reset(openat(r->_cache.fd,stage.fileSystemRepresentation,dirFlags));
    }
    bool leased=created && r->_directory.fd>=0 && flock(r->_directory.fd,LOCK_EX|LOCK_NB)==0;
    int problem=errno;
    flock(r->_cache.fd,LOCK_UN);
    if(!leased) {systemError(error,@"Could not create a private transfer directory",problem);return nil;}
    return r;
}
- (BOOL)reject:(NSString *)reason error:(NSError **)error {
    [self cancel];
    return fail(error,reason);
}
- (BOOL)rejectIO:(NSString *)operation code:(int)code error:(NSError **)error {
    [self cancel];
    return systemError(error,operation,code);
}
- (BOOL)acceptEntry:(NSDictionary *)entry error:(NSError **)error {
    if(!_stage || _file.fd>=0 || _used.count>=_expectedEntries || ![entry isKindOfClass:NSDictionary.class])
        return [self reject:@"Unexpected clipboard file entry." error:error];
    if(entry[@"id"] && (!isUUID(entry[@"id"]) || ![_identifier isEqual:[entry[@"id"] lowercaseString]]))
        return [self reject:@"File transfer ID mismatch." error:error];
    NSArray<NSString *> *parts=safeComponents(entry[@"path"]);
    NSString *kind=entry[@"kind"];
    bool isDirectory=[kind isEqual:@"dir"];
    uint64_t size=0;
    if(!parts.count || (!isDirectory && ![kind isEqual:@"file"]) ||
       (isDirectory?entry[@"size"]!=nil:!wholeNumber(entry[@"size"],maxBytes,size)))
        return [self reject:@"The file entry has an invalid path, type or size." error:error];
    NSString *root=parts.firstObject;
    if(![_rootNames[collisionKey(root)] isEqual:root])return [self reject:@"An entry does not belong to an offered root." error:error];
    NSString *wire=[parts componentsJoinedByString:@"/"];
    NSString *key=collisionKey(wire);
    if([_used containsObject:key] || size>_expectedBytes-_declaredBytes)
        return [self reject:@"Duplicate path or excess file data in the transfer." error:error];
    if(parts.count>1) {
        NSString *parent=[wire stringByDeletingLastPathComponent];
        if(![_directories[collisionKey(parent)] isEqual:parent])
            return [self reject:@"A file entry must follow its own parent directory." error:error];
    }
    FileDescriptor parent(openParent(_directory.fd,parts));
    if(parent.fd<0)return [self rejectIO:@"Could not open a destination folder" code:errno error:error];
    const char *name=parts.lastObject.fileSystemRepresentation;
    if(isDirectory) {
        if(mkdirat(parent.fd,name,0700)<0)return [self rejectIO:@"Could not create a destination folder" code:errno error:error];
        _directories[key]=wire;
    } else {
        _file.reset(openat(parent.fd,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600));
        if(_file.fd<0)return [self rejectIO:@"Could not create a destination file" code:errno error:error];
        _left=size;_declaredBytes+=size;CC_SHA256_Init(&_hash);
    }
    [_used addObject:key];
    return YES;
}
- (BOOL)appendData:(NSData *)data error:(NSError **)error {
    if(!_stage || _file.fd<0 || ![data isKindOfClass:NSData.class] || !data.length || data.length>chunkBytes || data.length>_left)
        return [self reject:@"Unexpected clipboard file data or byte count." error:error];
    const uint8_t *p=(const uint8_t *)data.bytes;
    size_t consumed=0;
    while(consumed<data.length) {
        ssize_t n=write(_file.fd,p+consumed,data.length-consumed);
        if(n<0 && errno==EINTR)continue;
        if(n<=0)return [self rejectIO:@"Could not write the clipboard file" code:n<0?errno:EIO error:error];
        consumed+=(size_t)n;
    }
    CC_SHA256_Update(&_hash,p,(CC_LONG)data.length);
    _left-=data.length;_writtenBytes+=data.length;
    return YES;
}
- (BOOL)endFileWithSHA256:(NSString *)sha256 error:(NSError **)error {
    if(!_stage || _file.fd<0 || _left || ![sha256 isKindOfClass:NSString.class] || sha256.length!=64 ||
       ![finishDigest(_hash) isEqualToString:sha256.lowercaseString])
        return [self reject:@"The clipboard file length or SHA-256 did not match." error:error];
    if(fsync(_file.fd)<0)return [self rejectIO:@"Could not finish writing the clipboard file" code:errno error:error];
    if(close(_file.release())<0)return [self rejectIO:@"Could not close the clipboard file" code:errno error:error];
    return YES;
}
- (NSArray<NSURL *> *)completeWithIdentifier:(NSString *)identifier error:(NSError **)error {
    if(!_stage || !isUUID(identifier) || ![_identifier isEqual:identifier.lowercaseString] || _file.fd>=0 || _used.count!=_expectedEntries ||
       _writtenBytes!=_expectedBytes || _declaredBytes!=_expectedBytes) {
        [self reject:@"The clipboard transfer was incomplete." error:error];return nil;
    }
    for(NSString *name in _roots) {
        if(![_used containsObject:collisionKey(name)]) {
            [self reject:@"An offered root is missing from the transfer." error:error];return nil;
        }
    }
    if(futimens(_directory.fd,nullptr)<0 ||
       renameatx_np(_cache.fd,_stage.fileSystemRepresentation,_cache.fd,_published.fileSystemRepresentation,RENAME_EXCL)<0) {
        [self rejectIO:@"Could not publish the completed clipboard transfer" code:errno error:error];return nil;
    }
    _stage=nil; // Leave the completed directory in place. Its lease lasts until the receiver is released.
    NSURL *base=[_cacheURL URLByAppendingPathComponent:_published isDirectory:YES];
    NSMutableArray *urls=[NSMutableArray arrayWithCapacity:_roots.count];
    for(NSString *root in _roots) {
        BOOL isDirectory=_directories[collisionKey(root)]!=nil;
        [urls addObject:[base URLByAppendingPathComponent:root isDirectory:isDirectory]];
    }
    return [urls copy];
}
- (void)cancel {
    _file.reset();
    if(_stage && _cache.fd>=0) {
        removefileat(_cache.fd,_stage.fileSystemRepresentation,nullptr,REMOVEFILE_RECURSIVE|REMOVEFILE_ALLOW_LONG_PATHS);
        _stage=nil;
    }
    _directory.reset();
}
- (void)dealloc { [self cancel]; }
@end

NSURL *EchoFileCacheDirectory(void) {
    NSURL *base=[NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [[base URLByAppendingPathComponent:@"local.pulse.echo" isDirectory:YES] URLByAppendingPathComponent:@"ClipboardFiles" isDirectory:YES];
}
void EchoCleanFileCache(NSURL *directory,NSArray<NSURL *> *protectedURLs) {
    FileDescriptor base(openCache(directory,false));
    if(base.fd<0 || flock(base.fd,LOCK_EX)<0)return;
    // Only inspect URLs within this cache. Do not open unrelated pasteboard files.
    NSString *prefix=[systemPath(directory.path) stringByAppendingString:@"/"];
    NSMutableSet *protectedNames=[NSMutableSet set];
    for(NSURL *url in protectedURLs) {
        if(!localURL(url))continue;
        NSString *path=systemPath(url.path);
        if([path hasPrefix:prefix]) {
            NSString *name=[[path substringFromIndex:prefix.length] componentsSeparatedByString:@"/"].firstObject;
            if(name) [protectedNames addObject:name];
        }
    }
    FileDescriptor enumeration(fcntl(base.fd,F_DUPFD_CLOEXEC,0));
    DIR *dir=enumeration.fd>=0?fdopendir(enumeration.fd):nullptr;
    if(!dir)return;
    enumeration.release();
    NSMutableArray *candidates=[NSMutableArray array];
    while(dirent *ent=readdir(dir)) @autoreleasepool {
        NSString *name=[[NSString alloc] initWithBytes:ent->d_name length:ent->d_namlen encoding:NSUTF8StringEncoding];
        NSString *prefix=[name hasPrefix:@".receiving-"]?@".receiving-":@"transfer-";
        if([name hasPrefix:prefix] && isUUID([name substringFromIndex:prefix.length]) && ![protectedNames containsObject:name])
            [candidates addObject:name];
    }
    closedir(dir);
    time_t now=time(nullptr);
    for(NSString *name in candidates) @autoreleasepool {
        FileDescriptor child(openat(base.fd,name.fileSystemRepresentation,dirFlags));
        if(child.fd<0 || flock(child.fd,LOCK_EX|LOCK_NB)<0) continue;
        if([name hasPrefix:@"transfer-"]) {
            struct stat info{};
            if(fstat(child.fd,&info)<0 || difftime(now,info.st_mtimespec.tv_sec)<cacheRetention) continue;
        }
        removefileat(base.fd,name.fileSystemRepresentation,nullptr,REMOVEFILE_RECURSIVE|REMOVEFILE_ALLOW_LONG_PATHS);
    }
}
@implementation EchoLocalFile
@end

@implementation EchoFileSelection {
    NSMutableArray<EchoLocalFile *> *_items;
    NSMutableSet<NSString *> *_names;
    uint64_t _bytes;
}
- (BOOL)addLocal:(NSString *)local wire:(NSString *)wire info:(const struct stat &)info error:(NSError * __strong *)error {
    if(!S_ISDIR(info.st_mode) && !(S_ISREG(info.st_mode) && info.st_nlink==1))
        return fail(error,@"A selection contains a link or another unsupported file type.");
    if(wire.length>32767 || _items.count>=maxEntries) return fail(error,@"The selection exceeds the clipboard file limits.");
    NSString *key=collisionKey(wire);
    if([_names containsObject:key]) return fail(error,@"Two selected paths have the same cross-platform name.");
    if(S_ISREG(info.st_mode)) {
        if(info.st_size<0 || (uint64_t)info.st_size>maxBytes-_bytes) return fail(error,@"The selected files exceed the byte limit.");
        _bytes+=info.st_size;
    }
    EchoLocalFile *item=[EchoLocalFile new];
    item->localPath=[local copy];item->wirePath=[wire copy];item->snapshot=info;
    [_items addObject:item];[_names addObject:key];
    return YES;
}
+ (instancetype)selectionWithURLs:(NSArray<NSURL *> *)urls error:(NSError **)error {
    return [self selectionWithURLs:urls cancelled:nil error:error];
}
+ (instancetype)selectionWithURLs:(NSArray<NSURL *> *)urls cancelled:(EchoFileCancellation)cancelled error:(NSError **)outError {
    PendingError pending(outError);
    auto error=&pending.stored;
    if(!urls.count || urls.count>maxEntries) {fail(error,@"Select between one and 100,000 files and folders.");return nil;}
    EchoFileSelection *result=[self new];
    result->_items=[NSMutableArray array];result->_names=[NSMutableSet set];
    NSMutableArray *roots=[NSMutableArray array];
    for(NSURL *url in urls) @autoreleasepool {
        if(cancelled && cancelled()){fail(error,@"File transfer cancelled.");return nil;}
        NSString *name=localURL(url)?safeName(url.lastPathComponent):nil;
        if(!name) {fail(error,@"Select local files and folders with names supported by Windows and macOS.");return nil;}
        FileDescriptor parent(openLocalPath(url.path.stringByDeletingLastPathComponent,dirFlags));
        struct stat info{};
        if(parent.fd<0 || fstatat(parent.fd,url.lastPathComponent.fileSystemRepresentation,&info,AT_SYMLINK_NOFOLLOW)<0) {
            systemError(error,@"Could not inspect a selected item",errno);return nil;
        }
        if(![result addLocal:url.path wire:name info:info error:error])return nil;
        [roots addObject:name];
    }
    for(NSUInteger i=0;i<result->_items.count;++i) @autoreleasepool {
        EchoLocalFile *item=result->_items[i];
        if(cancelled && cancelled()){fail(error,@"File transfer cancelled.");return nil;}
        if(!S_ISDIR(item->snapshot.st_mode))continue;
        FileDescriptor fd(openLocalPath(item->localPath,dirFlags));
        struct stat info{};
        if(fd.fd<0 || fstat(fd.fd,&info)<0 || !unchanged(item->snapshot,info)) {
            fail(error,@"A selected folder changed or became unavailable.");return nil;
        }
        DIR *dir=fdopendir(fd.fd);
        if(!dir) {systemError(error,@"Could not enumerate the selected folder",errno);return nil;}
        fd.release(); // closedir owns the file descriptor.
        bool ok=true;
        while(ok) @autoreleasepool {
            if(cancelled && cancelled()) {ok=fail(error,@"File transfer cancelled.");break;}
            errno=0;dirent *ent=readdir(dir);
            if(!ent) {if(errno)ok=systemError(error,@"Could not enumerate the selected folder",errno);break;}
            if(!strcmp(ent->d_name,".") || !strcmp(ent->d_name,".."))continue;
            NSString *diskName=[[NSString alloc] initWithBytes:ent->d_name length:ent->d_namlen encoding:NSUTF8StringEncoding];
            NSString *name=safeName(diskName);
            if(!name) {ok=fail(error,@"A filename in the selection is unsupported on Windows or macOS.");break;}
            struct stat child{};
            if(fstatat(dirfd(dir),ent->d_name,&child,AT_SYMLINK_NOFOLLOW)<0) {
                ok=systemError(error,@"A folder entry became unavailable",errno);break;
            }
            NSString *wire=[item->wirePath stringByAppendingPathComponent:name];
            NSString *local=[item->localPath stringByAppendingPathComponent:diskName];
            ok=[result addLocal:local wire:wire info:child error:error];
        }
        if(ok && (fstat(dirfd(dir),&info)<0 || !unchanged(item->snapshot,info))) ok=fail(error,@"A selected folder changed during enumeration.");
        closedir(dir);
        if(!ok)return nil;
    }
    result->_names=nil;
    result->_identifier=NSUUID.UUID.UUIDString.lowercaseString;
    result->_offer=@{@"id":result.identifier,@"roots":[roots copy],@"entries":@(result->_items.count),@"bytes":@(result->_bytes)};
    return result;
}
- (BOOL)sendWithEntry:(EchoFileEntrySender)entry fileData:(EchoFileDataSender)data
              fileEnd:(EchoFileEndSender)end cancelled:(EchoFileCancellation)cancelled error:(NSError **)outError {
    PendingError pending(outError);
    auto error=&pending.stored;
    uint8_t buffer[chunkBytes];
    for(EchoLocalFile *item in _items) @autoreleasepool {
        if(cancelled && cancelled())return fail(error,@"File transfer cancelled.");
        bool directory=S_ISDIR(item->snapshot.st_mode);
        FileDescriptor parent(openLocalPath(item->localPath.stringByDeletingLastPathComponent,dirFlags));
        struct stat info{};
        const char *component=item->localPath.lastPathComponent.fileSystemRepresentation;
        if(parent.fd<0 || fstatat(parent.fd,component,&info,AT_SYMLINK_NOFOLLOW)<0 || !unchanged(item->snapshot,info))
            return fail(error,@"A selected item changed before it could be sent.");
        FileDescriptor fd(openat(parent.fd,component,directory?dirFlags:O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC));
        if(fd.fd<0 || fstat(fd.fd,&info)<0 || !unchanged(item->snapshot,info))
            return fail(error,@"A selected item changed before it could be sent.");
        NSDictionary *header=directory?@{@"kind":@"dir",@"path":item->wirePath}:
            @{@"kind":@"file",@"path":item->wirePath,@"size":@(info.st_size)};
        NSError *reason=nil;
        if(!entry(header,&reason)) {pending.stored=reason;return NO;}
        if(directory)continue;
        uint64_t left=info.st_size;
        CC_SHA256_CTX digest;CC_SHA256_Init(&digest);
        while(left) @autoreleasepool {
            if(cancelled && cancelled())return fail(error,@"File transfer cancelled.");
            ssize_t count=read(fd.fd,buffer,MIN(left,(uint64_t)sizeof(buffer)));
            if(count<0 && errno==EINTR)continue;
            if(count<0)return systemError(error,@"Could not read a selected file",errno);
            if(!count)return fail(error,@"A selected file ended before its advertised size.");
            CC_SHA256_Update(&digest,buffer,(CC_LONG)count);
            if(!data([NSData dataWithBytes:buffer length:(NSUInteger)count],&reason)) {pending.stored=reason;return NO;}
            left-=count;
        }
        if(fstat(fd.fd,&info)<0 || !unchanged(item->snapshot,info))return fail(error,@"A selected file changed during the transfer.");
        if(cancelled && cancelled())return fail(error,@"File transfer cancelled.");
        if(!end(finishDigest(digest),&reason)) {pending.stored=reason;return NO;}
    }
    return !(cancelled && cancelled()) || fail(error,@"File transfer cancelled.");
}
@end
