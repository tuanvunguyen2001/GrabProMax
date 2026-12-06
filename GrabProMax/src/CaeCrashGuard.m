// ─────────────────────────────────────────────────────────────────────────────
// CaeCrashGuard.m — tầng pháp y crash cho GrabFix (v3.1)
//
// Trả lời: "nếu vẫn văng thì biết chết ở đâu" — không cần Mac, không cần Xcode.
// Chỉ dùng Foundation. KHÔNG dùng __interpose (bài học STACK GUARD 0.17s).
//
// Build:
//   clang -dynamiclib -arch arm64 -mios-version-min=15.0 -fobjc-arc \
//     -framework Foundation -Wl,-undefined,dynamic_lookup \
//     -install_name @executable_path/Frameworks/libCaeGuard.dylib \
//     -O2 -o libCaeGuard.dylib CaeCrashGuard.m
//
// Ghi ra: <App Documents>/cae_guard.log   (log lần trước: cae_guard.prev.log)
// Env:  CAE_HB=1   bật heartbeat 2s/lần (mặc định tắt)
// ─────────────────────────────────────────────────────────────────────────────

#import <Foundation/Foundation.h>
#include <signal.h>
#include <ucontext.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdarg.h>
#include <pthread.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <sys/param.h>
#include <sys/time.h>

#define CAE_MAX_FRAMES 96

static char          gLogPath[MAXPATHLEN];
static int           gFd            = -1;
static intptr_t      gSlide         = 0;
static uintptr_t     gTextBase      = 0;
static volatile int  gInHandler     = 0;
static volatile const char *gStage  = "boot";

// ── ghi thô, chỉ dùng syscall (an toàn trong signal handler) ──────────────────
static void gw(const char *s, size_t n) {
    if (gFd < 0 || !s || !n) return;
    ssize_t r = write(gFd, s, n);
    (void)r;
}
static void gs(const char *s) { if (s) gw(s, strlen(s)); }

// ── API cho dylib khác gọi để đánh dấu mốc ───────────────────────────────────
void CAEGuardStage(const char *name) {
    if (!name) return;
    gStage = name;
    char buf[192];
    int n = snprintf(buf, sizeof buf, "[stage] %s\n", name);
    if (n > 0) {
        gw(buf, (size_t)((n < (int)sizeof buf) ? n : (int)sizeof buf - 1));
        fsync(gFd);
    }
}

void CAEGuardMark(const char *fmt, ...) {
    if (!fmt) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t m = (n < (int)sizeof buf) ? (size_t)n : (size_t)sizeof buf - 1;
        gw(buf, m);
        gw("\n", 1);
    }
}

// ── signal handler trên stack riêng (bắt được cả tràn stack) ─────────────────
static void cae_dump_fp(uint64_t fp) {
    gs("[FP]");
    char line[64];
    uint64_t f = fp;
    int cnt = 0;
    while (f && cnt < CAE_MAX_FRAMES) {
        if ((f & 7) != 0) break;                        // không align 8 = rác
        if (f < 0x100000000ULL) break;                  // dưới vùng user 64-bit
        if (f > 0x0000FFFFFFFFFFFFULL) break;           // trên 48-bit = rác
        uint64_t *fr = (uint64_t *)f;
        uint64_t next = fr[0];
        uint64_t ret  = fr[1];
        if (!ret) break;
        int n = snprintf(line, sizeof line, " 0x%llx", (unsigned long long)ret);
        if (n > 0) gw(line, (size_t)((n < (int)sizeof line) ? n : (int)sizeof line - 1));
        if (next <= f) break;
        f = next;
        cnt++;
    }
    gs("\n");
}

static void cae_sig(int sig, siginfo_t *si, void *uctx) {
    if (gInHandler) {
        signal(sig, SIG_DFL);
        return;
    }
    gInHandler = 1;

    uint64_t addr = (uint64_t)(uintptr_t)(si ? si->si_addr : 0);
    uint64_t pc = 0, lr = 0, fp = 0, sp = 0;
#if defined(__arm64__)
    if (uctx) {
        ucontext_t *uc = (ucontext_t *)uctx;
        pc = (uint64_t)uc->uc_mcontext->__ss.__pc;
        lr = (uint64_t)uc->uc_mcontext->__ss.__lr;
        fp = (uint64_t)uc->uc_mcontext->__ss.__fp;
        sp = (uint64_t)uc->uc_mcontext->__ss.__sp;
    }
#endif
    const char *nm = "?";
    switch (sig) {
        case SIGSEGV: nm = "SEGV"; break;
        case SIGBUS:  nm = "BUS";  break;
        case SIGABRT: nm = "ABRT"; break;
        case SIGILL:  nm = "ILL";  break;
        case SIGFPE:  nm = "FPE";  break;
        case SIGTRAP: nm = "TRAP"; break;
        case SIGSYS:  nm = "SYS";  break;
        default: break;
    }

    char line[512];
    int n = snprintf(line, sizeof line,
        "\n[CRASH] sig=%d(%s) addr=0x%llx pc=0x%llx lr=0x%llx sp=0x%llx fp=0x%llx "
        "textbase=0x%llx slide=0x%llx stage=%s\n",
        sig, nm,
        (unsigned long long)addr, (unsigned long long)pc, (unsigned long long)lr,
        (unsigned long long)sp,   (unsigned long long)fp,
        (unsigned long long)gTextBase, (unsigned long long)gSlide, gStage);
    if (n > 0) gw(line, (size_t)((n < (int)sizeof line) ? n : (int)sizeof line - 1));

    cae_dump_fp(fp);
    gs("[CRASHEND]\n");
    fsync(gFd);

    signal(sig, SIG_DFL);
    raise(sig);
}

static void cae_setup_signals(void) {
    // stack riêng: tràn stack thì handler vẫn chạy được (nếu không sẽ im lặng)
    static char *alt = NULL;
    size_t sz = 128 * 1024;
    alt = (char *)malloc(sz);
    if (alt) {
        stack_t ss;
        memset(&ss, 0, sizeof ss);
        ss.ss_sp = alt;
        ss.ss_size = sz;
        ss.ss_flags = 0;
        sigaltstack(&ss, NULL);
    }

    const int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP, SIGSYS };
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = cae_sig;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
}

static void cae_atexit(void) {
    char l[192];
    int n = snprintf(l, sizeof l, "[atexit] stage=%s\n", gStage);
    if (n > 0) gw(l, (size_t)((n < (int)sizeof l) ? n : (int)sizeof l - 1));
    fsync(gFd);
}

static void *cae_heartbeat(void *arg) {
    (void)arg;
    int t = 0;
    for (;;) {
        sleep(2);
        t += 2;
        if (gInHandler) continue;
        char l[128];
        int n = snprintf(l, sizeof l, "[hb] t=%ds stage=%s\n", t, gStage);
        if (n > 0) gw(l, (size_t)((n < (int)sizeof l) ? n : (int)sizeof l - 1));
    }
    return NULL;
}

__attribute__((constructor))
static void cae_guard_init(void) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                            NSUserDomainMask, YES);
        NSString *doc = dirs.count ? (NSString *)dirs[0] : NSTemporaryDirectory();
        NSString *cur  = [doc stringByAppendingPathComponent:@"cae_guard.log"];
        NSString *prev = [doc stringByAppendingPathComponent:@"cae_guard.prev.log"];

        strlcpy(gLogPath, cur.fileSystemRepresentation, sizeof gLogPath);

        [fm removeItemAtPath:prev error:NULL];
        [fm moveItemAtPath:cur toPath:prev error:NULL];

        gFd = open(gLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (gFd < 0) return;

        gSlide = _dyld_get_image_vmaddr_slide(0);
        const struct mach_header *mh = _dyld_get_image_header(0);
        gTextBase = (uintptr_t)mh;

        char line[320];
        int n = snprintf(line, sizeof line,
            "=== CaeCrashGuard v3.1 boot pid=%d textbase=0x%llx slide=0x%llx ios=%s ===\n",
            getpid(), (unsigned long long)gTextBase, (unsigned long long)gSlide,
            [[[NSProcessInfo processInfo] operatingSystemVersionString] UTF8String]);
        if (n > 0) gw(line, (size_t)((n < (int)sizeof line) ? n : (int)sizeof line - 1));
        fsync(gFd);

        cae_setup_signals();
        atexit(cae_atexit);

        if (getenv("CAE_HB") != NULL) {
            pthread_t th;
            if (pthread_create(&th, NULL, cae_heartbeat, NULL) == 0) {
                pthread_detach(th);
            }
        }

        CAEGuardStage("guard-ready");
    }
}
