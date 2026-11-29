#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

@interface SpringBoard : UIApplication
@end

// ============================================================================
// 隐藏睡眠闹钟胶囊 + 锁屏播放器卡片 · v10（诊断版）
//
// v9 之前：闹钟胶囊已定版（事件驱动 swizzle，无常驻轮询、探测有上限、
//          扫描有额度、默认不写日志），视觉行为稳定，本次一字未改。
//
// v10 新增：隐藏锁屏「正在播放」卡片（LockPlayerContainerView）。
//   · 历史视图树 dump（AxsCoverSheetDump.txt）实证：卡片顶层容器是
//     LockPlayerContainerView（含封面 LockPlayerArtworkContainerView、
//     进度条 LHHNowPlayingProgressView、播放/暂停/切歌按钮）。
//     隐藏这个容器 = 整张卡片消失；音频由媒体后端负责，隐藏 UI 不影响播放。
//   · 手法与闹钟完全一致：swizzle 目标类的 setHidden: / didMoveToWindow: /
//     layoutSubviews，强制 hidden=YES + alpha=0 + 关交互（事件驱动，零轮询）。
//   · 诊断版 AXS_DEBUG_LOG=1：记录 swizzle 是否装上、命中次数、锁屏时播放器
//     视图树（[player][hit] / [player][tree]），确认命中与无残留后定版关日志删探针。
//
// 省电/内存纪律（与 v9 一致）：
//   · 无 NSTimer/CADisplayLink/常驻全树扫描；探测 1Hz 但封顶 30 次自停，
//     装好即停；兜底扫描额度 3 次；锁屏仅一次性补装/扫描。
//   · class_copyMethodList 配对 free；无全局可变集合；命中日志有 24 条封顶；
//     dump 有 40 条封顶。常驻仅 1 个 Darwin 通知观察者（必要开销）。
// ============================================================================

// 诊断日志：0 = 定版（不写文件 + 启动清残留）；1 = 排查用
#define AXS_DEBUG_LOG 1

static NSString *const AxsLogPath = @"/var/mobile/Documents/AxsHideAlarmPill.log";

static dispatch_source_t AxsProbeTimer = nil;   // 仅等待懒加载类出现，装好或超限即停
static int AxsProbeAttempts = 0;
static NSInteger AxsScanBudget = 3;             // 兜底扫描额度（每进程最多 3 次）
static int AxsScanCount = 0;

// —— 闹钟胶囊：原始实现 + swizzle 标志 ——
static BOOL AxsSwizzled = NO;
static void (*AxsOrigSetHidden)(id, SEL, BOOL) = NULL;
static void (*AxsOrigDidMove)(id, SEL) = NULL;
static void (*AxsOrigLayout)(id, SEL) = NULL;

// —— 锁屏播放器：原始实现 + swizzle 标志 ——
static BOOL AxsPlayerSwizzled = NO;
static void (*AxsPlayerOrigSetHidden)(id, SEL, BOOL) = NULL;
static void (*AxsPlayerOrigDidMove)(id, SEL) = NULL;
static void (*AxsPlayerOrigLayout)(id, SEL) = NULL;
static int  AxsPlayerHitCount = 0;              // 命中日志封顶

#if AXS_DEBUG_LOG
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

// —— 锁屏播放器 swizzle 实现（命中写诊断日志，24 条封顶）——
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
    AxsPlayerHitLog(self, "setHidden");
}
static void AxsPlayerForcedDidMove(id self, SEL _cmd) {
    if (AxsPlayerOrigDidMove) AxsPlayerOrigDidMove(self, _cmd);
    AxsForceHideView((UIView *)self);
    AxsPlayerHitLog(self, "didMoveToWindow");
}
static void AxsPlayerForcedLayout(id self, SEL _cmd) {
    if (AxsPlayerOrigLayout) AxsPlayerOrigLayout(self, _cmd);
    AxsForceHideView((UIView *)self);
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
// 闹钟三目标 + 锁屏播放器顶层容器。
static BOOL AxsIsTargetView(UIView *v) {
    const char *n = object_getClassName(v);
    if (!n) return NO;
    return strcmp(n, "CSAdjunctItemView") == 0 ||
           strcmp(n, "CSRemoteContentInlineView") == 0 ||
           strcmp(n, "_UIRemoteView") == 0 ||
           strcmp(n, "LockPlayerContainerView") == 0;
}

static int AxsHideTree(UIView *v) {
    if (!v) return 0;
    int n = 0;
    if (AxsIsTargetView(v)) {
        if (!v.hidden) { v.hidden = YES; n++; }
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
// 诊断专用：锁屏时dump播放器相关视图，确认是否还有其它类需要处理。40 条封顶。
static int AxsPlayerDumpCount = 0;
static void AxsDumpPlayerTree(UIView *v, int depth) {
    if (!v || AxsPlayerDumpCount >= 40) return;
    const char *n = object_getClassName(v);
    if (n && (strstr(n, "Player") || strstr(n, "NowPlaying") || strstr(n, "LHH"))) {
        AxsPlayerDumpCount++;
        AXS_LOG(@"[player][tree] d=%d %s hidden=%d alpha=%.2f",
                depth, n, v.hidden, v.alpha);
    }
    for (UIView *sub in v.subviews) AxsDumpPlayerTree(sub, depth + 1);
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

// 一旦播放器类出现，装播放器 swizzle
static void AxsInstallPlayerSwizzleIfReady(void) {
    if (AxsPlayerSwizzled) return;
    Class cls = objc_getClass("LockPlayerContainerView");
    if (!cls) return;

    AxsOverrideMethod(cls, @selector(setHidden:), (IMP)AxsPlayerForcedSetHidden,
                      (void **)&AxsPlayerOrigSetHidden);
    AxsOverrideMethod(cls, @selector(didMoveToWindow), (IMP)AxsPlayerForcedDidMove,
                      (void **)&AxsPlayerOrigDidMove);
    AxsOverrideMethod(cls, @selector(layoutSubviews), (IMP)AxsPlayerForcedLayout,
                      (void **)&AxsPlayerOrigLayout);

    AxsPlayerSwizzled = YES;
    AXS_LOG(@"=== [player] swizzle installed -> LockPlayerContainerView ===");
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

// 锁屏完成事件：一次性兜底（非持续轮询）
static void AxsOnLockComplete(CFNotificationCenterRef center, void *observer,
                              CFStringRef name, const void *object,
                              CFDictionaryRef userInfo) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (AxsAllSwizzled()) {
            AxsScanOnce();
        } else {
            AxsProbeBurst(4);
        }
#if AXS_DEBUG_LOG
        // 诊断：dump 锁屏播放器视图树（播放音乐后锁屏才会出现）
        UIWindow *cover = AxsFindCoverWindow();
        if (cover) AxsDumpPlayerTree(cover, 0);
#endif
    });
}

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
#if AXS_DEBUG_LOG
    [@"" writeToFile:AxsLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    AXS_LOG(@"=== tweak v10 loaded (player DIAGNOSTIC build, debug=1) ===");
#else
    [[NSFileManager defaultManager] removeItemAtPath:AxsLogPath error:nil];
#endif

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        &AxsOnLockComplete,
        CFSTR("com.apple.springboard.lockcomplete"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        AxsStartProbe();
    });
}

%end
