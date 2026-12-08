#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LMSeedVoiceClient : NSObject
- (nullable instancetype)initWithPairingCode:(NSString *)code;
- (NSURLSessionDataTask *)render:(NSData *)wav preset:(NSUInteger)preset
                     completion:(void (^)(NSData * _Nullable audio, NSString * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
