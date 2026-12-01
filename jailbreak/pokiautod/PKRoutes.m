#import "PKRoutes.h"
#import <spawn.h>
#import <sys/wait.h>

@implementation PKRoutes

+ (NSDictionary *)handleMethod:(NSString *)method path:(NSString *)path body:(NSDictionary *)body token:(NSString *)expectedToken {
    // 验证 token（除了 /status）
    if (![path isEqualToString:@"/status"]) {
        NSString *authHeader = body[@"X-Poki-Token"];
        if (!authHeader || ![authHeader isEqualToString:expectedToken]) {
            return [self errorResponse:401 message:@"unauthorized"];
        }
    }
    
    // 路由
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/status"]) {
        return [self handleStatus];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/session"]) {
        return [self handleCreateSession];
    }
    if ([method isEqualToString:@"DELETE"] && [path hasPrefix:@"/session/"]) {
        return [self handleDeleteSession];
    }
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/screenshot"]) {
        return [self handleScreenshot];
    }
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/wda/screen"]) {
        return [self handleScreenInfo];
    }
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/wda/locked"]) {
        return [self handleLocked];
    }
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/wda/activeAppInfo"]) {
        return [self handleActiveApp];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/tap"]) {
        return [self handleTap:body];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/touchAndHold"]) {
        return [self handleLongPress:body];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/actions"]) {
        return [self handleActions:body];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/keys"]) {
        return [self handleKeys:body];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/homescreen"]) {
        return [self handleHomeButton];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/apps/launch"]) {
        return [self handleLaunchApp:body];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/apps/activate"]) {
        return [self handleLaunchApp:body]; // icli 不区分 launch 和 activate
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/apps/terminate"]) {
        return [self handleKillApp:body];
    }
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/source"]) {
        return [self handleSource];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/getPasteboard"]) {
        return [self handleGetClipboard];
    }
    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/wda/setPasteboard"]) {
        return [self handleSetClipboard:body];
    }
    if ([method isEqualToString:@"POST"] && [path containsString:@"/appium/settings"]) {
        // PokiCore 会设置快照深度，我们忽略
        return [self successResponse:@{}];
    }
    
    return [self errorResponse:404 message:[NSString stringWithFormat:@"unknown route: %@ %@", method, path]];
}

+ (NSDictionary *)handleStatus {
    // WDA 的 /status 返回 sessionId 和能力
    return [self successResponse:@{@"sessionId": @"pokid-static", @"ready": @YES, @"message": @"Poki automation via icli"}];
}

+ (NSDictionary *)handleCreateSession {
    return [self successResponse:@{@"sessionId": @"pokid-static"}];
}

+ (NSDictionary *)handleDeleteSession {
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleScreenshot {
    NSDictionary *result = [self runIcli:@[@"screen", @"shot", @"--base64"]];
    if (!result[@"data"]) {
        return [self errorResponse:500 message:@"screenshot failed"];
    }
    // WDA 返回 base64 字符串
    return [self successResponse:result[@"data"]];
}

+ (NSDictionary *)handleScreenInfo {
    NSDictionary *result = [self runIcli:@[@"screen", @"info"]];
    if (!result[@"width"] || !result[@"height"]) {
        return [self errorResponse:500 message:@"screen info failed"];
    }
    // WDA 格式: {"screenSize": {"width": ..., "height": ...}}
    return [self successResponse:@{
        @"screenSize": @{
            @"width": result[@"width"],
            @"height": result[@"height"]
        }
    }];
}

+ (NSDictionary *)handleLocked {
    NSDictionary *result = [self runIcli:@[@"screen", @"info"]];
    // 返回布尔值
    BOOL locked = [result[@"locked"] boolValue];
    return [self successResponse:@(locked)];
}

+ (NSDictionary *)handleActiveApp {
    NSDictionary *result = [self runIcli:@[@"app", @"frontmost"]];
    NSString *bundleID = result[@"bundle_id"] ?: @"";
    // WDA 格式: {"bundleId": "...", "name": "...", "pid": ...}
    return [self successResponse:@{
        @"bundleId": bundleID,
        @"name": @"",
        @"pid": result[@"pid"] ?: @0
    }];
}

+ (NSDictionary *)handleTap:(NSDictionary *)body {
    NSNumber *x = body[@"x"];
    NSNumber *y = body[@"y"];
    if (!x || !y) return [self errorResponse:400 message:@"x and y required"];
    
    [self runIcli:@[@"screen", @"tap", x.stringValue, y.stringValue]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleLongPress:(NSDictionary *)body {
    NSNumber *x = body[@"x"];
    NSNumber *y = body[@"y"];
    NSNumber *duration = body[@"duration"] ?: @1.0;
    if (!x || !y) return [self errorResponse:400 message:@"x and y required"];
    
    [self runIcli:@[@"screen", @"long-press", x.stringValue, y.stringValue, @"--seconds", duration.stringValue]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleActions:(NSDictionary *)body {
    // W3C actions: 解析 pointerMove/pointerDown/pointerUp
    NSArray *actions = body[@"actions"];
    if (!actions || actions.count == 0) {
        return [self errorResponse:400 message:@"no actions"];
    }
    
    // 只处理第一个 finger（简化）
    NSDictionary *source = actions.firstObject;
    NSArray *steps = source[@"actions"];
    if (!steps) return [self errorResponse:400 message:@"no steps"];
    
    // 转成 touch-sequence
    NSMutableArray *events = [NSMutableArray array];
    NSString *phase = nil;
    double x = 0, y = 0;
    
    for (NSDictionary *step in steps) {
        NSString *type = step[@"type"];
        if ([type isEqualToString:@"pointerMove"]) {
            x = [step[@"x"] doubleValue];
            y = [step[@"y"] doubleValue];
            double duration = [step[@"duration"] doubleValue] / 1000.0;
            if (phase) {
                [events addObject:@{@"phase": @"move", @"x": @(x), @"y": @(y), @"delay_ms": @(duration * 1000)}];
            }
        } else if ([type isEqualToString:@"pointerDown"]) {
            phase = @"down";
            [events addObject:@{@"phase": @"down", @"x": @(x), @"y": @(y), @"delay_ms": @0}];
        } else if ([type isEqualToString:@"pointerUp"]) {
            [events addObject:@{@"phase": @"up", @"x": @(x), @"y": @(y), @"delay_ms": @0}];
            phase = nil;
        } else if ([type isEqualToString:@"pause"]) {
            double duration = [step[@"duration"] doubleValue] / 1000.0;
            if (phase && events.count > 0) {
                NSMutableDictionary *last = [events.lastObject mutableCopy];
                last[@"delay_ms"] = @([last[@"delay_ms"] doubleValue] + duration * 1000);
                events[events.count - 1] = last;
            }
        }
    }
    
    if (events.count == 0) return [self errorResponse:400 message:@"no events"];
    
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:events options:0 error:nil];
    NSString *jsonString = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    [self runIcli:@[@"screen", @"touch-sequence", @"--events", jsonString]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleKeys:(NSDictionary *)body {
    NSArray *value = body[@"value"];
    if (!value) return [self errorResponse:400 message:@"value required"];
    NSString *text = [value componentsJoinedByString:@""];
    if (text.length == 0) return [self successResponse:[NSNull null]];
    
    [self runIcli:@[@"input", @"paste", text]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleHomeButton {
    [self runIcli:@[@"button", @"home"]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleLaunchApp:(NSDictionary *)body {
    NSString *bundleID = body[@"bundleId"];
    if (!bundleID) return [self errorResponse:400 message:@"bundleId required"];
    
    [self runIcli:@[@"app", @"launch", bundleID]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleKillApp:(NSDictionary *)body {
    NSString *bundleID = body[@"bundleId"];
    if (!bundleID) return [self errorResponse:400 message:@"bundleId required"];
    
    [self runIcli:@[@"app", @"kill", bundleID, @"--force"]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)handleSource {
    NSDictionary *result = [self runIcli:@[@"ui", @"tree", @"--max-elements", @"250"]];
    NSArray *elements = result[@"elements"];
    if (!elements) return [self errorResponse:500 message:@"ui tree failed"];
    
    // 转成 WDA 的 XML 格式（简化：只返回 JSON）
    // PokiCore 也支持 JSON source
    return [self successResponse:@{@"tree": elements}];
}

+ (NSDictionary *)handleGetClipboard {
    // icli clipboard get 返回 {"text": "..."}
    NSDictionary *result = [self runIcli:@[@"clipboard", @"get"]];
    NSString *text = result[@"text"] ?: @"";
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSString *base64 = [data base64EncodedStringWithOptions:0];
    return [self successResponse:base64];
}

+ (NSDictionary *)handleSetClipboard:(NSDictionary *)body {
    NSString *base64 = body[@"content"];
    if (!base64) return [self errorResponse:400 message:@"content required"];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return [self errorResponse:400 message:@"invalid base64"];
    
    [self runIcli:@[@"clipboard", @"set", text]];
    return [self successResponse:[NSNull null]];
}

+ (NSDictionary *)runIcli:(NSArray<NSString *> *)args {
    // 使用 posix_spawn（iOS 上 NSTask 不可用）
    NSMutableArray *argv = [NSMutableArray arrayWithObject:@"icli"];
    [argv addObjectsFromArray:args];
    
    const char **cargv = malloc(sizeof(char *) * (argv.count + 1));
    for (NSUInteger i = 0; i < argv.count; i++) {
        cargv[i] = [argv[i] UTF8String];
    }
    cargv[argv.count] = NULL;
    
    int pipefd[2];
    pipe(pipefd);
    
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    posix_spawn_file_actions_addclose(&actions, pipefd[1]);
    
    pid_t pid;
    int status = posix_spawn(&pid, "/usr/bin/icli", &actions, NULL, (char *const *)cargv, NULL);
    posix_spawn_file_actions_destroy(&actions);
    free(cargv);
    
    close(pipefd[1]);
    
    if (status != 0) {
        close(pipefd[0]);
        return @{};
    }
    
    NSMutableData *data = [NSMutableData data];
    char buffer[4096];
    ssize_t n;
    while ((n = read(pipefd[0], buffer, sizeof(buffer))) > 0) {
        [data appendBytes:buffer length:n];
    }
    close(pipefd[0]);
    
    waitpid(pid, NULL, 0);
    
    if (data.length == 0) return @{};
    
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return result ?: @{};
}

+ (NSDictionary *)successResponse:(id)value {
    NSDictionary *body = @{@"value": value ?: [NSNull null]};
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    return @{@"status": @200, @"body": data};
}

+ (NSDictionary *)errorResponse:(NSInteger)status message:(NSString *)message {
    NSDictionary *body = @{@"value": @{@"error": @"unknown error", @"message": message}};
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    return @{@"status": @(status), @"body": data};
}

@end
