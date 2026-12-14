#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

/// AVAudioEngine can report a format mismatch by raising an NSException, which Swift cannot catch
/// and which ends the app. This turns the exception into an NSError.
@interface AudioEngineStarter : NSObject

/// Installs a tap on the input node, then starts the engine.
+ (BOOL)startEngine:(AVAudioEngine *)engine
      tapBufferSize:(AVAudioFrameCount)bufferSize
             format:(AVAudioFormat *)format
              block:(AVAudioNodeTapBlock)block
              error:(NSError **)error NS_SWIFT_NAME(start(_:tapBufferSize:format:block:));

@end

NS_ASSUME_NONNULL_END
