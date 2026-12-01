#import "PKIcli.h"
#import <errno.h>
#import <poll.h>
#import <signal.h>
#import <spawn.h>
#import <sys/wait.h>
#import <mach-o/dyld.h>

extern char **environ;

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
    @synchronized (self) {
        NSUInteger count = args.count;
        char **argv = calloc(count + 2, sizeof(char *));
        argv[0] = strdup("icli");
        for (NSUInteger i = 0; i < count; i++) argv[i + 1] = strdup(args[i].UTF8String);
        int fds[2] = {-1, -1};
        int rc = pipe(fds);
        pid_t pid = 0;
        if (rc == 0) {
            posix_spawn_file_actions_t actions;
            posix_spawn_file_actions_init(&actions);
            posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
            posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO);
            posix_spawn_file_actions_addclose(&actions, fds[0]);
            posix_spawn_file_actions_addclose(&actions, fds[1]);
            rc = posix_spawn(&pid, path.fileSystemRepresentation, &actions, NULL, argv, environ);
            posix_spawn_file_actions_destroy(&actions);
            close(fds[1]);
        }
        for (NSUInteger i = 0; i <= count; i++) free(argv[i]);
        free(argv);
        if (rc != 0) {
            if (fds[0] >= 0) close(fds[0]);
            return @{@"_exit": @126, @"error": @"spawn_failed", @"message": [NSString stringWithFormat:@"could not start icli (%d)", rc]};
        }
        NSMutableData *out = [NSMutableData data];
        NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + seconds;
        BOOL timedOut = NO;
        char chunk[16384];
        for (;;) {
            NSTimeInterval left = deadline - [NSDate timeIntervalSinceReferenceDate];
            if (left <= 0) { timedOut = YES; break; }
            struct pollfd watch = {fds[0], POLLIN, 0};
            int ready = poll(&watch, 1, (int)(left * 1000));
            if (ready < 0 && errno == EINTR) continue;
            if (ready == 0) { timedOut = YES; break; }
            if (ready < 0) break;
            ssize_t got = read(fds[0], chunk, sizeof(chunk));
            if (got <= 0) break;
            [out appendBytes:chunk length:(NSUInteger)got];
        }
        close(fds[0]);
        if (timedOut) kill(pid, SIGKILL);
        int status = 0;
        waitpid(pid, &status, 0);
        int code = timedOut ? 124 : (WIFEXITED(status) ? WEXITSTATUS(status) : 1);
        NSString *text = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"";
        NSRange brace = [text rangeOfString:@"{"];
        id parsed = nil;
        if (brace.location != NSNotFound) {
            NSData *json = [[text substringFromIndex:brace.location] dataUsingEncoding:NSUTF8StringEncoding];
            parsed = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
        }
        BOOL isDictionary = [parsed isKindOfClass:[NSDictionary class]];
        NSMutableDictionary *result = isDictionary ? [parsed mutableCopy] : [NSMutableDictionary dictionary];
        result[@"_exit"] = @(code);
        if (timedOut) {
            result[@"error"] = @"timeout";
            result[@"message"] = @"icli did not finish in time";
        } else if (!isDictionary && code != 0) {
            result[@"error"] = @"failed";
            result[@"message"] = text.length > 200 ? [text substringToIndex:200] : text;
        }
        return result;
    }
}

@end
