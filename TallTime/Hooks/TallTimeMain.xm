#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <math.h>
#import <string.h>
#import "TallTimeConfig.h"

// SpringBoard 私有易读性标签：strength 控制"易读性阴影层"强度，设为 0 可关闭双层着色。
@interface NSObject (TallTimeLegibility)
- (void)setStrength:(double)strength;
- (double)strength;
@end
#import "TallTimePrivate.h"
#import "TallTimePaths.h"

// ============================================================================
// TallTime —— 锁屏时间纵向拉高（数字变高，宽度不变）
//
// v0.0.5 变更：
//   ①高度滑条上限 2.0 -> 5.0，17 档烘焙字体 HGHT 100~500（字形高度 1x~5x）。
//   ②新增「数字粗度」滑条 strokeWeight 1.0~5.0 -> 5 档 wght 600~1000。
//   ③字体矩阵 17 高度档 × 5 粗度档 = 85 个静态字体 TallTimeH<slot>W<wslot>.otf。
//   字形靠 HGHT 轴拉高（只变高不变宽），字号固定放大 1.35x 撑大 frame，
//   两者独立：宽度恒定不溢出，高度/粗度各自可调。
//
// v0.0.4：字号放大 1.35 + 撑大 frame，突破系统 119pt 裁剪，验证成功。
// v0.0.3：改离线烘焙（运行时给系统私有字体 .SF Adaptive Soft Numeric 加 HGHT
//         轴被 iOS 锁定无效），用 fontTools 预烘焙静态字体，滑条必生效。
// v0.0.2/v0.0.1：历史方案（可变轴 / transform），已弃用。
//
// 编辑态：沿 superview 链检测 usesEditingLayout / Editing / Switcher / Gallery，
//         命中则完全旁路，不影响系统长按编辑壁纸时的字体预览。
// 低耗电：无 NSTimer/CADisplayLink/轮询，只在 layout/setFont/setAttributedText
//         事件里同步应用；日志封顶 120 行覆盖写。
// ============================================================================

static NSString *const kTallTimeVersion = @"0.0.15";
static const char kTallTimeMarkedLabelKey = 2;
static const char kTallTimeRevealedKey = 9;   // kid0 已被我们显示出来（幂等标记）
static const char kTallTimeAnimKey = 10;      // _UIAnimatingLabel 已标记（真正显示层）
static const char kTallTimeLegKey = 11;       // v0.0.14：需要强制隐藏的 SBUILegibilityView
static const char kTallTimeOriginalSizeKey = 3;
static const char kTallTimeOriginalOriginYKey = 4;
static const NSInteger kTallTimeSlotCount = 17;        // 高度档 0..16 (scale 1..5)
static const NSInteger kTallTimeWeightSlotCount = 5;   // 粗度档 0..4 (weight 1..5)
// 字号放大倍率：撑大 label frame 突破系统 119pt 裁剪。字形宽度由 HGHT 轴决定
// （HGHT 100~500 宽度基本不变），与字号放大叠加后 5 位数字宽约 332pt < 屏宽 393pt。
static const CGFloat kTallTimeFontScale = 1.35;

static NSInteger talltime_applyDepth = 0;
static BOOL talltime_fontDiagnosed = NO;
static BOOL talltime_structureDumped = NO;
static BOOL talltime_kidDumped = NO;
static BOOL talltime_animDumped = NO;
static BOOL talltime_displayDumped = NO;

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

// v0.0.13 前置声明：动态色 resolve 成静态不透明色（定义在下方，多个函数调用）。
static UIColor *talltime_staticOpaqueColor(UIColor *color);

static NSInteger talltime_logLines = 0;
static void talltime_log(NSString *msg) {
    if (talltime_logLines++ >= 200) return;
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

// 烘焙字体是通用字体（名字 TallTimeH<slot>W<wslot>，非 .SF 系统私有字体），
// 注册确保 descriptor/fontWithName 可用。
static void talltime_registerBakedFonts(void) {
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    NSInteger okCount = 0, total = 0;
    for (NSInteger slot = 0; slot < kTallTimeSlotCount; slot++) {
        for (NSInteger wslot = 0; wslot < kTallTimeWeightSlotCount; wslot++) {
            NSString *fn = [NSString stringWithFormat:@"TallTimeH%ldW%ld.otf", (long)slot, (long)wslot];
            NSString *path = [dir stringByAppendingPathComponent:fn];
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
            total++;
            NSURL *url = [NSURL fileURLWithPath:path];
            CFErrorRef err = NULL;
            BOOL ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
            if (ok) okCount++;
            if (err) CFRelease(err);
        }
    }
    talltime_log([NSString stringWithFormat:@"[TT][FONT] registered %ld/%ld baked fonts dir=%@",
                  (long)okCount, (long)total, dir]);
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

// stretchScale 1.0~5.0
static CGFloat talltime_currentScale(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"stretchScale"
                                                        defaultValue:@1.0];
    CGFloat scale = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (!isfinite(scale) || scale < 1.0) scale = 1.0;
    if (scale > 5.0) scale = 5.0;
    return scale;
}

// strokeWeight 1.0~5.0
static CGFloat talltime_currentWeight(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"strokeWeight"
                                                        defaultValue:@3.0];
    CGFloat w = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 3.0;
    if (!isfinite(w) || w < 1.0) w = 1.0;
    if (w > 5.0) w = 5.0;
    return w;
}

// charWidth 0.6~5.0：字形宽度倍率（CoreText 字形矩阵，仅横向，不碰高度）
// v0.0.12：上限 1.6 -> 5.0，让用户试极限宽度。
static CGFloat talltime_currentCharWidth(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"charWidth"
                                                        defaultValue:@1.0];
    CGFloat w = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (!isfinite(w) || w < 0.6) w = 0.6;
    if (w > 5.0) w = 5.0;
    return w;
}

// topOffset -120~120：时间整体垂直位置（label.origin.y 偏移，正值下移）
static CGFloat talltime_currentTopOffset(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"topOffset"
                                                        defaultValue:@0.0];
    CGFloat v = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 0.0;
    if (!isfinite(v) || v < -120.0) v = -120.0;
    if (v > 120.0) v = 120.0;
    return v;
}

// stretchScale 1.0~5.0 -> slot 0~16
static NSInteger talltime_slotForScale(CGFloat scale) {
    NSInteger slot = (NSInteger)lround((scale - 1.0) / 4.0 * (double)(kTallTimeSlotCount - 1));
    if (slot < 0) slot = 0;
    if (slot >= kTallTimeSlotCount) slot = kTallTimeSlotCount - 1;
    return slot;
}

// strokeWeight 1.0~5.0 -> wslot 0~4
static NSInteger talltime_weightSlot(CGFloat weight) {
    NSInteger wslot = (NSInteger)lround(weight - 1.0);
    if (wslot < 0) wslot = 0;
    if (wslot >= kTallTimeWeightSlotCount) wslot = kTallTimeWeightSlotCount - 1;
    return wslot;
}

// 按高度档 + 粗度档加载烘焙字体；size 为字号（固定放大后的值）。
static UIFont *talltime_bakedFontForSlot(NSInteger slot, NSInteger wslot, CGFloat size) {
    if (slot < 0) slot = 0;
    if (slot >= kTallTimeSlotCount) slot = kTallTimeSlotCount - 1;
    if (wslot < 0) wslot = 0;
    if (wslot >= kTallTimeWeightSlotCount) wslot = kTallTimeWeightSlotCount - 1;
    NSString *name = [NSString stringWithFormat:@"TallTimeH%ldW%ld", (long)slot, (long)wslot];
    UIFont *f = [UIFont fontWithName:name size:size];
    if (f) return f;
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    NSString *path = [dir stringByAppendingPathComponent:[name stringByAppendingString:@".otf"]];
    NSURL *url = [NSURL fileURLWithPath:path];
    NSArray *descs = (__bridge_transfer NSArray *)CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (descs.count) return [UIFont fontWithDescriptor:descs[0] size:size];
    return nil;
}

// v0.0.15：宽度烘进 CoreText 字形矩阵（只缩放 X，Y 保持 1）。这是 v0.0.11~v0.0.13
// 已验证唯一能在真正显示层 _UIAnimatingLabel 上生效的方式（attributedText 持有 CTFont，
// UIKit 按 fontName 重建也不会丢矩阵）。v0.0.14 改成 kid0 的 view.transform 后宽度失效
// ——kid0 在 SBUILegibilityLabel 内部、用户根本看不到，显示层 _UIAnimatingLabel 的
// tx 全程恒为 1.00。高度问题不再靠"去掉矩阵"回避，而是在 applyAnimatingLabel 里用
// NSBaselineOffsetAttributeName + 固定行高精确抵消矩阵带来的 ascent 漂移。
static UIFont *talltime_horizontallyScaledFont(UIFont *font, CGFloat scaleX) {
    if (!font || fabs(scaleX - 1.0) < 0.001) return font;
    CTFontRef ct = (__bridge CTFontRef)font;
    CGFontRef gf = CTFontCopyGraphicsFont(ct, NULL);
    if (!gf) return font;
    CGAffineTransform m = CGAffineTransformMakeScale(scaleX, 1.0);
    CTFontRef scaled = CTFontCreateWithGraphicsFont(gf, CTFontGetSize(ct), &m, NULL);
    CGFontRelease(gf);
    if (!scaled) return font;
    return (__bridge_transfer UIFont *)scaled;
}

static UIFont *talltime_fontBySlot(UIFont *base, NSInteger slot, NSInteger wslot,
                                   CGFloat targetSize, CGFloat charWidth) {
    if (!base) return nil;
    UIFont *baked = talltime_bakedFontForSlot(slot, wslot, targetSize);
    if (!baked) return base;

    UIFont *finalFont = talltime_horizontallyScaledFont(baked, charWidth);
    if (!finalFont) finalFont = baked;

    if (!talltime_fontDiagnosed) {
        talltime_fontDiagnosed = YES;
        talltime_log([NSString stringWithFormat:
            @"[TT][BAKE] sys=%@ baseSize=%.1f -> slot=%ld wslot=%ld font=%@ size=%.1f (target=%.1f) width=%.2f final=%@ asc=%.1f/%.1f",
            base.fontName ?: @"(nil)", base.pointSize, (long)slot, (long)wslot,
            baked.fontName ?: @"(nil)", baked.pointSize, targetSize, charWidth,
            finalFont.fontName ?: @"(nil)", baked.ascender, finalFont.ascender]);
    }
    return finalFont;
}

// ============================================================================
// v0.0.11 关键突破 —— 屏幕真正显示锁屏时间的是 _UIAnimatingLabel（CSProminentTimeView），
// 不是我们一直在改的 SBUILegibilityLabel（SBFLockScreenDateView）。
// TallTime(10).log 铁证：宽度滑块 0.99->1.31->0.92 时 SBUILegibilityLabel 宽度
// 357->468->298 跟着变，但 _UIAnimatingLabel 始终 261/236 纹丝不动 —— 用户看到的
// 正是后者，所以前 10 版"无任何变化"。
//
// 为什么高度/粗度生效、宽度不生效：
//   高度(HGHT 轴)、粗度(wght 轴)烘焙进了字形本身，UIKit 按 fontName 重建字体也保留；
//   宽度用的是运行时 CoreText matrix，走 l.font = 属性时 UIKit 按 fontName 重建字体
//   把 matrix 丢了。SBUILegibilityLabel 走 KVC 设 ivar 才保住矩阵（但它不显示）。
//
// 正解：宽度必须通过 attributedText 的 NSFontAttributeName 设置（CoreText 矩阵保留），
// 同时把前景色 alpha 强制为 1、去阴影 —— 消除"半透明数字叠壁纸"造成的上下色差。
// ============================================================================
static void talltime_applyAnimatingLabel(UILabel *l, NSInteger slot, NSInteger wslot,
                                         CGFloat targetSize, CGFloat charWidth) {
    if (!l) return;
    NSString *text = l.attributedText.length ? l.attributedText.string : l.text;
    if (!text.length) return;

    UIFont *base = nil;
    if (l.attributedText.length) {
        NSDictionary *attrs = [l.attributedText attributesAtIndex:0 effectiveRange:NULL];
        id f = attrs[NSFontAttributeName];
        if ([f isKindOfClass:[UIFont class]]) base = f;
    }
    if (!base) base = l.font;
    UIFont *finalFont = talltime_fontBySlot(base, slot, wslot, targetSize, charWidth);
    if (!finalFont) finalFont = base;

    // 前景色：保留原色相（动态 labelColor 会在浅/深壁纸自适应），alpha 强制 1 消除透视。
    UIColor *fg = l.textColor;
    if (!fg && l.attributedText.length) {
        id c = [l.attributedText attributesAtIndex:0 effectiveRange:NULL][NSForegroundColorAttributeName];
        if ([c isKindOfClass:[UIColor class]]) fg = c;
    }
    if (!fg) fg = [UIColor whiteColor];
    UIColor *opaqueFg = talltime_staticOpaqueColor(fg);

    // v0.0.15 高度锁定：宽度矩阵的 X 缩放会连带改变 CTFont 的 ascent/leading，
    // 使字形基线上移/下移 → 视觉上"调宽度高度变化"。用纯烘焙字体（不含矩阵）
    // 的 ascender 与 lineHeight 作基准，通过 baselineOffset + 固定行高把布局
    // 精确拉回，字形 X 方向照常拉伸，Y 方向纹丝不动。
    UIFont *plainFont = talltime_bakedFontForSlot(slot, wslot, targetSize);
    CGFloat baselineOffset = plainFont ? (plainFont.ascender - finalFont.ascender) : 0.0;
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    if (plainFont) {
        para.minimumLineHeight = plainFont.lineHeight;
        para.maximumLineHeight = plainFont.lineHeight;
    }

    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    attrs[NSFontAttributeName] = finalFont;
    attrs[NSForegroundColorAttributeName] = opaqueFg;
    attrs[NSBaselineOffsetAttributeName] = @(baselineOffset);
    attrs[NSParagraphStyleAttributeName] = para;
    NSAttributedString *newAttr = [[NSAttributedString alloc] initWithString:text attributes:attrs];

    talltime_applyDepth++;
    l.attributedText = newAttr;   // 走富文本，CoreText 矩阵保留；不碰 l.font
    l.textColor = opaqueFg;       // 双保险：textColor 也钉死静态白，杜绝 labelColor 自适应
    l.alpha = 1.0;
    l.layer.opacity = 1.0;
    talltime_applyDepth--;

    // v0.0.15 变灰根治：真正显示层是 _UIAnimatingLabel（CSProminentTimeView）。
    // v0.0.14 只清了 SBUILegibilityLabel 子树，显示层的 colorFilter 从未清除，
    // 导致数字压到浅色帽子时被 legibility 引擎染灰。这里清 label 自身 + 父链
    // （至 CSProminentTimeView）的全部滤镜，并强制合成模式为 normal。
    UIView *chain = (UIView *)l;
    NSInteger guard = 0;
    while (chain && guard++ < 5) {
        @try {
            chain.layer.filters = nil;
            chain.layer.compositingFilter = nil;
            chain.layer.backgroundFilters = nil;
            chain.layer.opacity = 1.0;
        } @catch (NSException *e) {}
        chain = chain.superview;
    }

    // 一次性 dump 真正显示链的子视图与滤镜，便于下版定位任何残留变灰来源。
    if (!talltime_displayDumped) {
        talltime_displayDumped = YES;
        UIView *pv = (UIView *)l;
        NSInteger dg = 0;
        while (pv && dg++ < 3) {
            talltime_log([NSString stringWithFormat:
                @"[TT][DSP] depth=%ld cls=%@ subs=%lu filters=%@ comp=%@ opacity=%.2f",
                (long)(dg - 1), NSStringFromClass([pv class]),
                (unsigned long)pv.subviews.count,
                pv.layer.filters ? @"YES" : @"nil",
                pv.layer.compositingFilter ?: @"nil", pv.layer.opacity]);
            for (UIView *skid in pv.subviews) {
                talltime_log([NSString stringWithFormat:
                    @"[TT][DSP]   kid=%@ hid=%d filters=%@ comp=%@ frame=%@",
                    NSStringFromClass([skid class]), skid.hidden,
                    skid.layer.filters ? @"YES" : @"nil",
                    skid.layer.compositingFilter ?: @"nil",
                    NSStringFromCGRect(skid.frame)]);
            }
            pv = pv.superview;
        }
    }

    if (!talltime_animDumped) {
        talltime_animDumped = YES;
        talltime_log([NSString stringWithFormat:
            @"[TT][ANIM] font=%@ fg=%@ alpha=%.2f text=%@ bounds=%@ tx=%.2f baseOff=%.1f plainAsc=%.1f finAsc=%.1f",
            finalFont.fontName ?: @"nil", fg ?: @"nil",
            [opaqueFg isKindOfClass:[UIColor class]] ? CGColorGetAlpha(opaqueFg.CGColor) : -1,
            text, NSStringFromCGRect(l.bounds), l.transform.a,
            baselineOffset, plainFont.ascender, finalFont.ascender]);
    }
}

static NSAttributedString *talltime_attributedBySlot(NSAttributedString *attr, NSInteger slot,
                                                     NSInteger wslot, CGFloat targetSize,
                                                     CGFloat charWidth, BOOL *changed) {
    if (!attr || attr.length == 0) return attr;
    NSMutableAttributedString *m = [attr mutableCopy];
    __block BOOL did = NO;
    [m enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, m.length) options:0
               usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (![value isKindOfClass:[UIFont class]]) return;
        UIFont *font = (UIFont *)value;
        UIFont *newFont = talltime_fontBySlot(font, slot, wslot, targetSize, charWidth);
        if (newFont && ![newFont isEqual:font]) {
            [m addAttribute:NSFontAttributeName value:newFont range:range];
            did = YES;
        }
    }];
    if (changed) *changed = did;
    return did ? m : attr;
}

// v0.0.9 分界线根治：
// DUMP4 实证 SBUILegibilityLabel 内部有两层子视图：
//   kid0 = 隐藏的 UILabel (font=.SFSoftTime-Semibold, attrLen=5) —— 这是 legibility 层用的字体源
//   kid1 = SBUILegibilityView —— 真正绘制到屏幕的层，内部用"主文字层 + legibility 阴影层"双绘制
// 外层 label 的 font/attributedText 我们已经换成烘焙字体，但 kid0 这个隐藏源还是系统字体，
// 导致 SBUILegibilityView 用它画出的一层是原字体高度、另一层是烘焙字体高度，基线对齐后
// 出现上浅下深的水平分界线。
// 解法：递归把 label 整棵子视图树里所有持有 font/attributedText 的对象（含隐藏的 kid0）
// 全部换成同一套烘焙字体 + 宽度矩阵，让两层字体一致，分界线自然消失。
static void talltime_unifyChildFonts(UIView *view, NSInteger slot, NSInteger wslot,
                                     CGFloat targetSize, CGFloat charWidth, NSInteger depth) {
    if (!view || depth > 4) return;
    for (UIView *kid in view.subviews) {
        talltime_applyDepth++;
        @try {
            // 有 attributedText 的就替换其中的字体
            if ([kid respondsToSelector:@selector(attributedText)]) {
                NSAttributedString *ka = [kid valueForKey:@"attributedText"];
                if (ka.length) {
                    BOOL kch = NO;
                    NSAttributedString *knew = talltime_attributedBySlot(ka, slot, wslot, targetSize, charWidth, &kch);
                    if (kch) [kid setValue:knew forKey:@"attributedText"];
                }
            }
            // 有 font 的直接替换（含隐藏的 kid0 测量标签）
            if ([kid respondsToSelector:@selector(font)]) {
                UIFont *kf = [kid valueForKey:@"font"];
                if (kf) {
                    UIFont *knew = talltime_fontBySlot(kf, slot, wslot, targetSize, charWidth);
                    if (knew && ![knew isEqual:kf]) [kid setValue:knew forKey:@"font"];
                }
            }
        } @catch (NSException *e) {}
        talltime_applyDepth--;

        if (!talltime_kidDumped) {
            talltime_kidDumped = YES;
            NSString *kfont = @"-";
            if ([kid respondsToSelector:@selector(font)]) {
                @try { UIFont *f = [kid valueForKey:@"font"]; kfont = f.fontName ?: @"nilFont"; } @catch (NSException *e) {}
            }
            talltime_log([NSString stringWithFormat:@"[TT][KIDFIX] kid=%@ hidden=%d fontAfter=%@",
                          NSStringFromClass([kid class]), kid.hidden, kfont]);
        }
        // 递归一层，覆盖 SBUILegibilityView 可能持有的更深层 label
        talltime_unifyChildFonts(kid, slot, wslot, targetSize, charWidth, depth + 1);
    }
}

// 一次性结构诊断：dump 首次命中时 label 的分层/遮罩/属性分段，定位水平分界线根因。
// 只跑一次，日志里 [TT][DUMP*] 前缀。
static void talltime_dumpStructure(UIView *label) {
    if (talltime_structureDumped) return;
    talltime_structureDumped = YES;

    // 1) attributedText 各 run 的颜色/阴影/字体分段（用 KVC 兼容 SBUILegibilityLabel 等非 UILabel 类）
    NSAttributedString *attr = nil;
    if ([label isKindOfClass:[UILabel class]]) {
        attr = ((UILabel *)label).attributedText;
    } else if ([label respondsToSelector:@selector(attributedText)]) {
        @try { attr = [label valueForKey:@"attributedText"]; } @catch (NSException *e) {}
    }
    talltime_log([NSString stringWithFormat:@"[TT][DUMP1] class=%@ attrLen=%lu",
                  NSStringFromClass([label class]), (unsigned long)attr.length]);
    [attr enumerateAttributesInRange:NSMakeRange(0, attr.length) options:0
                          usingBlock:^(NSDictionary *attrs, NSRange range, BOOL *stop) {
        id fg = attrs[NSForegroundColorAttributeName];
        id sh = attrs[NSShadowAttributeName];
        UIFont *fn = attrs[NSFontAttributeName];
        talltime_log([NSString stringWithFormat:
            @"[TT][DUMP1] run{%lu,%lu} fg=%@ shadow=%@ font=%@",
            (unsigned long)range.location, (unsigned long)range.length,
            fg ?: @"nil", sh ?: @"nil", fn.fontName ?: @"nil"]);
    }];

    // 4) label 自身 subviews（SBUILegibilityLabel 内部常有前景/阴影两层 label）
    NSArray *kids = label.subviews;
    talltime_log([NSString stringWithFormat:@"[TT][DUMP4] subviews=%lu", (unsigned long)kids.count]);
    for (NSUInteger i = 0; i < kids.count && i < 10; i++) {
        UIView *kid = kids[i];
        NSString *kfont = @"-";
        if ([kid respondsToSelector:@selector(font)]) {
            @try { UIFont *f = [kid valueForKey:@"font"]; kfont = f.fontName ?: @"nilFont"; } @catch (NSException *e) {}
        }
        NSInteger kAttrLen = -1;
        if ([kid respondsToSelector:@selector(attributedText)]) {
            @try { NSAttributedString *ka = [kid valueForKey:@"attributedText"]; kAttrLen = (NSInteger)ka.length; } @catch (NSException *e) {}
        }
        talltime_log([NSString stringWithFormat:@"[TT][DUMP4] kid%lu=%@ frame=%@ font=%@ attrLen=%ld hidden=%d alpha=%.2f",
                      (unsigned long)i, NSStringFromClass([kid class]), NSStringFromCGRect(kid.frame),
                      kfont, (long)kAttrLen, kid.hidden, kid.alpha]);
    }

    // 2) layer.mask / sublayers / contents
    CALayer *layer = label.layer;
    talltime_log([NSString stringWithFormat:
        @"[TT][DUMP2] layer=%@ mask=%@ maskFrame=%@ contents=%@ masksToBounds=%d",
        NSStringFromClass([layer class]),
        layer.mask ? NSStringFromClass([layer.mask class]) : @"nil",
        layer.mask ? NSStringFromCGRect(layer.mask.frame) : @"nil",
        layer.contents ? @"YES" : @"nil", layer.masksToBounds]);
    NSArray *subs = layer.sublayers;
    talltime_log([NSString stringWithFormat:@"[TT][DUMP2] sublayers=%lu",
                  (unsigned long)subs.count]);
    for (NSUInteger i = 0; i < subs.count && i < 8; i++) {
        CALayer *sl = subs[i];
        talltime_log([NSString stringWithFormat:@"[TT][DUMP2] sub[%lu]=%@ frame=%@ contents=%@",
                      (unsigned long)i, NSStringFromClass([sl class]),
                      NSStringFromCGRect(sl.frame), sl.contents ? @"YES" : @"nil"]);
    }

    // 3) 父视图链（分界线可能来自上层 gradient view）
    UIView *cur = label.superview;
    NSInteger guard = 0;
    while (cur && guard++ < 5) {
        talltime_log([NSString stringWithFormat:@"[TT][DUMP3] super%ld=%@ frame=%@ subviews=%lu",
                      (long)guard, NSStringFromClass([cur class]),
                      NSStringFromCGRect(cur.frame), (unsigned long)cur.subviews.count]);
        cur = cur.superview;
    }
}

// ============================================================================
// v0.0.10 分界线根治（真正画字的层）：
// TallTime(9).log 铁证：
//   DUMP1 attrLen=0        → 外层 SBUILegibilityLabel 自己没有文字
//   DUMP4 kid0=UILabel hidden=1 attrLen=5 → 持有真实文字，但被系统隐藏
//   DUMP4 kid1=SBUILegibilityView hidden=0 font=- attrLen=-1 → 真正画字的自绘层
// 之前 v0.0.5~v0.0.9 全在改 font/attributedText，对自绘的 SBUILegibilityView
// 完全无效；v0.0.9 甚至改的是隐藏的 kid0，屏幕上看不见 → "无任何变化"。
//
// 截图现象：上半浅绿半透明、下半深绿实心、水平分界——这是 SBUILegibilityView
// 的"易读性"(legibility) 机制：按文字所在位置的壁纸明暗，把文字分两段着色 +
// 半透明叠加保证可读。字体拉高约 4 倍后数字跨过壁纸明暗交界，分界线暴露。
//
// 修法（多管齐下，只针对颜色，不碰已经生效的字体/高度/宽度/位置）：
//   ①SBUILegibilityLabel 的 strength=0 关闭易读性阴影层（双层着色的根源）。
//   ②遍历整棵子树，把所有 label 的前景色 alpha 强制为 1（消除半透明叠壁纸）。
//   ③清掉 NSShadowAttributeName（易读性阴影的文字级残留）。
//   ④一次性 dump SBUILegibilityView 的全部 ivar + 方法，若仍有问题下版精准修。
// 低耗电：只在命中 label 时同步执行，无定时器/轮询；dump 只跑一次。
// ============================================================================
static BOOL talltime_legibilityDumpDone = NO;

static void talltime_dumpLegibilityView(UIView *view) {
    if (talltime_legibilityDumpDone) return;
    talltime_legibilityDumpDone = YES;

    Class cls = object_getClass(view);
    talltime_log([NSString stringWithFormat:@"[TT][LEG] cls=%@ super=%@",
                  NSStringFromClass(cls),
                  class_getSuperclass(cls) ? NSStringFromClass(class_getSuperclass(cls)) : @"nil"]);

    // ivar 列表 + 值（UIColor/CGFloat/ BOOL 常见）
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    for (unsigned int i = 0; i < count && i < 40; i++) {
        const char *name = ivar_getName(ivars[i]);
        const char *type = ivar_getTypeEncoding(ivars[i]);
        NSString *valDesc = @"-";
        @try {
            if (type && type[0] == '@') {
                id v = object_getIvar(view, ivars[i]);
                if ([v isKindOfClass:[NSString class]]) {
                    valDesc = [NSString stringWithFormat:@"\"%@\"", [v length] > 30 ? [[v substringToIndex:30] stringByAppendingString:@"..."] : v];
                } else if ([v isKindOfClass:[UIColor class]]) {
                    CGFloat r=0,g=0,b=0,a=0;
                    [(UIColor *)v getRed:&r green:&g blue:&b alpha:&a];
                    valDesc = [NSString stringWithFormat:@"UIColor(%.2f,%.2f,%.2f,%.2f)", r,g,b,a];
                } else if (v) {
                    valDesc = NSStringFromClass([v class]);
                }
            } else if (type && (type[0] == 'd' || type[0] == 'f')) {
                // 基本数值 ivar：用 offset + memcpy 读取，避免 object_getIvar 误用。
                char *base = (char *)(__bridge void *)view;
                double d = 0.0;
                memcpy(&d, base + ivar_getOffset(ivars[i]), sizeof(double));
                valDesc = [NSString stringWithFormat:@"%.3f", d];
            }
        } @catch (NSException *e) { valDesc = @"EXC"; }
        talltime_log([NSString stringWithFormat:@"[TT][LEG] ivar %s : %s = %@", name, type ?: "?", valDesc]);
    }
    if (ivars) free(ivars);

    // 方法列表（找绘制/着色入口，供下版精准 hook）
    unsigned int mcount = 0;
    Method *methods = class_copyMethodList(cls, &mcount);
    NSMutableString *names = [NSMutableString string];
    for (unsigned int i = 0; i < mcount && i < 60; i++) {
        [names appendFormat:@"%s ", sel_getName(method_getName(methods[i]))];
    }
    if (methods) free(methods);
    talltime_log([NSString stringWithFormat:@"[TT][LEG] methods=%@", names]);
}

// ============================================================================
// v0.0.13 变灰根治：
// TallTime(12).log REVEAL 行铁证：
//   srcColor=<UIDynamicModifiedColor alpha=1 baseColor=UIDynamicCatalogSystemColor
//             name=labelColor>
// 这是 iOS 动态系统色 labelColor：它的 RGB 会随「文字背后的局部壁纸明暗」、
// 由 legibility 引擎实时切换（深林背景偏亮、浅色帽子背景转灰），且
// colorWithAlphaComponent:1.0 对它【无效】——返回的仍是动态色包装，绘制时
// 照样按背景 resolve，所以 v0.0.10~v0.0.12 强制不透明后数字压到帽子上仍变灰。
//
// 正解：先把动态色按当前 trait resolve 成静态色，再从 CGColor 重建纯静态
// UIColor（彻底剥离 UIDynamicModifiedColor 的动态解析能力），alpha 锁 1。
// 这样颜色恒定，不再随壁纸明暗变灰。
// ============================================================================
static UIColor *talltime_staticOpaqueColor(UIColor *color) {
    if (!color) return [UIColor whiteColor];
    UIColor *resolved = color;
    if ([color respondsToSelector:@selector(resolvedColorWithTraitCollection:)]) {
        @try {
            UITraitCollection *tc = [UITraitCollection currentTraitCollection];
            UIColor *r = [color resolvedColorWithTraitCollection:tc];
            if (r) resolved = r;
        } @catch (NSException *e) {}
    }
    CGColorRef cg = resolved.CGColor;
    UIColor *plain = [UIColor colorWithCGColor:cg];
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([plain getRed:&r green:&g blue:&b alpha:&a]) {
        return [UIColor colorWithRed:r green:g blue:b alpha:1.0];
    }
    CGFloat w = 0;
    if ([plain getWhite:&w alpha:&a]) {
        return [UIColor colorWithWhite:w alpha:1.0];
    }
    return [plain colorWithAlphaComponent:1.0];
}

// 把 attributedString 里所有文字颜色强制为静态不透明色，并移除文字级阴影。
static NSAttributedString *talltime_opaqueAttributed(NSAttributedString *attr) {
    if (!attr || attr.length == 0) return attr;
    NSMutableAttributedString *m = [attr mutableCopy];
    __block BOOL did = NO;
    [m enumerateAttribute:NSForegroundColorAttributeName inRange:NSMakeRange(0, m.length) options:0
               usingBlock:^(id value, NSRange range, BOOL *stop) {
        if ([value isKindOfClass:[UIColor class]]) {
            UIColor *opaque = talltime_staticOpaqueColor(value);
            [m addAttribute:NSForegroundColorAttributeName value:opaque range:range];
            did = YES;
        }
    }];
    [m removeAttribute:NSShadowAttributeName range:NSMakeRange(0, m.length)];
    return did ? m : attr;
}

// v0.0.14 变灰根治：SBUILegibilityView 的 colorFilter 按壁纸明暗给文字分段着色
// （LEG 日志证实 _usesColorFilters / drawingColor / _updateFilters）。即使把它
// hidden，layer 上残留的 filters/compositingFilter 仍会让叠在浅色帽子上的字变灰。
// 递归清掉整棵子树 CALayer 的滤镜，并把 UIView 的 layer 设为不透明。
static void talltime_clearFilters(UIView *view, NSInteger depth) {
    if (!view || depth > 5) return;
    @try {
        CALayer *ly = view.layer;
        ly.filters = nil;
        ly.compositingFilter = nil;
        ly.backgroundFilters = nil;
        ly.opacity = 1.0;
    } @catch (NSException *e) {}
    for (UIView *kid in view.subviews) talltime_clearFilters(kid, depth + 1);
}

// 釜底抽薪：把自绘的 SBUILegibilityView 藏掉，改为显示持有真实文字的 kid0
// （普通 UILabel，字体已被 v0.0.9 换成烘焙字体），用单层不透明文字绘制，
// 彻底绕开易读性双层着色体系——这是分界线唯一根治方式。
static void talltime_flattenLegibility(UIView *label) {
    UIView *legView = nil;
    UILabel *textSource = nil;
    for (UIView *kid in label.subviews) {
        NSString *cls = NSStringFromClass([kid class]) ?: @"";
        if ([cls isEqualToString:@"SBUILegibilityView"]) legView = kid;
        // kid0：持有真实文字的隐藏 UILabel（attrLen>0）
        if ([kid isKindOfClass:[UILabel class]] && ((UILabel *)kid).attributedText.length) {
            textSource = (UILabel *)kid;
        }
    }

    // ① 关闭易读性阴影层
    if ([label respondsToSelector:@selector(setStrength:)]) {
        @try { ((void (*)(id, SEL, double))objc_msgSend)(label, @selector(setStrength:), 0.0); } @catch (NSException *e) {}
    }
    if (legView && [legView respondsToSelector:@selector(setStrength:)]) {
        @try { ((void (*)(id, SEL, double))objc_msgSend)(legView, @selector(setStrength:), 0.0); } @catch (NSException *e) {}
    }
    // ①b 外层 SBUILegibilityLabel（非 UILabel）是 UIView，自绘层从它读颜色。
    // KVC 把所有可能的颜色 ivar 强制不透明，作为文字源方案失败时的兜底。
    NSArray *colorKeys = @[@"textColor", @"_textColor", @"color", @"_color",
                           @"foregroundColor", @"_foregroundColor"];
    for (NSString *key in colorKeys) {
        @try {
            id v = [label valueForKey:key];
            if ([v isKindOfClass:[UIColor class]]) {
                [label setValue:talltime_staticOpaqueColor(v) forKey:key];
            }
        } @catch (NSException *e) {}
    }

    // ②③ 文字源强制静态不透明、去阴影（v0.0.13：动态 labelColor 会随壁纸变灰，
    //     colorWithAlphaComponent:1 无效，必须 resolve 后重建纯静态色）。
    if (textSource) {
        NSAttributedString *op = talltime_opaqueAttributed(textSource.attributedText);
        if (op != textSource.attributedText) textSource.attributedText = op;
        if (textSource.textColor) textSource.textColor = talltime_staticOpaqueColor(textSource.textColor);
    }

    // ④ 藏自绘层 + 显示文字源（只在同时找到两层时）
    // v0.0.13：frame 同步移到 applyToLabel 撑高之后再统一做（见下方
    // talltime_syncRevealFrame），避免这里拿到系统未撑高的旧 bounds(442) 导致
    // 高度在 442↔449 之间跳动。这里只负责藏/显 + 幂等标记 + log。
    // v0.0.14：每帧强制 legView.hidden=YES（系统 layout 会重置），并清滤镜。
    if (legView && textSource) {
        // 清掉整棵子树的 colorFilter/compositingFilter —— 变灰的真正来源
        talltime_clearFilters(label, 0);
        // 打标记，setHidden: hook 会强制此层永远 hidden（对抗系统任意时机重置）
        objc_setAssociatedObject(legView, &kTallTimeLegKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!legView.hidden) legView.hidden = YES;
        if (textSource.hidden || !textSource.alpha) {
            textSource.hidden = NO;
            textSource.alpha = 1.0;
        }
        BOOL firstReveal = ![objc_getAssociatedObject(textSource, &kTallTimeRevealedKey) boolValue];
        if (firstReveal) {
            objc_setAssociatedObject(textSource, &kTallTimeRevealedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        textSource.clipsToBounds = NO;
        talltime_log([NSString stringWithFormat:
            @"[TT][REVEAL] legHidden=%d srcClass=%@ srcHidden=%d srcFrame=%@ srcColor=%@ attrLen=%lu",
            legView.hidden, NSStringFromClass([textSource class]), textSource.hidden,
            NSStringFromCGRect(textSource.frame), textSource.textColor ?: @"nil",
            (unsigned long)textSource.attributedText.length]);
    }

    // ⑤ 一次性 dump 自绘层结构，便于下版若仍有残留时精准 hook
    if (legView) talltime_dumpLegibilityView(legView);
}

// v0.0.13 高度稳定：在 applyToLabel 撑高 frame 之后调用，把被 reveal 的 kid0
// 文字源 frame 统一同步到 label 的最终 bounds。之前同步发生在撑高之前，
// 拿到系统未撑高的 442pt vs 撑高后的 449pt，导致 srcFrame 高度在两者间跳动，
// 视觉上"调宽度/每次点亮高度都在变"。现在每轮都用最终高度，恒定。
static void talltime_syncRevealFrame(UIView *label, CGFloat charWidth) {
    (void)charWidth;  // v0.0.15：宽度已回到字体矩阵，kid0 不再套 transform
    for (UIView *kid in label.subviews) {
        if (![objc_getAssociatedObject(kid, &kTallTimeRevealedKey) boolValue]) continue;
        // v0.0.15：transform 恒为 Identity。宽度烘进字形（字体矩阵），
        // 这里只把 kid0 几何同步到 label 最终 bounds，绝不再写 scaleX，
        // 避免与字体矩阵双重缩放、也避免 frame 外接矩形反推 bounds。
        kid.transform = CGAffineTransformIdentity;
        CGSize s = label.bounds.size;
        kid.bounds = CGRectMake(0, 0, s.width, s.height);
        kid.center = CGPointMake(s.width / 2.0, s.height / 2.0);
    }
}

// 核心：把目标 label 的字体替换为当前高度/粗度档位的烘焙字体
static void talltime_applyToLabel(UIView *label, NSString *where) {
    if (!label || talltime_applyDepth > 0) return;
    if (![[TallTimeConfig talltime_shared] talltime_isEnabled]) return;
    if (talltime_isEditingPoster(label)) return;

    CGFloat scale = talltime_currentScale();
    CGFloat weight = talltime_currentWeight();
    NSInteger slot = talltime_slotForScale(scale);
    NSInteger wslot = talltime_weightSlot(weight);

    // 锁定原始系统字号，之后所有放大都基于它，避免 layout 反复触发越放越大。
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
        objc_setAssociatedObject(label, &kTallTimeOriginalOriginYKey, @(label.frame.origin.y),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // 首次命中、字体尚未被替换时 dump 原始分层结构（定位水平分界线根因）
        talltime_dumpStructure(label);
    }
    CGFloat targetSize = systemSize * kTallTimeFontScale;

    // v0.0.8：宽度已从 view.transform 改为字形矩阵（见 talltime_fontBySlot）。
    // transform 必须保持 identity —— 否则 UIKit 会把 frame 当外接矩形反推 bounds，
    // 而且锁屏动画会用 presentation layer 覆盖 transform，视觉宽度根本不生效。
    if (!CGAffineTransformIsIdentity(label.transform)) {
        label.transform = CGAffineTransformIdentity;
    }

    CGFloat charWidth = talltime_currentCharWidth();

    talltime_applyDepth++;

    if ([label isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)label;
        NSAttributedString *attr = l.attributedText;
        if (attr.length) {
            BOOL changed = NO;
            NSAttributedString *newAttr = talltime_attributedBySlot(attr, slot, wslot, targetSize, charWidth, &changed);
            if (changed) {
                l.attributedText = newAttr;
            } else if (l.font) {
                UIFont *f = talltime_fontBySlot(l.font, slot, wslot, targetSize, charWidth);
                if (f && ![f isEqual:l.font]) l.font = f;
            }
        } else if (l.font) {
            UIFont *f = talltime_fontBySlot(l.font, slot, wslot, targetSize, charWidth);
            if (f && ![f isEqual:l.font]) l.font = f;
        }
    } else if ([label respondsToSelector:@selector(font)]) {
        @try {
            UIFont *base = [label valueForKey:@"font"];
            UIFont *f = talltime_fontBySlot(base, slot, wslot, targetSize, charWidth);
            if (f && ![f isEqual:base]) [label setValue:f forKey:@"font"];
        } @catch (NSException *e) {}
    }

    talltime_applyDepth--;

    // v0.0.11：屏幕真正显示的时间层是 _UIAnimatingLabel。宽度矩阵必须走
    // attributedText（UILabel 的 font 属性会按 fontName 重建字体、丢掉矩阵），
    // 同时强制不透明前景色消除半透明叠壁纸的上下色差。
    if ([NSStringFromClass([label class]) isEqualToString:@"_UIAnimatingLabel"] &&
        [label isKindOfClass:[UILabel class]]) {
        objc_setAssociatedObject(label, &kTallTimeAnimKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_applyAnimatingLabel((UILabel *)label, slot, wslot, targetSize, charWidth);
    }

    // v0.0.9：统一整棵子视图树的字体（含 SBUILegibilityLabel 内部隐藏的 kid0 测量标签
    // 和 SBUILegibilityView 内的绘制层），消除因两层字体不一致导致的水平分界线。
    talltime_unifyChildFonts(label, slot, wslot, targetSize, charWidth, 0);

    // v0.0.10：关闭真正画字层(SBUILegibilityView)的易读性双层着色 + 强制文字不透明。
    // 这是分界线（上浅下深）的真正根源，字体层面的修改对它无效。
    talltime_flattenLegibility(label);

    // 系统 layout 把 label frame 锁在固定值，字形放大后超出 bounds 不绘制。
    // 在 %orig 之后按字体真实 lineHeight 撑大 frame；改 frame 不触发 layoutSubviews。
    // v0.0.12 关键解耦：测高度必须用【不含宽度矩阵】的纯烘焙字体。
    // 之前用 label.font（已含 scaleX 宽度矩阵），CoreText 的 matrix 会连带改变
    // ascent/descent/lineHeight —— 宽度滑块一动，lineHeight 跟着变，撑出来的
    // frame 高度也跟着变，于是视觉上"调宽度时数字高度也变了"。
    // 数字实际高度由 HGHT 烘焙字形决定，与宽度矩阵无关，这里只取纯字体的行高。
    UIFont *measureFont = talltime_bakedFontForSlot(slot, wslot, targetSize);
    if (measureFont) {
        CGFloat neededH = ceil(measureFont.lineHeight) + 6.0;
        CGRect f = label.frame;
        if (f.size.height < neededH) {
            f.size.height = neededH;
            label.frame = f;
        }
    }
    // v0.0.14：撑高完成后同步 kid0 几何 + 应用宽度 scaleX（transform 只缩放 X，
    // 不碰 Y → 高度恒定；字体已不再含宽度矩阵 → 不再牵连 ascent/descent）。
    talltime_syncRevealFrame(label, charWidth);
    label.clipsToBounds = NO;
    UIView *parent = label.superview;
    if (parent) parent.clipsToBounds = NO;

    // 位置：以首次记录的系统原始 y 为基准 + topOffset（已验证可用，保持不变）。
    // 此时 transform 仍是 identity，frame 是真实 bounds，写 frame 不会被反推。
    CGFloat topOffset = talltime_currentTopOffset();
    NSNumber *savedY = objc_getAssociatedObject(label, &kTallTimeOriginalOriginYKey);
    CGFloat baseY = savedY ? [savedY doubleValue] : label.frame.origin.y;
    CGRect nf = label.frame;
    nf.origin.y = baseY + topOffset;
    label.frame = nf;

    // v0.0.8：宽度已烘进字形，这里 transform 保持 identity，绝不再写 scaleX。
    // 锁屏动画（_UIAnimatingLabel / SBUILegibilityLabel 的 presentation layer）会
    // 在渲染帧覆盖 view.transform，所以任何 view 级 transform 都不可靠。

    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_log([NSString stringWithFormat:
        @"[TT][SLOT] label=%@ slot=%ld wslot=%ld scale=%.2f weight=%.2f width=%.2f top=%.0f tx=%.2f bounds=%@ frame=%@ via=%@",
        NSStringFromClass([label class]), (long)slot, (long)wslot, scale, weight, charWidth, topOffset,
        label.transform.a, NSStringFromCGRect(label.bounds), NSStringFromCGRect(label.frame), where]);
}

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
// 让休眠/点亮时高度恒定。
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

// v0.0.11：系统动画用 setText: 刷新时间（会清空 attributedText），拦截后立即重设。
- (void)setText:(NSString *)text {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    if (talltime_applyDepth > 0) return;
    talltime_applyToLabel((UIView *)self, @"AnimatingLabel.setText");
}

%end

%hook SBUILegibilityLabel

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"Legibility.setFont");
}

%end

// v0.0.14 变灰根治：系统会在 layout/动画任意时机把自绘 legibility 层设回
// hidden=NO，它带着按壁纸明暗着色的 colorFilter，叠在浅色帽子上就把字染灰。
// 对我们标记过的实例强制 setHidden:YES，让它彻底不参与合成。
%hook SBUILegibilityView

- (void)setHidden:(BOOL)hidden {
    if ([objc_getAssociatedObject(self, &kTallTimeLegKey) boolValue]) {
        %orig(YES);
        return;
    }
    %orig(hidden);
}

%end

%ctor {
    @autoreleasepool {
        [TallTimeConfig talltime_shared];
        talltime_registerBakedFonts();
        talltime_log([NSString stringWithFormat:
            @"=== TallTime v%@ ctor pid=%d enabled=%d scale=%.2f slot=%ld weight=%.2f wslot=%ld width=%.2f top=%.0f ===",
            kTallTimeVersion, getpid(),
            [[TallTimeConfig talltime_shared] talltime_isEnabled],
            talltime_currentScale(), (long)talltime_slotForScale(talltime_currentScale()),
            talltime_currentWeight(), (long)talltime_weightSlot(talltime_currentWeight()),
            talltime_currentCharWidth(), talltime_currentTopOffset()]);
    }
}
