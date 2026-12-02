#import "FileChannel.h"
#import "LinkSecurity.h"
#import <arpa/inet.h>

static const uint32_t MaxJSONBytes = 1024 * 1024;
static const uint32_t MaxFileChunk = 65536;

static BOOL channelError(NSError **out, NSString *reason) {
    if (out) *out = [NSError errorWithDomain:@"EchoFileChannel" code:1
                                    userInfo:@{NSLocalizedDescriptionKey:reason}];
    return NO;
}

@implementation EchoFileChannel {
    dispatch_queue_t _network, _receive;
    nw_connection_t _connection;
    BOOL _ended;
}
- (instancetype)initWithReceiveQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _network = dispatch_queue_create("Echo.files.network", DISPATCH_QUEUE_SERIAL);
        _receive = queue;
    }
    return self;
}
- (void)end {
    if (_ended) return;
    _ended = YES;
    if (_connection) nw_connection_cancel(_connection);
    _connection = nil;
    dispatch_async(_receive, ^{ if (self.closed) self.closed(); });
}
- (void)openHost:(NSString *)host port:(NSUInteger)port fingerprint:(NSString *)fingerprint {
    dispatch_async(_network, ^{
        if (self->_ended || self->_connection) return;
        NSString *service = [NSString stringWithFormat:@"%lu", (unsigned long)port];
        self->_connection = nw_connection_create(nw_endpoint_create_host(host.UTF8String, service.UTF8String),
                                                 EchoPinnedParameters(fingerprint, self->_network));
        nw_connection_set_queue(self->_connection, self->_network);
        __weak EchoFileChannel *weakSelf = self;
        nw_connection_set_state_changed_handler(self->_connection, ^(nw_connection_state_t state, nw_error_t error) {
            EchoFileChannel *channel = weakSelf;
            if (!channel || channel->_ended) return;
            if (state == nw_connection_state_ready) {
                dispatch_async(channel->_receive, ^{ if (channel.connected) channel.connected(); });
                [channel readHeader];
            } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
                [channel end];
            }
        });
        nw_connection_start(self->_connection);
    });
}
- (void)readLength:(uint32_t)length into:(NSMutableData *)buffer then:(void (^)(NSData *))next {
    if (_ended) return;
    uint32_t remaining = length - (uint32_t)buffer.length;
    nw_connection_receive(_connection, remaining, remaining, ^(dispatch_data_t data, nw_content_context_t context,
                                                                bool complete, nw_error_t error) {
        if (self->_ended) return;
        if (data) dispatch_data_apply(data, ^bool(dispatch_data_t region, size_t offset, const void *bytes, size_t size) {
            [buffer appendBytes:bytes length:size]; return true;
        });
        if (buffer.length == length) next(buffer);
        else if (complete || error || !data || !dispatch_data_get_size(data)) [self end];
        else [self readLength:length into:buffer then:next];
    });
}
- (void)readHeader {
    [self readLength:5 into:[NSMutableData dataWithCapacity:5] then:^(NSData *header) {
        const uint8_t *bytes = (const uint8_t *)header.bytes;
        char type = (char)bytes[0];
        uint32_t encoded; memcpy(&encoded, bytes + 1, sizeof(encoded));
        uint32_t length = ntohl(encoded);
        uint32_t limit = type == 'F' ? MaxFileChunk : (type == 'J' ? MaxJSONBytes : 0);
        if (!length || length > limit) { [self end]; return; }
        [self readLength:length into:[NSMutableData dataWithCapacity:length] then:^(NSData *frame) {
            // Schedule the next frame only after the preceding disk write/verification returns.
            dispatch_async(self->_receive, ^{
                @autoreleasepool { if (self.received) self.received(type, frame); }
                dispatch_async(self->_network, ^{ if (!self->_ended) [self readHeader]; });
            });
        }];
    }];
}
- (BOOL)sendType:(char)type data:(NSData *)data error:(NSError **)error {
    uint32_t limit = type == 'F' ? MaxFileChunk : MaxJSONBytes;
    if (!data.length || data.length > limit)
        return channelError(error, @"The file-sharing message is too large. Copy fewer top-level items at once.");
    uint32_t length = htonl((uint32_t)data.length);
    NSMutableData *header = [NSMutableData dataWithBytes:&type length:1];
    [header appendBytes:&length length:sizeof(length)];
    dispatch_data_t h = dispatch_data_create(header.bytes, header.length, _network, ^{ (void)header; });
    dispatch_data_t b = dispatch_data_create(data.bytes, data.length, _network, ^{ (void)data; });
    dispatch_data_t packet = dispatch_data_create_concat(h, b);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL sent = NO;
    dispatch_async(_network, ^{
        if (self->_ended || !self->_connection) { dispatch_semaphore_signal(done); return; }
        nw_connection_send(self->_connection, packet, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t err) {
            sent = !err;
            dispatch_semaphore_signal(done);
            if (err) [self end];
        });
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC))) {
        [self close];
        return channelError(error, @"The file transfer timed out.");
    }
    return sent ? YES : channelError(error, @"The file-sharing connection closed.");
}
- (BOOL)sendJSON:(NSDictionary *)message error:(NSError **)error {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:error];
    return data && [self sendType:'J' data:data error:error];
}
- (BOOL)sendData:(NSData *)chunk error:(NSError **)error { return [self sendType:'F' data:chunk error:error]; }
- (void)close { dispatch_async(_network, ^{ [self end]; }); }
@end
