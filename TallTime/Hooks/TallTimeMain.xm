#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <math.h>
#import "TallTimeConfig.h"
#import "TallTimePrivate.h"
#import "TallTimePaths.h"

// ============================================================================
// TallTime —— 锁屏时间纵向拉高（数字变高，宽度不变）
//
// v0.0.4 变更（重要）：
//   v0.0.3 烘焙字体虽然字形变高，但字号始终 = 系统原字号(100pt)，label 的
//   frame 被系统在 layout 时锁死在 ~119pt，超出部分被 layer 裁剪 → 用户看到
//   "高度被锁定在某个范围"。且烘焙用 wght=400 导致笔画变细。
//   v0.0.4 两处修正：
//     ①字号放大 kTallTimeFontScale=1.35（100→135pt），让 label 重新 layout、
//       frame 撑大到 ~160pt，突破裁剪；5 位数字宽 263×1.35≈355pt < 屏宽393pt。
//     ②烘焙字重 wght=400→700（加粗），HGHT 档位上限 204→260，
//       slot16 字形高 2.56x、宽高比 3.44，接近用户目标图（又大又粗又细长）。
//
// v0.0.3 方案变更（重要）：
//   v0.0.1 用 label.transform = scaleY 硬拉 → 超出 bounds 被裁剪 + 熄屏被系统覆盖。
//   v0.0.2 改用运行时给字体加 HGHT 可变轴 → 真机实测 asc100=ascH 完全相同，
//          因为 iOS 把 .SF Adaptive Soft Numeric 当系统私有字体，锁定了可变轴，
//          fontWithDescriptor 返回的还是 hg100wd 静态实例，滑条拉动视觉无变化。
//   v0.0.3（本版）改为**离线烘焙**：用 fontTools 把 axs66.otf 的可变 HGHT 轴
//          按 17 个档位预烘焙成 17 个独立静态字体 TallTimeNum0~16.otf
//          （字形高度从 1.00x 线性到 2.01x，宽度几乎不变）。运行时按滑条
//          选档位、直接 fontWithName 加载——字形提前算好，不依赖运行时可变轴
//          API，滑条一定生效。17 个字体共 ~292KB。
//
// 滑条 stretchScale 1.0~2.0 -> slot 0~16（round((scale-1)*16)）。
// 编辑态：沿 superview 链检测 usesEditingLayout / Editing / Switcher / Gallery，
//         命中则完全旁路，不改变系统长按编辑壁纸时的字体预览。
// 低耗电：无 NSTimer/CADisplayLink/轮询，只在 layout/setFont/setAttributedText
//         事件里同步应用；日志封顶 120 行覆盖写。
// ============================================================================

static NSString *const kTallTimeVersion = @"0.0.4";
static const char kTallTimeOriginalTransformKey = 1;
static const char kTallTimeMarkedLabelKey = 2;
static const char kTallTimeOriginalSizeKey = 3;
static const NSInteger kTallTimeSlotCount = 17;
// 字号放大倍率：把 label frame 撑大，突破 119pt 裁剪。1.35 时 5 位数字宽度
// 约 355pt < 屏宽 393pt，不溢出；配合 2.56x 字形高 = 约 3.4x 视觉高度。
static const CGFloat kTallTimeFontScale = 1.35;

// 递归防护：apply 内部改 font/attributedText 会再次进入 hook
static NSInteger talltime_applyDepth = 0;
static BOOL talltime_fontDiagnosed = NO;

// ---------- 轻量日志（覆盖写单文件，SpringBoard 可写全局目录，失败回退自身沙盒） ----------
static NSString *talltime_logPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *unified = @"/var/mobile/Documents/TallTime.log";
        NSString *probe = @"/var/mobile/Documents/.talltime_probe";
        if ([@"ok" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            [[NSFileManager defaultManager] removeItemAtPath:probe error:nil];
            path = unified;
        } else {
            NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            path = docs.firstObject ?: @"/tmp/TallTime.log";
        }
    });
    return path;
}

static NSInteger talltime_logLines = 0;
static void talltime_log(NSString *msg) {
    if (talltime_logLines++ >= 120) return;   // 封顶，避免刷屏
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [@"" writeToFile:talltime_logPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    NSString *line = [NSString stringWithFormat:@"%@\n", msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:talltime_logPath()];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

// 烘焙字体是通用字体（名字 TallTimeNum0~16，非 .SF 系统私有字体），
// 无需注册即可用 fontWithName 加载；这里仍注册一次以确保 descriptor 可用。
static void talltime_registerBakedFonts(void) {
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    NSInteger okCount = 0;
    for (NSInteger i = 0; i < kTallTimeSlotCount; i++) {
        NSString *fn = [NSString stringWithFormat:@"TallTimeNum%ld.otf", (long)i];
        NSString *path = [dir stringByAppendingPathComponent:fn];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
        NSURL *url = [NSURL fileURLWithPath:path];
        CFErrorRef err = NULL;
        BOOL ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
        if (ok) okCount++;
        if (err) CFRelease(err);
    }
    talltime_log([NSString stringWithFormat:@"[TT][FONT] registered %ld/%ld baked fonts dir=%@",
                  (long)okCount, (long)kTallTimeSlotCount, dir]);
}

// ---------- 工具 ----------
static BOOL talltime_isEditingPoster(UIView *view) {
    UIView *cur = view;
    NSInteger guardCount = 0;
    while (cur && guardCount++ < 12) {
        if ([cur respondsToSelector:@selector(usesEditingLayout)] &&
            [(id)cur performSelector:@selector(usesEditingLayout)]) {
            return YES;
        }
        NSString *cls = NSStringFromClass([cur class]) ?: @"";
        if ([cls containsString:@"Editing"] || [cls containsString:@"Switcher"] ||
            [cls containsString:@"Gallery"]) {
            return YES;
        }
        cur = cur.superview;
    }
    return NO;
}

static id talltime_ivarOrValue(id obj, NSString *key, const char *ivarName) {
    if (!obj) return nil;
    @try {
        id v = [obj valueForKey:key];
        if (v) return v;
    } @catch (NSException *e) {}
    Ivar ivar = class_getInstanceVariable(object_getClass(obj), ivarName);
    return ivar ? object_getIvar(obj, ivar) : nil;
}

static UIView *talltime_findTextLabel(UIView *timeView, BOOL isProminent) {
    if (!timeView) return nil;
    NSString *valueKey = isProminent ? @"textLabel" : @"timeLabel";
    const char *ivarName = isProminent ? "_textLabel" : "_timeLabel";
    UIView *label = talltime_ivarOrValue(timeView, valueKey, ivarName);
    if (label) return label;
    for (UIView *sub in timeView.subviews) {
        NSString *name = NSStringFromClass([sub class]) ?: @"";
        if ([name isEqualToString:@"_UIAnimatingLabel"] ||
            [name isEqualToString:@"SBUILegibilityLabel"] ||
            [sub isKindOfClass:[UILabel class]]) {
            return sub;
        }
    }
    return nil;
}

static CGFloat talltime_currentScale(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"stretchScale"
                                                        defaultValue:@1.0];
    CGFloat scale = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (!isfinite(scale) || scale < 1.0) scale = 1.0;
    if (scale > 2.0) scale = 2.0;
    return scale;
}

// stretchScale 1.0~2.0 -> slot 0~16
static NSInteger talltime_slotForScale(CGFloat scale) {
    NSInteger slot = (NSInteger)lround((scale - 1.0) * (double)(kTallTimeSlotCount - 1));
    if (slot < 0) slot = 0;
    if (slot >= kTallTimeSlotCount) slot = kTallTimeSlotCount - 1;
    return slot;
}

// 按档位加载烘焙字体；size 沿用系统当前字号，字形高度随档位变化、宽度稳定。
static UIFont *talltime_bakedFontForSlot(NSInteger slot, CGFloat size) {
    if (slot < 0) slot = 0;
    if (slot >= kTallTimeSlotCount) slot = kTallTimeSlotCount - 1;
    NSString *name = [NSString stringWithFormat:@"TallTimeNum%ld", (long)slot];
    UIFont *f = [UIFont fontWithName:name size:size];
    if (f) return f;
    // 兜底：从文件直接创建 descriptor（fontWithName 尚未索引到时）
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    NSString *path = [dir stringByAppendingPathComponent:[name stringByAppendingString:@".otf"]];
    NSURL *url = [NSURL fileURLWithPath:path];
    NSArray *descs = (__bridge_transfer NSArray *)CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (descs.count) return [UIFont fontWithDescriptor:descs[0] size:size];
    return nil;
}

static UIFont *talltime_fontBySlot(UIFont *base, NSInteger slot, CGFloat targetSize) {
    if (!base) return nil;
    UIFont *baked = talltime_bakedFontForSlot(slot, targetSize);
    if (!baked) return base;

    if (!talltime_fontDiagnosed) {
        talltime_fontDiagnosed = YES;
        talltime_log([NSString stringWithFormat:
            @"[TT][BAKE] sys=%@ baseSize=%.1f -> slot=%ld font=%@ size=%.1f (target=%.1f)",
            base.fontName ?: @"(nil)", base.pointSize, (long)slot,
            baked.fontName ?: @"(nil)", baked.pointSize, targetSize]);
    }
    return baked;
}

static NSAttributedString *talltime_attributedBySlot(NSAttributedString *attr, NSInteger slot,
                                                     CGFloat targetSize, BOOL *changed) {
    if (!attr || attr.length == 0) return attr;
    NSMutableAttributedString *m = [attr mutableCopy];
    __block BOOL did = NO;
    [m enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, m.length) options:0
               usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (![value isKindOfClass:[UIFont class]]) return;
        UIFont *font = (UIFont *)value;
        UIFont *newFont = talltime_fontBySlot(font, slot, targetSize);
        if (newFont && ![newFont isEqual:font]) {
            [m addAttribute:NSFontAttributeName value:newFont range:range];
            did = YES;
        }
    }];
    if (changed) *changed = did;
    return did ? m : attr;
}

// 核心：把目标 label 的字体替换为当前档位的烘焙字体
static void talltime_applyToLabel(UIView *label, NSString *where) {
    if (!label || talltime_applyDepth > 0) return;
    if (![[TallTimeConfig talltime_shared] talltime_isEnabled]) return;
    if (talltime_isEditingPoster(label)) return;

    CGFloat scale = talltime_currentScale();
    NSInteger slot = talltime_slotForScale(scale);

    // 锁定原始系统字号：首次命中时记下系统 label 的字号，之后所有放大都基于它，
    // 绝不从"已被我们放大的字体"再次放大（避免 layout 反复触发导致无限增大）。
    CGFloat systemSize = 0;
    NSNumber *savedSize = objc_getAssociatedObject(label, &kTallTimeOriginalSizeKey);
    if (savedSize) {
        systemSize = [savedSize doubleValue];
    } else {
        UIFont *probeFont = nil;
        if ([label isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)label;
            probeFont = l.font;
            if (!probeFont && l.attributedText.length) {
                NSDictionary *attrs = [l.attributedText attributesAtIndex:0 effectiveRange:NULL];
                id f = attrs[NSFontAttributeName];
                if ([f isKindOfClass:[UIFont class]]) probeFont = f;
            }
        } else if ([label respondsToSelector:@selector(font)]) {
            @try { probeFont = [label valueForKey:@"font"]; } @catch (NSException *e) {}
        }
        systemSize = probeFont.pointSize > 0 ? probeFont.pointSize : 100.0;
        objc_setAssociatedObject(label, &kTallTimeOriginalSizeKey, @(systemSize), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGFloat targetSize = systemSize * kTallTimeFontScale;

    // 清掉 v0.0.1 遗留的 scaleY transform，避免与烘焙字体方案叠加
    NSValue *old = objc_getAssociatedObject(label, &kTallTimeOriginalTransformKey);
    if (!old && !CGAffineTransformIsIdentity(label.transform)) {
        label.transform = CGAffineTransformIdentity;
        objc_setAssociatedObject(label, &kTallTimeOriginalTransformKey,
            [NSValue valueWithCGAffineTransform:CGAffineTransformIdentity],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_log([NSString stringWithFormat:@"[TT][CLEAR] removed legacy transform on %@",
                      NSStringFromClass([label class])]);
    }

    talltime_applyDepth++;

    if ([label isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)label;
        NSAttributedString *attr = l.attributedText;
        if (attr.length) {
            BOOL changed = NO;
            NSAttributedString *newAttr = talltime_attributedBySlot(attr, slot, targetSize, &changed);
            if (changed) {
                l.attributedText = newAttr;
            } else if (l.font) {
                UIFont *f = talltime_fontBySlot(l.font, slot, targetSize);
                if (f && ![f isEqual:l.font]) l.font = f;
            }
        } else if (l.font) {
            UIFont *f = talltime_fontBySlot(l.font, slot, targetSize);
            if (f && ![f isEqual:l.font]) l.font = f;
        }
    } else if ([label respondsToSelector:@selector(font)]) {
        @try {
            UIFont *base = [label valueForKey:@"font"];
            UIFont *f = talltime_fontBySlot(base, slot, targetSize);
            if (f && ![f isEqual:base]) [label setValue:f forKey:@"font"];
        } @catch (NSException *e) {}
    }

    talltime_applyDepth--;

    // 关键：系统 layoutSubviews 把 label frame 高度锁在固定值(~119pt)，而字形
    // 放大后超出 bounds 的部分 UILabel 根本不绘制 → 用户看到"高度被锁定"。
    // 这里在 %orig 之后主动把 frame 高度撑到字体的真实 lineHeight。改 frame
    // 本身不会触发 layoutSubviews（只有 setNeedsLayout 才会），故不会循环。
    UIFont *measureFont = nil;
    if ([label isKindOfClass:[UILabel class]]) {
        measureFont = ((UILabel *)label).font;
    } else if ([label respondsToSelector:@selector(font)]) {
        @try { measureFont = [label valueForKey:@"font"]; } @catch (NSException *e) {}
    }
    if (measureFont) {
        CGFloat neededH = ceil(measureFont.lineHeight) + 6.0;
        CGRect f = label.frame;
        if (f.size.height < neededH) {
            f.size.height = neededH;
            label.frame = f;
        }
    }
    label.clipsToBounds = NO;
    UIView *parent = label.superview;
    if (parent) parent.clipsToBounds = NO;

    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_log([NSString stringWithFormat:
        @"[TT][SLOT] label=%@ slot=%ld scale=%.2f frame=%@ via=%@",
        NSStringFromClass([label class]), (long)slot, scale,
        NSStringFromCGRect(label.frame), where]);
}

// 由 view 的 layout 时机查找 label 并应用
static void talltime_applyFromView(UIView *timeView, BOOL isProminent, NSString *where) {
    if (!timeView) return;
    UIView *label = talltime_findTextLabel(timeView, isProminent);
    if (!label) return;
    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_applyToLabel(label, where);
}

%hook CSProminentTimeView

- (void)layoutSubviews {
    %orig;
    talltime_applyFromView((UIView *)self, YES, @"Prominent.layoutSubviews");
}

- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        talltime_applyFromView((UIView *)self, YES, @"Prominent.didMoveToWindow");
    }
}

%end

%hook SBFLockScreenDateView

- (void)layoutSubviews {
    %orig;
    talltime_applyFromView((UIView *)self, NO, @"DateView.layoutSubviews");
}

- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        talltime_applyFromView((UIView *)self, NO, @"DateView.didMoveToWindow");
    }
}

%end

// iOS 17：系统锁屏动画会重新设置 attributedText/font，在这里强制覆盖，
// 让休眠/点亮时高度恒定，不被系统"等比例缩小"。
%hook _UIAnimatingLabel

- (void)setAttributedText:(NSAttributedString *)text {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"AnimatingLabel.setAttributedText");
}

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"AnimatingLabel.setFont");
}

%end

%hook SBUILegibilityLabel

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"Legibility.setFont");
}

%end

%ctor {
    @autoreleasepool {
        [TallTimeConfig talltime_shared];
        talltime_registerBakedFonts();
        // 清掉 v0.0.1 残留的 transform，避免旧版本拉伸与烘焙字体叠加
        talltime_log([NSString stringWithFormat:
            @"=== TallTime v%@ ctor pid=%d enabled=%d scale=%.2f slot=%ld ===",
            kTallTimeVersion, getpid(),
            [[TallTimeConfig talltime_shared] talltime_isEnabled],
            talltime_currentScale(), (long)talltime_slotForScale(talltime_currentScale())]);
    }
}
