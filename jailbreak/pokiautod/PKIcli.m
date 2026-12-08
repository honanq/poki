#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double PKMonotonicSeconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

// EOF can precede process exit, so both share the same deadline.
static int PKCollectIcli(pid_t pid, int fd, double seconds,
                         void (*append)(void *, const char *, size_t), void *context, bool *timedOut) {
    double deadline = PKMonotonicSeconds() + seconds;
    struct pollfd watch = {fd, POLLIN, 0};
    int exitCheckMs = 1;
    int status;
    char chunk[16384];
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0) {
        for (;;) {
            double leftMs = (deadline - PKMonotonicSeconds()) * 1000;
            if (!(leftMs > 0)) { *timedOut = true; break; }
            int waitMs = leftMs >= INT_MAX ? INT_MAX : (int)leftMs + 1;
            if (watch.fd >= 0) {
                ssize_t got = read(fd, chunk, sizeof(chunk));
                if (got > 0) { append(context, chunk, (size_t)got); continue; }
                if (got == 0) { watch.fd = -1; continue; }
                if (errno == EINTR) continue;
                if (errno != EAGAIN && errno != EWOULDBLOCK) break;
            } else {
                pid_t waited = waitpid(pid, &status, WNOHANG);
                if (waited == pid) {
                    if (WIFEXITED(status)) return WEXITSTATUS(status);
                    if (WIFSIGNALED(status)) return 1;
                    continue;
                }
                if (waited < 0) {
                    if (errno == EINTR) continue;
                    return 1;
                }
                if (waitMs > exitCheckMs) waitMs = exitCheckMs;
                if (exitCheckMs < 8) exitCheckMs *= 2;
            }
            if (poll(&watch, 1, waitMs) < 0 && errno != EINTR) break;
        }
    }
    kill(pid, SIGKILL);
    for (;;) {
        pid_t waited = waitpid(pid, &status, 0);
        if (waited == pid && (WIFEXITED(status) || WIFSIGNALED(status))) break;
        if (waited < 0 && errno != EINTR) break;
    }
    return *timedOut ? 124 : 1;
}

#ifdef __APPLE__
#include <spawn.h>
extern char **environ;

static int PKSpawnIcli(const char *path, char **argv, pid_t *pid, int *readFD) {
    int fds[2];
    if (pipe(fds) < 0) return errno;
    posix_spawn_file_actions_t actions;
    int rc = posix_spawn_file_actions_init(&actions);
    if (rc == 0) {
        // Preserve an open, inheritable stdin (including launchd's /dev/null).
        if (fds[0] != STDIN_FILENO) {
            int stdinFlags = fcntl(STDIN_FILENO, F_GETFD);
            if (stdinFlags < 0) rc = errno;
            else if (!(stdinFlags & FD_CLOEXEC)) rc = posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO);
        }
        if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
        if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO);
        if (rc == 0 && fds[1] > STDERR_FILENO) rc = posix_spawn_file_actions_addclose(&actions, fds[1]);
        posix_spawnattr_t attr;
        if (rc == 0 && (rc = posix_spawnattr_init(&attr)) == 0) {
            // Concurrent spawns must never inherit another command's pipe writer.
            rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
            if (rc == 0) rc = posix_spawn(pid, path, &actions, &attr, argv, environ);
            posix_spawnattr_destroy(&attr);
        }
        posix_spawn_file_actions_destroy(&actions);
    }
    close(fds[1]);
    if (rc == 0) *readFD = fds[0];
    else close(fds[0]);
    return rc;
}
#endif

#ifdef __OBJC__
#import "PKIcli.h"
#import "PKReadGate.h"
#import <mach-o/dyld.h>

static void PKAppendIcliOutput(void *context, const char *bytes, size_t length) {
    [(__bridge NSMutableData *)context appendBytes:bytes length:length];
}

@implementation PKIcli

// icli lives in the RootHide jbroot. The daemon's own path says where: <jbroot>/usr/libexec/pokiautod.
+ (NSString *)path {
    static NSString *found;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        char buf[4096];
        uint32_t size = sizeof(buf);
        if (_NSGetExecutablePath(buf, &size) == 0) {
            NSString *exe = [[NSString stringWithUTF8String:buf] stringByResolvingSymlinksInPath];
            NSRange at = [exe rangeOfString:@"/usr/libexec/pokiautod"];
            if (at.location != NSNotFound) {
                [candidates addObject:[[exe substringToIndex:at.location] stringByAppendingString:@"/usr/bin/icli"]];
            }
        }
        NSString *apps = @"/var/containers/Bundle/Application";
        for (NSString *name in [fm contentsOfDirectoryAtPath:apps error:nil]) {
            if ([name hasPrefix:@".jbroot-"]) {
                [candidates addObject:[NSString stringWithFormat:@"%@/%@/usr/bin/icli", apps, name]];
            }
        }
        [candidates addObject:@"/var/jb/usr/bin/icli"];
        [candidates addObject:@"/usr/bin/icli"];
        for (NSString *candidate in candidates) {
            if ([fm isExecutableFileAtPath:candidate]) {
                found = candidate;
                break;
            }
        }
    });
    return found;
}

+ (BOOL)ok:(NSDictionary *)result {
    return [result[@"_exit"] intValue] == 0 && result[@"error"] == nil;
}

+ (NSDictionary *)run:(NSArray<NSString *> *)args {
    return [self run:args timeout:20];
}

+ (NSDictionary *)run:(NSArray<NSString *> *)args timeout:(NSTimeInterval)seconds {
    NSString *path = [self path];
    if (!path) return @{@"_exit": @127, @"error": @"icli_not_found", @"message": @"icli was not found under the jailbreak root"};
    NSUInteger count = args.count;
    char **argv = calloc(count + 2, sizeof(char *));
    if (!argv) return @{@"_exit": @126, @"error": @"spawn_failed", @"message": @"could not allocate arguments"};
    for (NSUInteger i = 0; i <= count; i++) {
        const char *argument = i == 0 ? "icli" : args[i - 1].UTF8String;
        argv[i] = argument ? strdup(argument) : NULL;
        if (!argv[i]) {
            for (NSUInteger j = 0; j < i; j++) free(argv[j]);
            free(argv);
            return @{@"_exit": @126, @"error": @"spawn_failed", @"message": @"could not prepare arguments"};
        }
    }
    static PKReadGate gate = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER};
    PKCommandAccess access = PKAccessFor(count, (const char *const *)(argv + 1));
    double queued = PKMonotonicSeconds();
    PKEnter(&gate, access);
    double began = PKMonotonicSeconds();
    @try {
        int readFD;
        pid_t pid;
        int rc = PKSpawnIcli(path.fileSystemRepresentation, argv, &pid, &readFD);
        for (NSUInteger i = 0; i <= count; i++) free(argv[i]);
        free(argv);
        if (rc != 0) {
            return @{@"_exit": @126, @"error": @"spawn_failed", @"message": [NSString stringWithFormat:@"could not start icli (%d)", rc]};
        }
        NSMutableData *out = [NSMutableData data];
        bool timedOut = false;
        int code = PKCollectIcli(pid, readFD, seconds, PKAppendIcliOutput, (__bridge void *)out, &timedOut);
        close(readFD);
        // A screenshot is already UTF-8 JSON. Do not transcode the entire base64 payload twice.
        const char *bytes = out.bytes;
        const char *brace = out.length ? memchr(bytes, '{', out.length) : NULL;
        id parsed = nil;
        if (brace) {
            NSUInteger offset = (NSUInteger)(brace - bytes);
            NSData *json = offset ? [out subdataWithRange:NSMakeRange(offset, out.length - offset)] : out;
            parsed = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
        }
        BOOL isDictionary = [parsed isKindOfClass:[NSDictionary class]];
        NSMutableDictionary *result = isDictionary ? [parsed mutableCopy] : [NSMutableDictionary dictionary];
        result[@"_exit"] = @(code);
        if (timedOut) {
            result[@"error"] = @"timeout";
            result[@"message"] = @"icli did not finish in time";
        } else if (!isDictionary && code != 0) {
            NSString *text = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"";
            result[@"error"] = @"failed";
            result[@"message"] = text.length > 200 ? [text substringToIndex:200] : text;
        }
        return result;
    } @finally {
        PKLeave(&gate, access);
        double ended = PKMonotonicSeconds();
        if (ended - queued >= 0.5) {
            NSString *kind = access == PKPicture ? @"picture" : (access == PKSceneRead ? @"scene" : @"exclusive");
            NSLog(@"[pokiautod] %@ queue_ms=%.0f work_ms=%.0f", kind, (began - queued) * 1000, (ended - began) * 1000);
        }
    }
}

@end
#endif
