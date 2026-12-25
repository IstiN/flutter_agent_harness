//
//  FAExceptionCatcher.m
//  Fa
//

#import "FAExceptionCatcher.h"

BOOL FACatchException(void (^block)(void), NSString * _Nullable * _Nullable errorMessage) {
  @try {
    block();
    return YES;
  }
  @catch (NSException *exception) {
    if (errorMessage != NULL) {
      *errorMessage = [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @""];
    }
    return NO;
  }
}
