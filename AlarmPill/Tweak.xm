#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <string.h>

@interface SpringBoard : UIApplication
@end

// ============================================================================
// 隐藏睡眠闹钟胶囊 + 锁屏播放器卡片 · v12（诊断版 3 / v0.0.6）
//
// 闹钟胶囊 v9 已定版（事件驱动 swizzle、无常驻轮询、探测有上限、
// 扫描有额度、默认不写日志），本次一字未改。
//
// 播放器定位历程：
//   v10：靠历史 dump 的类名 LockPlayerContainerView 装 swizzle —— 连抓 3 份
//        日志都是 3 行、player=0，诊断本身有盲点。
//   v11：修诊断盲点（追加写日志/3通知/全量dump/类名枚举）→ 90KB 日志成功，
//        但 LockPlayerContainerView 等候选类【全部 no】，旧类名失效。
//   v12（本版）：AxsHideAlarmPill-4.log 的 window 清单暴露关键线索——
//        TOJBClass015(level=30)、TOJBW0(level=46) 两个混淆类名 window，
//        极可能是 lockplayer 美化插件的卡片。但 v11 的 dump 被 160 条上限
//        卡在 CoverSheet 通知列表，从未扫到这两个 window。
//        本版改为：
//        · class_getImageName 按 dylib 归属枚举所有【第三方插件定义的类】，
//          不靠关键词猜类名（lockplayer 混淆成 TOJBxxx 也能抓到）。
//        · _dyld_image_count 列出所有非系统 image 路径，定位 lockplayer 的
//          dylib 真名。
//        · 视图树每个节点打印【来源 image 文件名】—— 一眼看出哪个 view
//          来自 lockplayer 的 dylib。
//        · 全 window 遍历：先 dump 非 SB* 的可疑 window（含 TOJB*），每个
//          window 独立额度 300 行、总上限 900 行，不再被 CoverSheet 吃满。
//
// 省电/内存纪律（定版时恢复）：诊断版临时开日志 + 一次性 dump；定版
//   AXS_DEBUG_LOG=0，关日志、删全部 dump/枚举探针，回到 v9 闹钟定版架构。
//   常驻仅 Darwin 通知观察者；探测 1Hz 封顶 30 次自停；扫描额度 3 次；
//   objc_copyClassList / class_copyMethodList 均配对 free。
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

// —— 锁屏播放器：原始实现 + swizzle 标志 ——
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
// 闹钟三目标 + 锁屏播放器顶层容器（v10 候选，已确认失效，留作兼容）。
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
// —— v12 诊断工具：按 dylib 归属枚举 + 全 window 视图树 dump ——

// 列出一批旧候选播放器类是否注册（对照确认失效）
static void AxsCheckCandidateClasses(void) {
    static const char *cands[] = {
        "LockPlayerContainerView", "LockPlayerArtworkContainerView",
        "LHHNowPlayingProgressView", "LHHNowPlayingProgressKnobView",
        "CSAdjunctItemView", "CSRemoteContentInlineView", "CSFixedFooterView",
        "MPUNowPlayingView", "MPUNowPlayingAlbumArtworkView",
        "NowPlayingView", "SBCoverSheetWindow", "SBCoverSheetPrimarySlidingViewController",
        NULL
    };
    for (int i = 0; cands[i]; i++) {
        AXS_LOG(@"[cls] %-48s %@", cands[i], objc_getClass(cands[i]) ? @"YES" : @"no");
    }
}

// runtime 枚举所有含播放器关键词的已注册类名（objc_copyClassList 配对 free）
static void AxsDumpPlayerClassList(void) {
    unsigned int n = 0;
    Class *list = objc_copyClassList(&n);
    int cnt = 0;
    for (unsigned int i = 0; i < n; i++) {
        const char *cn = class_getName(list[i]);
        if (!cn) continue;
        if (strstr(cn, "NowPlaying") || strstr(cn, "LockPlayer") ||
            strstr(cn, "LHH") || strstr(cn, "TransportControl") ||
            strstr(cn, "PlayerContainer")) {
            AXS_LOG(@"[cls-list] %s", cn);
            if (++cnt >= 80) break;
        }
    }
    free(list);
    AXS_LOG(@"[cls-list] done (%d shown)", cnt);
}

// 判断 image 是否系统库（排除后剩下的就是越狱插件/第三方动态库）
static BOOL AxsIsSystemImage(const char *p) {
    if (!p) return YES;
    if (strstr(p, "/System/Library/") != NULL) return YES;
    if (strstr(p, "/System/Volumes/") != NULL) return YES;
    if (strstr(p, "/usr/lib/") != NULL) return YES;
    if (strstr(p, "/usr/Frameworks/") != NULL) return YES;
    if (strstr(p, "/Library/Apple/") != NULL) return YES;
    if (strstr(p, "/System/Frameworks/") != NULL) return YES;
    return NO;
}

// image 路径取文件名（日志短名）
static const char *AxsImageBase(const char *p) {
    if (!p) return "?";
    const char *slash = strrchr(p, '/');
    return slash ? slash + 1 : p;
}

// 列出所有非系统 image（越狱插件 dylib），定位 lockplayer 的真实文件名
static void AxsDumpTweakImages(void) {
    uint32_t total = _dyld_image_count();
    int shown = 0;
    for (uint32_t i = 0; i < total; i++) {
        const char *p = _dyld_get_image_name(i);
        if (!p || AxsIsSystemImage(p)) continue;
        AXS_LOG(@"[image] %s", p);
        if (++shown >= 140) {
            AXS_LOG(@"[image] ... truncated (total=%u)", total);
            break;
        }
    }
    AXS_LOG(@"[image] done (%d shown / %u total)", shown, total);
}

// 按 dylib 归属枚举所有【第三方插件定义的 Objective-C 类】——
// lockplayer 把类名混淆成 TOJBxxx 也逃不掉（class_getImageName 按 image 归属）
static void AxsDumpTweakClasses(void) {
    unsigned int n = 0;
    Class *list = objc_copyClassList(&n);
    int shown = 0;
    for (unsigned int i = 0; i < n; i++) {
        Class cls = list[i];
        const char *img = class_getImageName(cls);
        if (!img || AxsIsSystemImage(img)) continue;
        const char *cn = class_getName(cls);
        if (!cn) continue;
        // 判断是不是 UIView 子类（播放器卡片容器一定是 view）
        BOOL isView = NO;
        Class sup = class_getSuperclass(cls);
        while (sup) {
            if (sup == [UIView class]) { isView = YES; break; }
            sup = class_getSuperclass(sup);
        }
        AXS_LOG(@"[tweak-cls] %@ %-44s @ %s",
                isView ? @"VIEW" : @"    ", cn, AxsImageBase(img));
        if (++shown >= 320) {
            AXS_LOG(@"[tweak-cls] ... truncated");
            break;
        }
    }
    free(list);
    AXS_LOG(@"[tweak-cls] done (%d shown)", shown);
}

// 不过滤类名地 dump 视图树；每个节点标注【来源 image 文件名】
static int AxsTreePerWindow = 0;
static int AxsTreeTotal = 0;
#define AXS_TREE_PER_WIN 300
#define AXS_TREE_TOTAL_MAX 900
static void AxsDumpTreeAll(UIView *v, int depth) {
    if (!v || AxsTreePerWindow >= AXS_TREE_PER_WIN ||
        AxsTreeTotal >= AXS_TREE_TOTAL_MAX) return;
    AxsTreePerWindow++;
    AxsTreeTotal++;
    const char *n = object_getClassName(v) ?: "?";
    const char *img = AxsImageBase(class_getImageName(object_getClass(v)));
    AXS_LOG(@"[tree] d=%d %-40s img=%-24s h=%d a=%.2f f=%@", depth, n, img,
            v.hidden, v.alpha, NSStringFromCGRect(v.frame));
    for (UIView *sub in v.subviews) AxsDumpTreeAll(sub, depth + 1);
}

// 全 window dump：先 dump 非 SB* 的可疑 window（TOJB* 等第三方），
// 再 dump CoverSheet 与其他系统 window；每个 window 独立额度。
static void AxsDumpLockState(void) {
    AXS_LOG(@"=== [dump] begin ===");
    AxsCheckCandidateClasses();
    AxsDumpPlayerClassList();
    AxsDumpTweakImages();
    AxsDumpTweakClasses();

    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray *wins = [NSMutableArray array];
    NSMutableArray *suspects = [NSMutableArray array];
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            [wins addObject:w];
            const char *wc = object_getClassName(w) ?: "?";
            const char *rc = object_getClassName(w.rootViewController) ?: "none";
            // 非系统 SB* 前缀、且可见的 window = 可疑第三方 window
            if (strncmp(wc, "SB", 2) != 0 && !w.hidden) [suspects addObject:w];
            AXS_LOG(@"[win] cls=%s level=%.1f hidden=%d root=%s",
                    wc, w.windowLevel, w.hidden, rc);
        }
    }
    AXS_LOG(@"--- suspicious windows: %ld ---", (long)suspects.count);

    AxsTreeTotal = 0;
    // ① 可疑第三方 window 优先（lockplayer 的 TOJBW0/TOJBClass015 在这里）
    for (UIWindow *w in suspects) {
        if (AxsTreeTotal >= AXS_TREE_TOTAL_MAX) break;
        AxsTreePerWindow = 0;
        AXS_LOG(@"--- tree from SUSPECT %s ---", object_getClassName(w) ?: "?");
        AxsDumpTreeAll(w, 0);
    }
    // ② 其余所有 window（含 CoverSheet），每个独立额度
    for (UIWindow *w in wins) {
        if (AxsTreeTotal >= AXS_TREE_TOTAL_MAX) break;
        if ([suspects containsObject:w]) continue;
        AxsTreePerWindow = 0;
        AXS_LOG(@"--- tree from %s ---", object_getClassName(w) ?: "?");
        AxsDumpTreeAll(w, 0);
    }
    AXS_LOG(@"=== [dump] end (lines=%d) ===", AxsTreeTotal);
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

// 一旦播放器类出现，装播放器 swizzle（v10 候选类名，已确认失效；
// 定位到真实类名后下一版替换）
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

// 锁屏事件：无条件写通知名（判读关键），0.5s 后全量 dump，3s 节流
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
    AXS_LOG(@"=== tweak v12 launched (DIAGNOSTIC-3, debug=1) ===");
    // 启动时也枚举一次：即使用户操作时机不对，也能拿到第三方类名线索
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        AXS_LOG(@"=== [dump] launch-time class scan ===");
        AxsCheckCandidateClasses();
        AxsDumpPlayerClassList();
        AxsDumpTweakImages();
        AxsDumpTweakClasses();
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
