#import "Echo.h"
#import "LinkSecurity.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>

nw_parameters_t EchoPinnedParameters(NSString *pin, dispatch_queue_t queue) {
    return nw_parameters_create_secure_tcp(^(nw_protocol_options_t tls) {
        sec_protocol_options_t options = nw_tls_copy_sec_protocol_options(tls);
        sec_protocol_options_set_min_tls_protocol_version(options, tls_protocol_version_TLSv12);
        sec_protocol_options_set_verify_block(options, ^(sec_protocol_metadata_t metadata,
            sec_trust_t trust, sec_protocol_verify_complete_t finish) {
            SecTrustRef t = sec_trust_copy_ref(trust);
            CFArrayRef certs = SecTrustCopyCertificateChain(t);
            bool matches = false;
            if (certs && CFArrayGetCount(certs)) {
                auto cert = (SecCertificateRef)CFArrayGetValueAtIndex(certs, 0);
                NSData *der = CFBridgingRelease(SecCertificateCopyData(cert));
                unsigned char digest[CC_SHA256_DIGEST_LENGTH];
                CC_SHA256(der.bytes,(CC_LONG)der.length,digest);
                NSMutableString *hex=[NSMutableString stringWithCapacity:64];
                for(auto b: digest) [hex appendFormat:@"%02x",b];
                matches=[hex isEqualToString:pin.lowercaseString];
            }
            if (certs) CFRelease(certs);
            CFRelease(t);
            finish(matches);
        }, queue);
    }, ^(nw_protocol_options_t tcp) { nw_tcp_options_set_no_delay(tcp, true); });
}

@implementation EchoLink {
    nw_connection_t _conn;
    dispatch_queue_t _net;
    dispatch_semaphore_t _audioSlots;
    NSMutableData *_buffer;
    BOOL _ended, _connected;
}
- (instancetype)init {
    if ((self = [super init])) {
        dispatch_queue_attr_t interactive=dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0);
        _net = dispatch_queue_create("Echo.network", interactive);
        _audioSlots=dispatch_semaphore_create(6);
        _buffer = [NSMutableData data];
    }
    return self;
}
- (void)fail:(NSString *)why {
    if (_ended) return;
    _ended=YES;
    if (_conn) { nw_connection_cancel(_conn); _conn=nil; }
    dispatch_async(dispatch_get_main_queue(), ^{ if(self.onClose) self.onClose(why); });
}
- (void)openHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)pin {
    nw_parameters_t params=EchoPinnedParameters(pin,_net);
    NSString *service=[NSString stringWithFormat:@"%lu",(unsigned long)port];
    _conn=nw_connection_create(nw_endpoint_create_host(host.UTF8String,service.UTF8String),params);
    nw_connection_set_queue(_conn,_net);
    __weak EchoLink *weakSelf=self;
    nw_connection_set_state_changed_handler(_conn, ^(nw_connection_state_t state,nw_error_t error) {
        EchoLink *link=weakSelf;
        if (!link || link->_ended) return;
        if (state==nw_connection_state_ready) {
            link->_connected=YES;
            dispatch_async(dispatch_get_main_queue(),^{ if(link.onReady) link.onReady(); });
            [link readMore];
        } else if(state==nw_connection_state_failed) {
            [link fail:[NSString stringWithFormat:@"Connection failed (%d). Check the PC address, Pulse and the certificate fingerprint.",error?nw_error_get_error_code(error):0]];
        }
    });
    nw_connection_t opening=_conn;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC),_net,^{
        EchoLink *link=weakSelf;
        if (link && link->_conn==opening && !link->_ended &&
            !link->_connected) [link fail:@"Pulse did not respond. Check the local network connection."];
    });
    nw_connection_start(_conn);
}
- (void)readMore {
    if (_ended || !_conn) return;
    __weak EchoLink *weakSelf=self;
    nw_connection_receive(_conn,1,128*1024,^(dispatch_data_t bytes,nw_content_context_t context,
                                            bool complete,nw_error_t error) {
        EchoLink *link=weakSelf;
        if (!link || link->_ended) return;
        if (bytes) {
            const void *ptr=nullptr; size_t count=0;
            __attribute__((objc_precise_lifetime)) dispatch_data_t contiguous=dispatch_data_create_map(bytes,&ptr,&count);
            [link->_buffer appendBytes:ptr length:count];
            size_t cursor=0;
            while(link->_buffer.length-cursor>=5) {
                const uint8_t *p=(const uint8_t *)link->_buffer.bytes+cursor;
                uint32_t n; memcpy(&n,p+1,4); n=ntohl(n);
                char type=(char)p[0];
                if(n>8u*1024*1024 || (type!='J' && type!='A' && type!='V')) {
                    [link fail:@"Pulse sent an invalid message."]; return;
                }
                if(link->_buffer.length-cursor-5<n) break;
                NSData *body=[NSData dataWithBytes:p+5 length:n];
                if(type=='V') {
                    // Decode on the serial receive queue so a busy UI cannot stall every video packet.
                    void (^consume)(NSData *)=link.onVideo;
                    if(consume) consume(body);
                } else if(type=='A') {
                    // Pulse sends 20 ms of stereo PCM per packet. Bound the backlog without
                    // holding the video receiver while the main thread schedules playback.
                    if(n<=96000 && dispatch_semaphore_wait(link->_audioSlots,DISPATCH_TIME_NOW)==0) {
                        dispatch_async(dispatch_get_main_queue(),^{
                            if(link.onMessage) link.onMessage(type,body);
                            dispatch_semaphore_signal(link->_audioSlots);
                        });
                    }
                } else {
                    // A ready message must finish creating the receiver before the first video packet.
                    dispatch_sync(dispatch_get_main_queue(),^{ if(link.onMessage) link.onMessage(type,body); });
                }
                cursor+=5+n;
            }
            if(cursor) [link->_buffer replaceBytesInRange:NSMakeRange(0,cursor) withBytes:nullptr length:0];
        }
        if (complete||error) [link fail:@"The connection to Pulse closed."];
        else [link readMore];
    });
}
- (void)sendJSON:(NSDictionary *)dict {
    NSData *json=[NSJSONSerialization dataWithJSONObject:dict options:0 error:nullptr];
    if(json) [self send:'J' data:json];
}
- (void)send:(char)kind data:(NSData *)data {
    if(data.length>8u*1024*1024) return;
    dispatch_async(_net,^{
        if(self->_ended || !self->_conn) return;
        uint32_t be=htonl((uint32_t)data.length);
        NSMutableData *packet=[NSMutableData dataWithCapacity:5+data.length];
        [packet appendBytes:&kind length:1]; [packet appendBytes:&be length:4]; [packet appendData:data];
        dispatch_data_t buf=dispatch_data_create(packet.bytes,packet.length,self->_net,^{(void)packet;});
        nw_connection_send(self->_conn,buf,NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT,true,^(nw_error_t error){
            if(error) [self fail:@"Could not send data to Pulse."];
        });
    });
}
- (void)close { dispatch_async(_net,^{[self fail:@"Disconnected."];}); }
@end

static NSMutableDictionary *tokenQuery(NSString *fp) {
    return [@{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
              (__bridge id)kSecAttrService:@"local.pulse.echo.pairing",
              (__bridge id)kSecAttrAccount:fp.lowercaseString} mutableCopy];
}
NSString *EchoToken(NSString *fp) {
    NSMutableDictionary *query=tokenQuery(fp);
    query[(__bridge id)kSecReturnData]=@YES;
    CFTypeRef result=nullptr;
    if(SecItemCopyMatching((__bridge CFDictionaryRef)query,&result)!=errSecSuccess) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(result) encoding:NSUTF8StringEncoding];
}
BOOL EchoSaveToken(NSString *fp, NSString *token) {
    NSMutableDictionary *query=tokenQuery(fp);
    NSDictionary *attrs=@{(__bridge id)kSecValueData:[token dataUsingEncoding:NSUTF8StringEncoding]};
    OSStatus status=SecItemUpdate((__bridge CFDictionaryRef)query,(__bridge CFDictionaryRef)attrs);
    if(status!=errSecItemNotFound) return status==errSecSuccess;
    [query addEntriesFromDictionary:attrs];
    return SecItemAdd((__bridge CFDictionaryRef)query,nullptr)==errSecSuccess;
}
