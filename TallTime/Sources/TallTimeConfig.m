#import "TallTimeConfig.h"
#import "TallTimePreferences.h"

@interface TallTimeConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void talltime_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    TallTimeConfig *config = (__bridge TallTimeConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config talltime_reload];
    });
}

@implementation TallTimeConfig

+ (instancetype)talltime_shared {
    static TallTimeConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.hzy.talltime.preferences", DISPATCH_QUEUE_SERIAL);
        [self talltime_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, talltime_preferencesDidChange,
            (__bridge CFStringRef)TallTimePreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self talltime_reload]; });
    }
    return self;
}

- (void)talltime_reload {
    self.snapshot = talltime_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:TallTimePreferencesChanged object:self];
    });
}

- (id)talltime_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)talltime_isEnabled {
    id value = [self talltime_valueForKey:@"enabled" defaultValue:@(NO)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : NO;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
