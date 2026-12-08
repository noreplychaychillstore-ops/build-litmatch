#import "SeedVoiceClient.h"
#include <string.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 4) return 1;
        LMSeedVoiceClient *client = [[LMSeedVoiceClient alloc] initWithPairingCode:@(argv[1])];
        if (!client) return 2;
        NSData *input = [NSData dataWithContentsOfFile:@(argv[2])];
        BOOL accept = strcmp(argv[3], "accept") == 0;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        __block BOOL passed = NO;
        [client render:input preset:2 completion:^(NSData *audio, NSString *message) {
            passed = accept ? audio.length == 44144 && !message : !audio && message.length > 0;
            if (!passed) NSLog(@"Seed client returned %lu bytes (%@)", (unsigned long)audio.length, message);
            dispatch_semaphore_signal(ready);
        }];
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC))) return 3;
        return passed ? 0 : 4;
    }
}
