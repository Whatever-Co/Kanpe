#import "AudioEngineStarter.h"

@implementation AudioEngineStarter

+ (BOOL)startEngine:(AVAudioEngine *)engine
      tapBufferSize:(AVAudioFrameCount)bufferSize
             format:(AVAudioFormat *)format
              block:(AVAudioNodeTapBlock)block
              error:(NSError **)error {
    @try {
        [engine.inputNode installTapOnBus:0 bufferSize:bufferSize format:format block:block];
        [engine prepare];
        return [engine startAndReturnError:error];
    } @catch (NSException *exception) {
        if (error) {
            *error = [NSError errorWithDomain:@"AudioEngineStarter"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: exception.name}];
        }
        return NO;
    }
}

@end
