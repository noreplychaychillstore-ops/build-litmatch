#import "SeedVoiceClient.h"

#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include <arpa/inet.h>
#include <stdbool.h>
#include <string.h>

@interface LMSeedVoiceClient () <NSURLSessionDelegate, NSURLSessionTaskDelegate>
@property(nonatomic, copy) NSURL *baseURL;
@property(nonatomic, copy) NSString *token;
@property(nonatomic, copy) NSData *certificateDigest;
@end

static BOOL PrivateHost(NSString *host) {
    struct in_addr address;
    if (!host || inet_pton(AF_INET, host.UTF8String, &address) != 1) return NO;
    uint32_t ip = ntohl(address.s_addr);
    return (ip >> 24) == 127 || (ip >> 24) == 10 || (ip >> 20) == 0xAC1 || (ip >> 16) == 0xC0A8;
}

static NSData *ParseHex(NSString *hex, NSUInteger length) {
    if (hex.length != 2 * length) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:length];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < hex.length; i++) {
        unichar c = [hex characterAtIndex:i];
        if (c >= '0' && c <= '9') c -= '0';
        else if (c >= 'a' && c <= 'f') c = c - 'a' + 10;
        else return nil;
        bytes[i / 2] = (uint8_t)(bytes[i / 2] * 16 + c);
    }
    return data;
}

static uint32_t ReadLE32(const uint8_t *bytes) {
    return (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8 | (uint32_t)bytes[2] << 16 | (uint32_t)bytes[3] << 24;
}

static BOOL ValidResult(NSData *wav, NSData *source) {
    if (source.length <= 44 || wav.length <= 44 || wav.length > 441044) return NO;
    const uint8_t *in = source.bytes;
    const uint8_t *out = wav.bytes;
    uint32_t inputRate = ReadLE32(in + 24);
    if (inputRate < 8000 || inputRate > 48000) return NO;
    NSUInteger frames = ((source.length - 44) / 2 * 22050 + inputRate - 1) / inputRate;
    return wav.length == 44 + 2 * frames && memcmp(out, "RIFF", 4) == 0 &&
        ReadLE32(out + 4) == wav.length - 8 && memcmp(out + 8, "WAVEfmt ", 8) == 0 &&
        ReadLE32(out + 16) == 16 && ReadLE32(out + 20) == 0x00010001 &&
        ReadLE32(out + 24) == 22050 && ReadLE32(out + 28) == 44100 &&
        ReadLE32(out + 32) == 0x00100002 && memcmp(out + 36, "data", 4) == 0 &&
        ReadLE32(out + 40) == 2 * frames;
}

@implementation LMSeedVoiceClient

- (instancetype)initWithPairingCode:(NSString *)code {
    NSURLComponents *components = [NSURLComponents componentsWithString:
        [code stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
    if (![components.scheme isEqualToString:@"https"] || !PrivateHost(components.host) ||
        components.port.integerValue < 1024 || components.port.integerValue > 65535 ||
        components.user || components.password || components.query || components.path.length) return nil;
    NSArray<NSString *> *parts = [components.fragment componentsSeparatedByString:@"."];
    if (parts.count != 2) return nil;
    NSData *digest = ParseHex(parts[0], CC_SHA256_DIGEST_LENGTH);
    if (!digest || !ParseHex(parts[1], 16)) return nil;
    components.fragment = nil;
    if (!(self = [super init])) return nil;
    _baseURL = components.URL;
    _token = [parts[1] copy];
    _certificateDigest = [digest copy];
    return self;
}

- (NSURLSessionDataTask *)render:(NSData *)wav preset:(NSUInteger)preset
                     completion:(void (^)(NSData *, NSString *))completion {
    NSString *path = [NSString stringWithFormat:@"/v1/voices/nu%lu", (unsigned long)preset];
    NSURL *destination = [NSURL URLWithString:path relativeToURL:self.baseURL].absoluteURL;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:destination];
    request.HTTPMethod = @"POST";
    request.HTTPBody = wav;
    [request setValue:@"audio/wav" forHTTPHeaderField:@"Content-Type"];
    [request setValue:[@"Bearer " stringByAppendingString:self.token] forHTTPHeaderField:@"Authorization"];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 240;
    configuration.timeoutIntervalForResource = 240;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:
        ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSString *message = nil;
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            if (error) message = @"Không kết nối được máy Seed-VC. Kiểm tra Wi-Fi và mã kết nối.";
            else if (status == 401) message = @"Mã kết nối đã đổi. Dán mã mới từ máy Seed-VC.";
            else if (status == 409) message = @"Máy Seed-VC đang xử lý bản thu khác.";
            else if (status == 422) message = @"Bản thu quá ngắn hoặc bị lỗi.";
            else if (status != 200 || !ValidResult(data, wav)) message = @"Máy Seed-VC trả âm thanh không hợp lệ.";
            [session finishTasksAndInvalidate];
            completion(message ? nil : data, message);
        }];
    [task resume];
    return task;
}

- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    NSURLProtectionSpace *space = challenge.protectionSpace;
    SecTrustRef trust = space.serverTrust;
    if (![space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] ||
        !trust || ![space.host isEqualToString:self.baseURL.host]) {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
        return;
    }
    NSArray *chain = CFBridgingRelease(SecTrustCopyCertificateChain(trust));
    if (chain.count) {
        SecCertificateRef leaf = (__bridge SecCertificateRef)chain.firstObject;
        NSData *certificate = CFBridgingRelease(SecCertificateCopyData(leaf));
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(certificate.bytes, (CC_LONG)certificate.length, digest);
        if ([self.certificateDigest isEqualToData:[NSData dataWithBytes:digest length:sizeof digest]] &&
            SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)@[chain.firstObject]) == errSecSuccess &&
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess && SecTrustEvaluateWithError(trust, NULL)) {
            completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:trust]);
            return;
        }
    }
    completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}

@end
