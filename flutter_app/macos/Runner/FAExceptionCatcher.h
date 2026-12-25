//
//  FAExceptionCatcher.h
//  Fa
//
//  Objective-C exception bridge for Swift callers: AVFAudio APIs such as
//  -[AVAudioIONode setVoiceProcessingEnabled:error:] can raise NSException
//  (which Swift do/catch cannot intercept) on audio-route changes.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs [block] inside @try/@catch. Returns YES when it completed normally;
/// NO when an NSException was raised (its name/reason is stored in
/// [errorMessage] when non-null).
FOUNDATION_EXPORT BOOL FACatchException(
    void (^block)(void),
    NSString * _Nullable * _Nullable errorMessage);

NS_ASSUME_NONNULL_END
