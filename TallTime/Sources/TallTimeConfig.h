#pragma once

#import <Foundation/Foundation.h>

@interface TallTimeConfig : NSObject
+ (instancetype)talltime_shared;
- (BOOL)talltime_isEnabled;
- (id)talltime_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)talltime_reload;
@end
