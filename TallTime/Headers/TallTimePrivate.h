#pragma once

#import <UIKit/UIKit.h>

// iOS 17 锁屏时钟：CoverSheetKit.framework，来自 LSTimeSeconds-iOS17 真机逆向验证。
// 继承链 CSProminentTimeView -> CSProminentTextElementView -> CSProminentElementView -> UIView。
@interface CSProminentTimeView : UIView
@end

// iOS 15/16 兜底时钟视图。
@interface SBFLockScreenDateView : UIView
@end
