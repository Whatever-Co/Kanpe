#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

/// `installTapOnBus:` reports a format mismatch by raising an NSException, which Swift cannot catch
/// and which ends the app. This turns the exception into an NSError.
@interface AudioTapInstaller : NSObject

+ (BOOL)installTapOnNode:(AVAudioNode *)node
              bufferSize:(AVAudioFrameCount)bufferSize
                  format:(AVAudioFormat *)format
                   block:(AVAudioNodeTapBlock)block
                   error:(NSError **)error NS_SWIFT_NAME(installTap(on:bufferSize:format:block:));

@end

NS_ASSUME_NONNULL_END
