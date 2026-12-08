#pragma once

#import <UIKit/UIKit.h>

// iOS 17 锁屏时钟：CoverSheetKit.framework，来自 LSTimeSeconds-iOS17 真机验证的逆向结论。
// 继承链 CSProminentTimeView -> CSProminentTextElementView -> CSProminentElementView -> UIView。
@interface CSProminentTimeView : UIView
@end

// iOS 15/16 兜底时钟视图。
@interface SBFLockScreenDateView : UIView
@end

// iOS 17 prominent 时间的文字 label（UILabel 子类）。
@interface _UIAnimatingLabel : UILabel
@end

// iOS 15/16 时间的双层描边 label（UIView 子类，自有 font 属性）。
@interface SBUILegibilityLabel : UIView
@property (nonatomic, strong, readwrite) UIFont *font;
@end
