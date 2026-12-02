#import "Echo.h"

NSDictionary *EchoValidatedHostProfile(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    id rawHost = value[@"host"];
    id rawFingerprint = value[@"cert_sha256"];
    id rawPort = value[@"port"];
    if (![rawHost isKindOfClass:NSString.class] || ![rawFingerprint isKindOfClass:NSString.class]) return nil;
    NSString *host = [rawHost stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableCharacterSet *invalidHost = [NSCharacterSet.whitespaceAndNewlineCharacterSet mutableCopy];
    [invalidHost formUnionWithCharacterSet:NSCharacterSet.controlCharacterSet];
    [invalidHost addCharactersInString:@"/\\?#@"];
    if (!host.length || host.length > 253 || [host rangeOfCharacterFromSet:invalidHost].location != NSNotFound) return nil;
    NSString *fingerprint = [rawFingerprint lowercaseString];
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    if (fingerprint.length != 64 || [fingerprint rangeOfCharacterFromSet:hex.invertedSet].location != NSNotFound) return nil;
    NSNumber *port = rawPort ?: @48770;
    if (![port isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)port) == CFBooleanGetTypeID() ||
        port.doubleValue != port.integerValue || port.integerValue < 1 || port.integerValue > 65535) return nil;
    return @{@"host":host, @"port":port, @"cert_sha256":fingerprint};
}
