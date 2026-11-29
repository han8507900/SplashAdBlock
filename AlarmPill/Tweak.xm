#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

@interface SpringBoard : UIApplication
@end

// ============================================================================
// 隐藏睡眠闹钟胶囊 + 锁屏播放器卡片 · v13（播放器精确定位版 / v0.0.7）
//
// 闹钟胶囊 v9 已定版（事件驱动 swizzle、无常驻轮询、探测有上限、
// 扫描有额度、默认不写日志），本次一字未改。
//
// 播放器定位结论（来源 AxsHideAlarmPill-4.log / -5.log 全量视图树 + 用户截图）：
//   · 旧类名 LockPlayerContainerView 等【全部失效】（是旧 iOS 的、且用户曾装的
//     lockplayer 是第三方美化插件，现已删除，与本插件无关）。
//   · 截图那张音乐卡片 = iOS 系统原生 Now Playing，层级链（365x167）：
//       NCNotificationListCell
//         -> NCNotificationListSupplementaryHostingView
//           -> PLPlatterView              ← 卡片灰色圆角背景材质（PlatterKit）
//             -> PLPlatterCustomContentView
//               -> CSActivityItemContentView   ← ★活动卡片内容容器（CoverSheet）
//                 -> _UIScenePresentationView   ← 音乐 App 远程界面（封面/按钮/进度）
//   · CSActivityItemContentView 是 CoverSheet 专用于「活动卡片」的容器：普通通知
//     走 NCNotificationShortLookView / NCNotificationSeamlessContentView，不会
//     命中它 → 用它做目标可精准只干掉播放器卡片，不误伤真实通知。
//
// 本版手法：swizzle CSActivityItemContentView 的 setHidden:/didMoveToWindow:/
//   layoutSubviews（事件驱动，零轮询），命中时隐藏自身 + 沿 superview 链向上
//   找到 PLPlatterView 一并隐藏（去背景+内容整张卡片）。音频由媒体后端负责，
//   隐藏纯 UI 不影响播放。命中日志封顶 24 条，锁屏 dump 精简到 CoverSheet 树
//   （只记录目标节点/媒体链），确认后下一版定版关日志。
//
// 省电/内存纪律（定版时恢复）：诊断版临时开日志 + 一次性 dump；定版
//   AXS_DEBUG_LOG=0，关日志、删全部 dump 探针，回到 v9 闹钟定版架构。
//   常驻仅 Darwin 通知观察者；探测 1Hz 封顶 30 次自停；扫描额度 3 次；
//   class_copyMethodList 均配对 free。
// ============================================================================

// 诊断日志：0 = 定版（不写文件 + 启动清残留）；1 = 排查用
#define AXS_DEBUG_LOG 1

static NSString *const AxsLogPath = @"/var/mobile/Documents/AxsHideAlarmPill.log";

static dispatch_source_t AxsProbeTimer = nil;   // 仅等待懒加载类出现，装好或超限即停
static int AxsProbeAttempts = 0;
static NSInteger AxsScanBudget = 3;             // 兜底扫描额度（每进程最多 3 次）
static int AxsScanCount = 0;

// —— 闹钟胶囊：原始实现 + swizzle 标志（v9 定版逻辑，一字未改）——
static BOOL AxsSwizzled = NO;
static void (*AxsOrigSetHidden)(id, SEL, BOOL) = NULL;
static void (*AxsOrigDidMove)(id, SEL) = NULL;
static void (*AxsOrigLayout)(id, SEL) = NULL;

// —— 锁屏播放器：CSActivityItemContentView 原始实现 + swizzle 标志 ——
static BOOL AxsPlayerSwizzled = NO;
static void (*AxsPlayerOrigSetHidden)(id, SEL, BOOL) = NULL;
static void (*AxsPlayerOrigDidMove)(id, SEL) = NULL;
static void (*AxsPlayerOrigLayout)(id, SEL) = NULL;
static int  AxsPlayerHitCount = 0;              // 命中日志封顶

#if AXS_DEBUG_LOG
// 追加写：respring 不清空历史，多次操作合并到同一文件。
static void AxsLog(NSString *line) {
    NSString *s = [line stringByAppendingString:@"\n"];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:AxsLogPath];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[s dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } else {
        [s writeToFile:AxsLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}
#define AXS_LOG(...) AxsLog([NSString stringWithFormat:__VA_ARGS__])
#else
#define AXS_LOG(...) do {} while (0)
#endif

static void AxsForceHideView(UIView *v) {
    if (!v) return;
    if (!v.hidden) v.hidden = YES;
    if (v.alpha != 0.0) v.alpha = 0.0;
    if (v.userInteractionEnabled) v.userInteractionEnabled = NO;
}

// —— 闹钟胶囊 swizzle 实现（事件驱动，零轮询）——
static void AxsForcedSetHidden(id self, SEL _cmd, BOOL hidden) {
    if (AxsOrigSetHidden) AxsOrigSetHidden(self, _cmd, YES);
}
static void AxsForcedDidMove(id self, SEL _cmd) {
    if (AxsOrigDidMove) AxsOrigDidMove(self, _cmd);
    AxsForceHideView((UIView *)self);
}
static void AxsForcedLayout(id self, SEL _cmd) {
    if (AxsOrigLayout) AxsOrigLayout(self, _cmd);
    AxsForceHideView((UIView *)self);
}

// —— 锁屏播放器 swizzle 实现 ——
// 隐藏活动卡片自身 + 沿 superview 链找到 PLPlatterView（灰色圆角背景）一并隐藏，
// 去背景+内容整张卡片。限制深度 8 层，找到即停。
static void AxsHidePlayerCard(UIView *v) {
    AxsForceHideView(v);
    UIView *cur = v.superview;
    for (int i = 0; i < 8 && cur; i++) {
        const char *cn = object_getClassName(cur);
        if (cn && strcmp(cn, "PLPlatterView") == 0) {
            AxsForceHideView(cur);
            break;
        }
        cur = cur.superview;
    }
}

static void AxsPlayerHitLog(id self, const char *method) {
#if AXS_DEBUG_LOG
    if (AxsPlayerHitCount < 24) {
        AxsPlayerHitCount++;
        AXS_LOG(@"[player][hit] %s cls=%s #%d", method,
                object_getClassName(self) ?: "?", AxsPlayerHitCount);
    }
#endif
}
static void AxsPlayerForcedSetHidden(id self, SEL _cmd, BOOL hidden) {
    if (AxsPlayerOrigSetHidden) AxsPlayerOrigSetHidden(self, _cmd, YES);
    AxsHidePlayerCard((UIView *)self);
    AxsPlayerHitLog(self, "setHidden");
}
static void AxsPlayerForcedDidMove(id self, SEL _cmd) {
    if (AxsPlayerOrigDidMove) AxsPlayerOrigDidMove(self, _cmd);
    AxsHidePlayerCard((UIView *)self);
    AxsPlayerHitLog(self, "didMoveToWindow");
}
static void AxsPlayerForcedLayout(id self, SEL _cmd) {
    if (AxsPlayerOrigLayout) AxsPlayerOrigLayout(self, _cmd);
    AxsHidePlayerCard((UIView *)self);
    AxsPlayerHitLog(self, "layoutSubviews");
}

// 判断类自身是否实现某方法（不含继承）
static BOOL AxsClassOwnsMethod(Class cls, SEL sel) {
    unsigned int n = 0;
    Method *list = class_copyMethodList(cls, &n);
    BOOL own = NO;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(list[i]) == sel) { own = YES; break; }
    }
    free(list);
    return own;
}

static void AxsOverrideMethod(Class cls, SEL sel, IMP newImp, void **origOut) {
    if (AxsClassOwnsMethod(cls, sel)) {
        Method own = class_getInstanceMethod(cls, sel);
        *origOut = (void *)method_getImplementation(own);
        method_setImplementation(own, newImp);
    } else {
        Method inherited = class_getInstanceMethod(class_getSuperclass(cls), sel);
        if (inherited) {
            *origOut = (void *)method_getImplementation(inherited);
            class_addMethod(cls, sel, newImp, method_getTypeEncoding(inherited));
        }
    }
}

// ★ 停止探测定时器（异步 cancel，避免 handler 内取消自身）
static void AxsStopProbeTimer(void) {
    if (!AxsProbeTimer) return;
    dispatch_source_t t = AxsProbeTimer;
    AxsProbeTimer = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_source_cancel(t);
    });
}

#define AXS_PROBE_MAX 30

// 类名判定用 C 字符串，避免每节点一次 NSString 分配。
// 闹钟三目标 + 锁屏播放器活动卡片容器。
static BOOL AxsIsTargetView(UIView *v) {
    const char *n = object_getClassName(v);
    if (!n) return NO;
    return strcmp(n, "CSAdjunctItemView") == 0 ||
           strcmp(n, "CSRemoteContentInlineView") == 0 ||
           strcmp(n, "_UIRemoteView") == 0 ||
           strcmp(n, "CSActivityItemContentView") == 0;
}

static int AxsHideTree(UIView *v) {
    if (!v) return 0;
    int n = 0;
    if (AxsIsTargetView(v)) {
        const char *cn = object_getClassName(v);
        if (cn && strcmp(cn, "CSActivityItemContentView") == 0) {
            AxsHidePlayerCard(v);
        } else if (!v.hidden) {
            v.hidden = YES; n++;
        }
        if (v.alpha != 0.0) v.alpha = 0.0;
        if (v.userInteractionEnabled) v.userInteractionEnabled = NO;
    }
    for (UIView *sub in v.subviews) {
        n += AxsHideTree(sub);
    }
    return n;
}

static UIWindow *AxsFindCoverWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden) continue;
            const char *wc = object_getClassName(w);
            if (wc && strstr(wc, "CoverSheet") != NULL) return w;
        }
    }
    return nil;
}

static void AxsScanOnce(void) {
    if (AxsScanBudget <= 0) return;
    AxsScanBudget--;
    AxsScanCount++;

    UIWindow *cover = AxsFindCoverWindow();
    if (!cover) return;

    int hidden = AxsHideTree(cover);
    AXS_LOG(@"=== scan#%d hidden=%d (budget left %ld) ===",
            AxsScanCount, hidden, (long)AxsScanBudget);
}

#if AXS_DEBUG_LOG
// —— v13 精简诊断：只 dump CoverSheet 树，确认播放器卡片节点是否被隐藏 ——
static int AxsTreeDumpCount = 0;
#define AXS_TREE_MAX 240
static void AxsDumpTree(UIView *v, int depth) {
    if (!v || AxsTreeDumpCount >= AXS_TREE_MAX) return;
    AxsTreeDumpCount++;
    const char *n = object_getClassName(v) ?: "?";
    // 只记录：目标类 / 媒体卡片链 / 浅层节点，减少无效行
    BOOL interesting = strcmp(n, "CSActivityItemContentView") == 0 ||
                       strcmp(n, "PLPlatterView") == 0 ||
                       strcmp(n, "NCNotificationListSupplementaryHostingView") == 0 ||
                       strstr(n, "Media") != NULL || strstr(n, "MRU") != NULL ||
                       depth <= 3;
    if (interesting) {
        AXS_LOG(@"[tree] d=%d %-44s h=%d a=%.2f f=%@", depth, n,
                v.hidden, v.alpha, NSStringFromCGRect(v.frame));
    }
    for (UIView *sub in v.subviews) AxsDumpTree(sub, depth + 1);
}

static void AxsDumpLockState(void) {
    AXS_LOG(@"=== [dump] begin ===");
    AXS_LOG(@"[cls] CSActivityItemContentView %@",
            objc_getClass("CSActivityItemContentView") ? @"YES" : @"no");
    AXS_LOG(@"[cls] PLPlatterView %@", objc_getClass("PLPlatterView") ? @"YES" : @"no");
    AXS_LOG(@"[player] swizzled=%d hits=%d", AxsPlayerSwizzled, AxsPlayerHitCount);
    UIWindow *cover = AxsFindCoverWindow();
    if (cover) {
        AxsTreeDumpCount = 0;
        AXS_LOG(@"--- tree from COVER ---");
        AxsDumpTree(cover, 0);
    } else {
        AXS_LOG(@"--- no CoverSheet window ---");
    }
    AXS_LOG(@"=== [dump] end ===");
}
#endif

// 一旦闹钟类出现，装闹钟 swizzle
static void AxsInstallSwizzleIfReady(void) {
    if (AxsSwizzled) return;
    Class cls = objc_getClass("CSAdjunctItemView");
    if (!cls) return;

    AxsOverrideMethod(cls, @selector(setHidden:), (IMP)AxsForcedSetHidden,
                      (void **)&AxsOrigSetHidden);
    AxsOverrideMethod(cls, @selector(didMoveToWindow), (IMP)AxsForcedDidMove,
                      (void **)&AxsOrigDidMove);
    AxsOverrideMethod(cls, @selector(layoutSubviews), (IMP)AxsForcedLayout,
                      (void **)&AxsOrigLayout);

    AxsSwizzled = YES;
    AXS_LOG(@"=== [alarm] swizzle installed ===");
}

// 一旦播放器活动卡片容器出现，装播放器 swizzle
static void AxsInstallPlayerSwizzleIfReady(void) {
    if (AxsPlayerSwizzled) return;
    Class cls = objc_getClass("CSActivityItemContentView");
    if (!cls) return;

    AxsOverrideMethod(cls, @selector(setHidden:), (IMP)AxsPlayerForcedSetHidden,
                      (void **)&AxsPlayerOrigSetHidden);
    AxsOverrideMethod(cls, @selector(didMoveToWindow), (IMP)AxsPlayerForcedDidMove,
                      (void **)&AxsPlayerOrigDidMove);
    AxsOverrideMethod(cls, @selector(layoutSubviews), (IMP)AxsPlayerForcedLayout,
                      (void **)&AxsPlayerOrigLayout);

    AxsPlayerSwizzled = YES;
    AXS_LOG(@"=== [player] swizzle installed -> CSActivityItemContentView ===");
}

static BOOL AxsAllSwizzled(void) {
    return AxsSwizzled && AxsPlayerSwizzled;
}

// 定时器每次 fire：两套都试装；都装好即停，或满 30 次自停
static void AxsProbeTick(void) {
    if (!AxsSwizzled) AxsInstallSwizzleIfReady();
    if (!AxsPlayerSwizzled) AxsInstallPlayerSwizzleIfReady();
    if (AxsAllSwizzled()) { AxsStopProbeTimer(); return; }
    if (++AxsProbeAttempts >= AXS_PROBE_MAX) {
        AXS_LOG(@"=== probe give-up after %d (alarm=%d player=%d) ===",
                AXS_PROBE_MAX, AxsSwizzled, AxsPlayerSwizzled);
        AxsStopProbeTimer();
    }
}

// 低频探测定时器：仅在启动初期等待懒加载类出现（有上限）
static void AxsStartProbe(void) {
    if (AxsProbeTimer || AxsAllSwizzled()) return;
    AxsProbeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                           dispatch_get_main_queue());
    dispatch_source_set_timer(AxsProbeTimer,
                              dispatch_walltime(NULL, 0),
                              1 * NSEC_PER_SEC,
                              500 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(AxsProbeTimer, ^{
        AxsProbeTick();
    });
    dispatch_resume(AxsProbeTimer);
}

// 锁屏事件驱动的补装：4 次一次性 tick（0.3s 间隔），不引入常驻 timer
static void AxsProbeBurst(int remaining) {
    if (!AxsSwizzled) AxsInstallSwizzleIfReady();
    if (!AxsPlayerSwizzled) AxsInstallPlayerSwizzleIfReady();
    if (AxsAllSwizzled()) {
        AXS_LOG(@"=== all swizzles installed via lock-event burst ===");
        AxsScanOnce();
        return;
    }
    if (remaining <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        AxsProbeBurst(remaining - 1);
    });
}

// 锁屏事件：无条件写通知名（判读关键），0.5s 后精简 dump，3s 节流
static NSTimeInterval AxsLastLockEvent = 0;
static void AxsOnLockEvent(CFNotificationCenterRef center, void *observer,
                           CFStringRef name, const void *object,
                           CFDictionaryRef userInfo) {
    char buf[128] = "?";
    if (name) CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8);
    AXS_LOG(@"=== [notify] %s fired ===", buf);

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - AxsLastLockEvent < 3.0) return;   // 多通知节流
    AxsLastLockEvent = now;

    // 每次锁屏都再尝试补装一次（不受 30s 探测窗口限制）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!AxsSwizzled) AxsInstallSwizzleIfReady();
        if (!AxsPlayerSwizzled) AxsInstallPlayerSwizzleIfReady();
        if (AxsAllSwizzled()) AxsScanOnce(); else AxsProbeBurst(4);
#if AXS_DEBUG_LOG
        AxsDumpLockState();
#endif
    });
}

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
#if AXS_DEBUG_LOG
    AXS_LOG(@"=== tweak v13 launched (PLAYER-CARD, debug=1) ===");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        AXS_LOG(@"[cls] CSActivityItemContentView %@",
                objc_getClass("CSActivityItemContentView") ? @"YES" : @"no");
    });
#else
    [[NSFileManager defaultManager] removeItemAtPath:AxsLogPath error:nil];
#endif

    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(nc, NULL, &AxsOnLockEvent,
        CFSTR("com.apple.springboard.lockcomplete"), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(nc, NULL, &AxsOnLockEvent,
        CFSTR("com.apple.springboard.lockstate"), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(nc, NULL, &AxsOnLockEvent,
        CFSTR("com.apple.springboard.hasBlankedScreen"), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        AxsStartProbe();
    });
}

%end
