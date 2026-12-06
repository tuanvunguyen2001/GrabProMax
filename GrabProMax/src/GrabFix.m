// ═════════════════════════════════════════════════════════════════════════════
//  GrabFix v3.0  —  libCoreAnalyticsExt.dylib
//  Mục tiêu của bản này: CLONE MỞ ĐƯỢC TRƯỚC ĐÃ, đo đạc sau.
//
//  Vì sao v3.0 khác hẳn v2.x:
//    · Bỏ toàn bộ lớp __interpose ra khỏi đường mặc định.
//      Đó chính là nguồn của cú crash STACK GUARD ở 0,17s: hàm thay thế gọi lại
//      chính nó (dyld bind lại symbol bên trong thân hàm) → đệ quy vô hạn.
//      Ở v3.0 lớp đó nằm sau #if CAE_WITH_INTERPOSE và mặc định KHÔNG build.
//    · Không dùng UIKit/Security header → giảm phụ thuộc, giảm lỗi build.
//      (UIDevice khai báo forward; SecTask* lấy bằng dlsym.)
//    · Chạy theo "tầng" (stage). Stage 0 = không hook gì cả, chỉ ghi log.
//      Mở app được ở stage 0 ⇒ khâu nhúng/ký OK, thủ phạm nằm ở tầng hook.
//      Mở app KHÔNG được ở stage 0 ⇒ thủ phạm nằm ở khâu đóng gói, không phải code.
//
//  Build (macOS + Xcode CLT) — bản mặc định, không interpose:
//    clang -dynamiclib -arch arm64 -mios-version-min=15.0 -fobjc-arc -fblocks \
//      -framework Foundation -Wl,-undefined,dynamic_lookup \
//      -install_name @executable_path/Frameworks/libCoreAnalyticsExt.dylib \
//      -O2 -o libCoreAnalyticsExt.dylib GrabFix.m
//  (thêm -DCAE_WITH_INTERPOSE=1 nếu muốn bật tầng C — chưa khuyến nghị)
//
//  Cấu hình: NSUserDefaults của app, đọc 1 lần lúc load.
//    cae.cfg.stage   = 0..3   mức bật hook            (mặc định 0)
//    cae.cfg.vid     = YES    IDFV cố định theo máy   (mặc định YES)
//    cae.cfg.spoofbid= NO     báo bundle id gốc       (mặc định NO)
//    cae.cfg.groupfix= YES    app-group nil → fallback (mặc định YES)
//    cae.cfg.trace   = NO     in call stack           (mặc định NO)
//    cae.cfg.kcgroup = str    access group đích       (chỉ dùng khi có interpose)
//    cae.cfg.sigbypass=NO     ép SecStaticCode ok     (chỉ dùng khi có interpose)
//
//  Log: <App>/Documents/cae.log     Tắt khẩn cấp: biến môi trường CAE_DISABLE=1
// ═════════════════════════════════════════════════════════════════════════════

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdint.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <unistd.h>

#define CAE_VERSION @"3.0"

// ── Kiểu của Security.framework (khai báo tay, không cần header) ─────────────
typedef struct __SecTask       *SecTaskRef;
typedef struct __SecStaticCode *SecStaticCodeRef;
typedef struct __SecRequirement *SecRequirementRef;
typedef uint32_t                SecCSFlags;
typedef int32_t                 CAEOSStatus;

#ifndef errSecSuccess
#define errSecSuccess           ((CAEOSStatus)0)
#endif
#ifndef errSecParam
#define errSecParam             ((CAEOSStatus)-50)
#endif
#ifndef errSecDuplicateItem
#define errSecDuplicateItem     ((CAEOSStatus)-25299)
#endif
#ifndef errSecItemNotFound
#define errSecItemNotFound      ((CAEOSStatus)-25300)
#endif
#ifndef errSecMissingEntitlement
#define errSecMissingEntitlement ((CAEOSStatus)-34018)
#endif

// ── Hằng số ──────────────────────────────────────────────────────────────────
#define CAE_REAL_BUNDLE_ID  @"com.grabtaxi.iphone"
#define CAE_REAL_TEAM_ID    @"C9YMA892DM"

#define CAE_CFG_STAGE       @"cae.cfg.stage"
#define CAE_CFG_VID         @"cae.cfg.vid"
#define CAE_CFG_SPOOFBID    @"cae.cfg.spoofbid"
#define CAE_CFG_GROUPFIX    @"cae.cfg.groupfix"
#define CAE_CFG_TRACE       @"cae.cfg.trace"
#define CAE_CFG_KCGROUP     @"cae.cfg.kcgroup"
#define CAE_CFG_KCISOLATE   @"cae.cfg.kcisolate"
#define CAE_CFG_SIGBYPASS   @"cae.cfg.sigbypass"
#define CAE_VID_KEY         @"cae.device.vid"

#define CAE_LOG_MAX_BYTES   (1024 * 1024)

// ── Trạng thái ───────────────────────────────────────────────────────────────
static int         gStage       = 0;
static BOOL        gVidOn       = YES;
static BOOL        gSpoofBid    = NO;
static BOOL        gGroupFix    = YES;
static BOOL        gTrace       = NO;
static BOOL        gKCIsolate   = YES;
static BOOL        gSigBypass   = NO;
static NSUUID     *gVID         = nil;
static NSString   *gVIDString   = nil;
static dispatch_once_t gCfgOnce;

// ═════════════════════════════════════════════════════════════════════════════
//  LOG  — có chống đệ quy, vì log được gọi từ bên trong hook
// ═════════════════════════════════════════════════════════════════════════════
static _Thread_local int tLogDepth = 0;

static NSString *CAELogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = nil;
        @try {
            dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        } @catch (NSException *e) { (void)e; }
        if (dir == nil || dir.length == 0) dir = NSTemporaryDirectory();
        path = [dir stringByAppendingPathComponent:@"cae.log"];
    });
    return path;
}

static void CAELog(NSString *fmt, ...) {
    if (tLogDepth > 0) return;          // đang log → bỏ, tránh đệ quy
    tLogDepth++;

    @autoreleasepool {
        va_list ap;
        va_start(ap, fmt);
        NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);

        if (body.length > 0) {
            NSLog(@"[CAE] %@", body);

            NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                              [NSDate date], body];

            static dispatch_queue_t q;
            static dispatch_once_t qo;
            dispatch_once(&qo, ^{
                q = dispatch_queue_create("cae.log.queue", DISPATCH_QUEUE_SERIAL);
            });

            dispatch_async(q, ^{
                @autoreleasepool {
                    NSString *p = CAELogPath();
                    NSFileManager *fm = [NSFileManager defaultManager];

                    NSDictionary *attr = [fm attributesOfItemAtPath:p error:NULL];
                    if (attr != nil && [attr fileSize] > CAE_LOG_MAX_BYTES) {
                        NSString *old = [p stringByAppendingPathExtension:@"old"];
                        [fm removeItemAtPath:old error:NULL];
                        [fm moveItemAtPath:p toPath:old error:NULL];
                    }

                    FILE *f = fopen(p.UTF8String, "a");
                    if (f != NULL) {
                        fputs(line.UTF8String, f);
                        fclose(f);
                    }
                }
            });
        }
    }

    tLogDepth--;
}

// ═════════════════════════════════════════════════════════════════════════════
//  CONFIG
// ═════════════════════════════════════════════════════════════════════════════
static void CAEInitConfig(void) {
    dispatch_once(&gCfgOnce, ^{
        @try {
            NSUserDefaults *d = [NSUserDefaults standardUserDefaults];

            gStage = (int)[d integerForKey:CAE_CFG_STAGE];
            if (gStage < 0) gStage = 0;
            if (gStage > 3) gStage = 3;

            id v = [d objectForKey:CAE_CFG_VID];
            gVidOn     = (v == nil) ? YES : [d boolForKey:CAE_CFG_VID];
            gSpoofBid  = [d boolForKey:CAE_CFG_SPOOFBID];
            gTrace     = [d boolForKey:CAE_CFG_TRACE];
            gSigBypass = [d boolForKey:CAE_CFG_SIGBYPASS];

            id gv = [d objectForKey:CAE_CFG_GROUPFIX];
            gGroupFix = (gv == nil) ? YES : [d boolForKey:CAE_CFG_GROUPFIX];

            id kv = [d objectForKey:CAE_CFG_KCISOLATE];
            gKCIsolate = (kv == nil) ? YES : [d boolForKey:CAE_CFG_KCISOLATE];

            NSString *s = [d stringForKey:CAE_VID_KEY];
            if (s.length != 36 || [[NSUUID alloc] initWithUUIDString:s] == nil) {
                s = [[NSUUID UUID] UUIDString];
                [d setObject:s forKey:CAE_VID_KEY];
                [d synchronize];
            }
            gVIDString = s;
            gVID = [[NSUUID alloc] initWithUUIDString:gVIDString];
        } @catch (NSException *e) {
            (void)e;
            gStage = 0;
        }
    });
}

// ── cae.cfg: file cấu hình đặt cạnh cae.log, khỏi phải sửa plist ─────────────
//   Documents/cae.cfg  (dòng nào cũng được, dạng key=value, # là chú thích)
//     stage=1
//     vid=1
//     spoofbid=0
//     groupfix=1
//     kcgroup=C9YMA892DM.com.x7f2k.grab1
static NSString *gKCGroupStr = nil;

static BOOL CAECfgBool(const char *v) {
    if (v == NULL) return NO;
    return (strcmp(v, "1") == 0 ||
            strcasecmp(v, "true") == 0 ||
            strcasecmp(v, "yes") == 0 ||
            strcasecmp(v, "on") == 0);
}

static char *CAETrim(char *s) {
    while (*s == ' ' || *s == '\t' || *s == '\r') s++;
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r')) {
        s[--n] = 0;
    }
    return s;
}

static void CAESetCfg(const char *k, const char *v) {
    if (!strcmp(k, "stage")) {
        int s = atoi(v);
        if (s < 0) s = 0;
        if (s > 3) s = 3;
        gStage = s;
    } else if (!strcmp(k, "vid")) {
        gVidOn = CAECfgBool(v);
    } else if (!strcmp(k, "spoofbid")) {
        gSpoofBid = CAECfgBool(v);
    } else if (!strcmp(k, "groupfix")) {
        gGroupFix = CAECfgBool(v);
    } else if (!strcmp(k, "trace")) {
        gTrace = CAECfgBool(v);
    } else if (!strcmp(k, "kcisolate")) {
        gKCIsolate = CAECfgBool(v);
    } else if (!strcmp(k, "sigbypass")) {
        gSigBypass = CAECfgBool(v);
    } else if (!strcmp(k, "kcgroup") && strlen(v) > 0) {
        gKCGroupStr = [NSString stringWithUTF8String:v];
    }
}

static BOOL CAEApplyCfgFile(void) {
    @try {
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (dir.length == 0) dir = NSTemporaryDirectory();
        NSString *p = [dir stringByAppendingPathComponent:@"cae.cfg"];

        if (![[NSFileManager defaultManager] fileExistsAtPath:p]) return NO;

        FILE *f = fopen(p.UTF8String, "r");
        if (f == NULL) return NO;

        char buf[4096];
        while (fgets(buf, sizeof(buf), f) != NULL) {
            char *line = CAETrim(buf);
            if (*line == 0 || *line == '#' || (line[0] == '/' && line[1] == '/')) continue;

            char *eq = strchr(line, '=');
            if (eq == NULL) continue;
            *eq = 0;

            char *k = CAETrim(line);
            char *v = CAETrim(eq + 1);
            CAESetCfg(k, v);
        }
        fclose(f);
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

// mainBundle cache trước khi hook chính nó (gọi trong hook = vòng lặp)
static NSBundle *CAEMainBundle(void) {
    static NSBundle *b = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try { b = [NSBundle mainBundle]; } @catch (NSException *e) { (void)e; }
    });
    return b;
}

// ═════════════════════════════════════════════════════════════════════════════
//  TẦNG ĐO — app thật sự mang entitlements gì lúc chạy
//  Không hook gì. Chạy được ở stage 0. Đây là thứ trả lời "workflow nhúng đúng
//  hay chưa" mà không phải đoán.
// ═════════════════════════════════════════════════════════════════════════════
typedef SecTaskRef  (*CAESecTaskCreateSelfFn)(CFAllocatorRef);
typedef CFStringRef (*CAESecTaskSignIdFn)(SecTaskRef, CFErrorRef *);
typedef CFTypeRef   (*CAESecTaskEntFn)(SecTaskRef, CFStringRef, CFErrorRef *);

static CAESecTaskCreateSelfFn gSecTaskCreateSelf   = NULL;
static CAESecTaskSignIdFn     gSecTaskSignId       = NULL;
static CAESecTaskEntFn        gSecTaskEnt          = NULL;
static BOOL                   gIdentityResolved    = NO;

static void *CAEDlopen(const char *path) {
    void *h = dlopen(path, RTLD_LAZY);
    if (h == NULL) CAELog(@"[dlopen] FAIL %s — %s", path, dlerror());
    return h;
}

static void CAEResolveIdentity(void) {
    if (gIdentityResolved) return;
    gIdentityResolved = YES;

    gSecTaskCreateSelf = (CAESecTaskCreateSelfFn)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    gSecTaskSignId     = (CAESecTaskSignIdFn)dlsym(RTLD_DEFAULT, "SecTaskCopySigningIdentifier");
    gSecTaskEnt        = (CAESecTaskEntFn)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");

    if (gSecTaskCreateSelf == NULL || gSecTaskEnt == NULL) {
        void *h = CAEDlopen("/System/Library/Frameworks/Security.framework/Security");
        if (h != NULL) {
            if (gSecTaskCreateSelf == NULL)
                gSecTaskCreateSelf = (CAESecTaskCreateSelfFn)dlsym(h, "SecTaskCreateFromSelf");
            if (gSecTaskSignId == NULL)
                gSecTaskSignId = (CAESecTaskSignIdFn)dlsym(h, "SecTaskCopySigningIdentifier");
            if (gSecTaskEnt == NULL)
                gSecTaskEnt = (CAESecTaskEntFn)dlsym(h, "SecTaskCopyValueForEntitlement");
        }
    }

    CAELog(@"[resolve] SecTaskCreateFromSelf=%p SigningIdentifier=%p Entitlement=%p",
           (void *)gSecTaskCreateSelf, (void *)gSecTaskSignId, (void *)gSecTaskEnt);
}

static NSString *CAEEntToString(CFTypeRef v) {
    if (v == NULL) return @"(nil)";

    NSString *out;
    CFTypeID tid = CFGetTypeID(v);
    if (tid == CFStringGetTypeID()) {
        out = [NSString stringWithString:(__bridge NSString *)v];
    } else if (tid == CFArrayGetTypeID()) {
        out = [(__bridge NSArray *)v description];
    } else if (tid == CFBooleanGetTypeID()) {
        out = CFBooleanGetValue((CFBooleanRef)v) ? @"true" : @"false";
    } else if (tid == CFNumberGetTypeID()) {
        out = [(__bridge NSNumber *)v stringValue];
    } else {
        out = [(__bridge id)v description];
    }
    return out;
}

static NSString *CAEEntOfTask(SecTaskRef t, CFStringRef key) {
    if (gSecTaskEnt == NULL || t == NULL) return @"(no symbol)";
    CFTypeRef v = gSecTaskEnt(t, key, NULL);
    if (v == NULL) return @"(nil)";
    NSString *s = CAEEntToString(v);
    CFRelease(v);
    return s;
}

static void CAEDumpIdentity(void) {
    CAEResolveIdentity();
    if (gSecTaskCreateSelf == NULL) {
        CAELog(@"[ident] không có SecTaskCreateFromSelf — bỏ qua dump");
        return;
    }

    SecTaskRef t = gSecTaskCreateSelf(kCFAllocatorDefault);
    if (t == NULL) {
        CAELog(@"[ident] SecTaskCreateFromSelf -> NULL (máy chặn?)");
        return;
    }

    if (gSecTaskSignId != NULL) {
        CFStringRef sid = gSecTaskSignId(t, NULL);
        CAELog(@"[ident] signingIdentifier      = %@",
               sid ? (__bridge NSString *)sid : @"(nil)");
        if (sid) CFRelease(sid);
    } else {
        CAELog(@"[ident] signingIdentifier      = (no symbol)");
    }

    CAELog(@"[ident] application-identifier = %@",
           CAEEntOfTask(t, CFSTR("application-identifier")));
    CAELog(@"[ident] team-identifier        = %@",
           CAEEntOfTask(t, CFSTR("com.apple.developer.team-identifier")));
    CAELog(@"[ident] keychain-access-groups = %@",
           CAEEntOfTask(t, CFSTR("keychain-access-groups")));
    CAELog(@"[ident] application-groups     = %@",
           CAEEntOfTask(t, CFSTR("com.apple.security.application-groups")));
    CAELog(@"[ident] appattest-environment  = %@",
           CAEEntOfTask(t, CFSTR("com.apple.developer.devicecheck.appattest-environment")));

    CFRelease(t);
}

// ═════════════════════════════════════════════════════════════════════════════
//  TẦNG 1 — hook Objective-C  (an toàn: không đệ quy về symbol C)
// ═════════════════════════════════════════════════════════════════════════════
static NSString *(*orig_bundleIdentifier)(id, SEL) = NULL;

static NSString *cae_bundleIdentifier(id self, SEL _cmd) {
    if (orig_bundleIdentifier == NULL) return nil;
    NSString *real = orig_bundleIdentifier(self, _cmd);
    if (!gSpoofBid) return real;

    @try {
        if (self == CAEMainBundle()) {
            if (gTrace) CAELog(@"bundleIdentifier read:\n%@", [NSThread callStackSymbols]);
            return CAE_REAL_BUNDLE_ID;
        }
    } @catch (NSException *e) { (void)e; }

    return real;
}

static id (*orig_objectForInfoDictionaryKey)(id, SEL, NSString *) = NULL;

static id cae_objectForInfoDictionaryKey(id self, SEL _cmd, NSString *key) {
    if (orig_objectForInfoDictionaryKey == NULL) return nil;
    id v = orig_objectForInfoDictionaryKey(self, _cmd, key);
    if (!gSpoofBid || key == nil) return v;

    @try {
        if (self == CAEMainBundle() && [key isEqualToString:@"CFBundleIdentifier"]) {
            return CAE_REAL_BUNDLE_ID;
        }
    } @catch (NSException *e) { (void)e; }

    return v;
}

static NSDictionary *(*orig_infoDictionary)(id, SEL) = NULL;

static NSDictionary *cae_infoDictionary(id self, SEL _cmd) {
    if (orig_infoDictionary == NULL) return nil;
    NSDictionary *dict = orig_infoDictionary(self, _cmd);
    if (!gSpoofBid || dict == nil) return dict;

    @try {
        if (self == CAEMainBundle() && dict[@"CFBundleIdentifier"] != nil) {
            NSMutableDictionary *mut = [dict mutableCopy];
            mut[@"CFBundleIdentifier"] = CAE_REAL_BUNDLE_ID;
            return mut;
        }
    } @catch (NSException *e) { (void)e; }

    return dict;
}

static NSUUID *(*orig_identifierForVendor)(id, SEL) = NULL;

static NSUUID *cae_identifierForVendor(id self, SEL _cmd) {
    if (gVidOn && gVID != nil) return gVID;
    if (orig_identifierForVendor == NULL) return nil;
    return orig_identifierForVendor(self, _cmd);
}

// ═════════════════════════════════════════════════════════════════════════════
//  TẦNG 2 — app group: nil thì trả về thư mục thật
//  Grab/Swift hay force-unwrap containerURL... → nil = crash lúc mở app.
//  Chỉ can thiệp khi hàm gốc trả nil, nên không ảnh hưởng trường hợp bình thường.
// ═════════════════════════════════════════════════════════════════════════════
static NSURL *(*orig_groupContainer)(id, SEL, NSString *) = NULL;

static NSURL *cae_groupContainer(id self, SEL _cmd, NSString *group) {
    NSURL *u = orig_groupContainer ? orig_groupContainer(self, _cmd, group) : nil;
    if (u != nil || !gGroupFix || group.length == 0) return u;

    @try {
        NSString *base = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (base.length == 0) base = NSTemporaryDirectory();

        NSString *safe = [group stringByReplacingOccurrencesOfString:@"." withString:@"_"];
        NSString *dir  = [base stringByAppendingPathComponent:[@"Shared_" stringByAppendingString:safe]];

        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        }

        CAELog(@"[group] %@ -> nil, fallback %@", group, dir);
        return [NSURL fileURLWithPath:dir isDirectory:YES];
    } @catch (NSException *e) {
        (void)e;
    }

    return nil;
}

// ═════════════════════════════════════════════════════════════════════════════
//  App Attest — CHỈ quan sát. Không sửa kết quả.
//  Đọc dòng "[attest] attestKey -> err=..." là biết bức tường nằm ở đâu.
// ═════════════════════════════════════════════════════════════════════════════
static BOOL (*orig_attest_isSupported)(id, SEL) = NULL;
static void (*orig_attest_generateKey)(id, SEL, void (^)(NSString *, NSError *)) = NULL;
static void (*orig_attest_attestKey)(id, SEL, NSString *, NSData *, void (^)(NSData *, NSError *)) = NULL;
static void (*orig_attest_assertion)(id, SEL, NSString *, NSData *, void (^)(NSData *, NSError *)) = NULL;

static BOOL cae_attest_isSupported(id self, SEL _cmd) {
    if (orig_attest_isSupported == NULL) return NO;
    BOOL r = orig_attest_isSupported(self, _cmd);
    CAELog(@"[attest] isSupported = %d", r);
    return r;
}

static void cae_attest_generateKey(id self, SEL _cmd, void (^done)(NSString *, NSError *)) {
    CAELog(@"[attest] generateKey");
    if (orig_attest_generateKey == NULL) { if (done) done(nil, nil); return; }
    orig_attest_generateKey(self, _cmd, ^(NSString *kid, NSError *e) {
        CAELog(@"[attest] generateKey -> kid=%@ err=%@", kid, e.localizedDescription);
        if (done) done(kid, e);
    });
}

static void cae_attest_attestKey(id self, SEL _cmd, NSString *kid, NSData *hash,
                                 void (^done)(NSData *, NSError *)) {
    CAELog(@"[attest] attestKey kid=%@ hashLen=%lu", kid, (unsigned long)hash.length);
    if (orig_attest_attestKey == NULL) { if (done) done(nil, nil); return; }
    orig_attest_attestKey(self, _cmd, kid, hash, ^(NSData *obj, NSError *e) {
        CAELog(@"[attest] attestKey -> len=%lu err=%@ (%ld)",
               (unsigned long)obj.length, e.localizedDescription, (long)e.code);
        if (done) done(obj, e);
    });
}

static void cae_attest_assertion(id self, SEL _cmd, NSString *kid, NSData *hash,
                                 void (^done)(NSData *, NSError *)) {
    CAELog(@"[attest] generateAssertion kid=%@", kid);
    if (orig_attest_assertion == NULL) { if (done) done(nil, nil); return; }
    orig_attest_assertion(self, _cmd, kid, hash, ^(NSData *obj, NSError *e) {
        CAELog(@"[attest] assertion -> len=%lu err=%@", (unsigned long)obj.length, e.localizedDescription);
        if (done) done(obj, e);
    });
}

// ═════════════════════════════════════════════════════════════════════════════
//  Helper hook: tự nhận instance hay class method
// ═════════════════════════════════════════════════════════════════════════════
static void CAEHook(Class cls, SEL sel, IMP newImp, IMP *outOrig, const char *tag) {
    if (cls == Nil) {
        CAELog(@"[hook] MISS %s [%s] — class nil", tag, sel_getName(sel));
        return;
    }

    Method m = class_getInstanceMethod(cls, sel);
    const char *kind = "-";

    if (m == NULL) {
        m = class_getClassMethod(cls, sel);
        kind = "+";
    }

    if (m == NULL) {
        CAELog(@"[hook] MISS %c[%@ %s]", kind[0], NSStringFromClass(cls), sel_getName(sel));
        return;
    }

    if (outOrig != NULL && *outOrig == NULL) {
        *outOrig = method_getImplementation(m);
    }
    method_setImplementation(m, newImp);
    CAELog(@"[hook] ok %c[%@ %s]", kind[0], NSStringFromClass(cls), sel_getName(sel));
}

// ═════════════════════════════════════════════════════════════════════════════
//  TẦNG 3 — lớp C (__interpose). MẶC ĐỊNH KHÔNG BUILD.
//  Đây là chỗ đã gây STACK GUARD ở v2.x. Chỉ bật khi bạn đã qua được stage 2
//  và thật sự cần cách ly Keychain. Build thêm -DCAE_WITH_INTERPOSE=1
// ═════════════════════════════════════════════════════════════════════════════
#if CAE_WITH_INTERPOSE

static _Thread_local int tIXDepth = 0;

typedef CAEOSStatus (*CAESecItemAddFn)(CFDictionaryRef, CFTypeRef *);
typedef CAEOSStatus (*CAESecItemCopyFn)(CFDictionaryRef, CFTypeRef *);
typedef CAEOSStatus (*CAESecItemUpdateFn)(CFDictionaryRef, CFDictionaryRef);
typedef CAEOSStatus (*CAESecItemDeleteFn)(CFDictionaryRef);

static CAESecItemAddFn    p_SecItemAdd          = NULL;
static CAESecItemCopyFn   p_SecItemCopyMatching = NULL;
static CAESecItemUpdateFn p_SecItemUpdate       = NULL;
static CAESecItemDeleteFn p_SecItemDelete       = NULL;

extern CAEOSStatus SecItemAdd(CFDictionaryRef, CFTypeRef *);
extern CAEOSStatus SecItemCopyMatching(CFDictionaryRef, CFTypeRef *);
extern CAEOSStatus SecItemUpdate(CFDictionaryRef, CFDictionaryRef);
extern CAEOSStatus SecItemDelete(CFDictionaryRef);

// Gốc: KHÔNG gọi thẳng tên hàm trong thân hàm thay thế (đó là đệ quy vô hạn).
static void *CAEResolveOrig(const char *name, const void *repl, void **cache) {
    if (*cache != NULL) return *cache;

    void *p = dlsym(RTLD_NEXT, name);
    if (p == NULL || p == repl) {
        void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
        if (h != NULL) p = dlsym(h, name);
    }
    if (p == repl) p = NULL;

    if (p == NULL) CAELog(@"[interpose] KHÔNG lấy được gốc của %s", name);
    *cache = p;
    return p;
}

static void CAEResolveKCGroup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (gKCGroupStr.length == 0) {
            @try {
                NSString *ov = [[NSUserDefaults standardUserDefaults] stringForKey:CAE_CFG_KCGROUP];
                if (ov.length > 0) gKCGroupStr = ov;
            } @catch (NSException *e) { (void)e; }
        }

        if (gKCGroupStr.length == 0 && gSecTaskCreateSelf != NULL && gSecTaskEnt != NULL) {
            SecTaskRef t = gSecTaskCreateSelf(kCFAllocatorDefault);
            if (t != NULL) {
                CFTypeRef v = gSecTaskEnt(t, CFSTR("keychain-access-groups"), NULL);
                if (v != NULL && CFGetTypeID(v) == CFArrayGetTypeID()
                    && CFArrayGetCount((CFArrayRef)v) > 0) {
                    CFStringRef s = (CFStringRef)CFArrayGetValueAtIndex((CFArrayRef)v, 0);
                    if (s != NULL && CFGetTypeID(s) == CFStringGetTypeID()) {
                        gKCGroupStr = [NSString stringWithString:(__bridge NSString *)s];
                    }
                }
                if (v != NULL) CFRelease(v);
                CFRelease(t);
            }
        }

        CAELog(@"[kc] isolate=%d group=%@", gKCIsolate,
               gKCGroupStr.length ? gKCGroupStr : @"(nil)");
    });
}

// chỉ đổi khi group hiện tại thuộc Grab; group hệ thống (.token, .identities…) để nguyên
static BOOL CAEIsGrabGroup(NSString *s) {
    if (s.length == 0) return NO;
    if ([s isEqualToString:CAE_REAL_BUNDLE_ID]) return YES;
    if ([s hasPrefix:@"C9YMA892DM."]) return YES;
    if ([s hasPrefix:@"com.grabtaxi"]) return YES;
    if ([s hasPrefix:@"group.com.grabtaxi"]) return YES;
    return NO;
}

static CFMutableDictionaryRef CAECopyWithCloneGroup(CFDictionaryRef in) {
    if (in == NULL || gKCGroupStr.length == 0) return NULL;

    CFTypeRef cur = CFDictionaryGetValue(in, CFSTR("agrp"));
    if (cur != NULL && CFGetTypeID(cur) == CFStringGetTypeID()) {
        if (!CAEIsGrabGroup((__bridge NSString *)cur)) return NULL;   // không phải của Grab
    }

    CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, in);
    if (m == NULL) return NULL;
    CFDictionarySetValue(m, CFSTR("agrp"), (__bridge CFStringRef)gKCGroupStr);
    return m;
}

static CAEOSStatus cae_SecItemAdd(CFDictionaryRef attrs, CFTypeRef *result) {
    if (tIXDepth > 0) return errSecParam;
    void *o = CAEResolveOrig("SecItemAdd", (const void *)&cae_SecItemAdd, (void **)&p_SecItemAdd);
    if (o == NULL) return errSecParam;

    tIXDepth++;
    CFMutableDictionaryRef m = gKCIsolate ? CAECopyWithCloneGroup(attrs) : NULL;
    CAEOSStatus st = ((CAESecItemAddFn)o)(m ? (CFDictionaryRef)m : attrs, result);
    if (m) CFRelease(m);
    tIXDepth--;

    if (st != errSecSuccess && st != errSecDuplicateItem) CAELog(@"[kc] add -> %d", (int)st);
    return st;
}

static CAEOSStatus cae_SecItemCopyMatching(CFDictionaryRef q, CFTypeRef *result) {
    if (tIXDepth > 0) return errSecItemNotFound;
    void *o = CAEResolveOrig("SecItemCopyMatching", (const void *)&cae_SecItemCopyMatching, (void **)&p_SecItemCopyMatching);
    if (o == NULL) return errSecParam;

    tIXDepth++;
    CFMutableDictionaryRef m = gKCIsolate ? CAECopyWithCloneGroup(q) : NULL;
    CAEOSStatus st = ((CAESecItemCopyFn)o)(m ? (CFDictionaryRef)m : q, result);
    if (m) CFRelease(m);
    tIXDepth--;
    return st;
}

static CAEOSStatus cae_SecItemUpdate(CFDictionaryRef q, CFDictionaryRef upd) {
    if (tIXDepth > 0) return errSecParam;
    void *o = CAEResolveOrig("SecItemUpdate", (const void *)&cae_SecItemUpdate, (void **)&p_SecItemUpdate);
    if (o == NULL) return errSecParam;

    tIXDepth++;
    CFMutableDictionaryRef m = gKCIsolate ? CAECopyWithCloneGroup(q) : NULL;
    CAEOSStatus st = ((CAESecItemUpdateFn)o)(m ? (CFDictionaryRef)m : q, upd);
    if (m) CFRelease(m);
    tIXDepth--;
    return st;
}

static CAEOSStatus cae_SecItemDelete(CFDictionaryRef q) {
    if (tIXDepth > 0) return errSecParam;
    void *o = CAEResolveOrig("SecItemDelete", (const void *)&cae_SecItemDelete, (void **)&p_SecItemDelete);
    if (o == NULL) return errSecParam;

    tIXDepth++;
    CFMutableDictionaryRef m = gKCIsolate ? CAECopyWithCloneGroup(q) : NULL;
    CAEOSStatus st = ((CAESecItemDeleteFn)o)(m ? (CFDictionaryRef)m : q);
    if (m) CFRelease(m);
    tIXDepth--;
    return st;
}

// Cặp (replacement, replacee) — đúng dạng dyld quét trong section __interpose
#define CAE_INTERPOSE(_repl, _name)                                          \
    static const struct { const void *r; const void *e; }                    \
    _cae_ix_##_name __attribute__((used, section("__DATA,__interpose")))     \
        = { (const void *)(uintptr_t)&_repl, (const void *)(uintptr_t)&_name };

CAE_INTERPOSE(cae_SecItemAdd,          SecItemAdd)
CAE_INTERPOSE(cae_SecItemCopyMatching, SecItemCopyMatching)
CAE_INTERPOSE(cae_SecItemUpdate,       SecItemUpdate)
CAE_INTERPOSE(cae_SecItemDelete,       SecItemDelete)

#endif // CAE_WITH_INTERPOSE

// ═════════════════════════════════════════════════════════════════════════════
//  CONSTRUCTOR
// ═════════════════════════════════════════════════════════════════════════════
__attribute__((constructor))
static void cae_init(void) {
    @autoreleasepool {
        @try {
            if (getenv("CAE_DISABLE") != NULL) return;

            CAEInitConfig();
            BOOL fromFile = CAEApplyCfgFile();
            CAEMainBundle();                 // cache trước khi hook

            CAELog(@"=== GrabFix v%@ loaded | pid=%d stage=%d cfgfile=%d vid=%@ ===",
                   CAE_VERSION, getpid(), gStage, (int)fromFile, gVIDString);

            // Luôn chạy: đo entitlements thật. Không hook gì.
            CAEDumpIdentity();

            if (gStage >= 1) {
                CAEHook([NSBundle class], @selector(bundleIdentifier),
                        (IMP)cae_bundleIdentifier, (IMP *)&orig_bundleIdentifier, "NSBundle");

                if (gSpoofBid) {
                    CAEHook([NSBundle class], @selector(objectForInfoDictionaryKey:),
                            (IMP)cae_objectForInfoDictionaryKey,
                            (IMP *)&orig_objectForInfoDictionaryKey, "NSBundle");
                    CAEHook([NSBundle class], @selector(infoDictionary),
                            (IMP)cae_infoDictionary, (IMP *)&orig_infoDictionary, "NSBundle");
                }

                Class dev = NSClassFromString(@"UIDevice");
                if (dev != Nil) {
                    CAEHook(dev, @selector(identifierForVendor),
                            (IMP)cae_identifierForVendor, (IMP *)&orig_identifierForVendor, "UIDevice");
                }

                Class att = NSClassFromString(@"DCAppAttestService");
                if (att != Nil) {
                    CAEHook(att, @selector(isSupported),
                            (IMP)cae_attest_isSupported, (IMP *)&orig_attest_isSupported, "attest");
                    CAEHook(att, @selector(generateKeyWithCompletionHandler:),
                            (IMP)cae_attest_generateKey, (IMP *)&orig_attest_generateKey, "attest");
                    CAEHook(att, @selector(attestKey:clientDataHash:completionHandler:),
                            (IMP)cae_attest_attestKey, (IMP *)&orig_attest_attestKey, "attest");
                    CAEHook(att, @selector(generateAssertion:clientDataHash:completionHandler:),
                            (IMP)cae_attest_assertion, (IMP *)&orig_attest_assertion, "attest");
                } else {
                    CAELog(@"[attest] DCAppAttestService chưa có trong process");
                }
            }

            if (gStage >= 2) {
                CAEHook([NSFileManager class],
                        @selector(containerURLForSecurityApplicationGroupIdentifier:),
                        (IMP)cae_groupContainer, (IMP *)&orig_groupContainer, "NSFileManager");
            }

#if CAE_WITH_INTERPOSE
            if (gStage >= 3) {
                CAEResolveIdentity();
                CAEResolveKCGroup();
            }
#endif

            CAELog(@"=== init done | stage=%d | log=%@ ===", gStage, CAELogPath());
        } @catch (NSException *e) {
            CAELog(@"[fatal] init exception: %@", e.reason);
        }
    }
}
