#import "PKRoutes.h"
#import "PKIcli.h"
#import "PKInput.h"
#import "PKTranslate.h"

@implementation PKRoutes

+ (NSDictionary *)reply:(NSInteger)status value:(id)value {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"value": value ?: [NSNull null]} options:0 error:nil];
    return @{@"status": @(status), @"body": data ?: [NSData data]};
}

+ (NSDictionary *)success:(id)value {
    return [self reply:200 value:value];
}

+ (NSDictionary *)fail:(NSString *)code message:(NSString *)message status:(NSInteger)status {
    return [self reply:status value:@{@"error": code, @"message": message ?: @""}];
}

+ (NSString *)why:(NSDictionary *)r {
    id text = r[@"message"] ?: r[@"error"];
    return [text isKindOfClass:[NSString class]] ? text : @"icli failed";
}

+ (NSDictionary *)finish:(NSDictionary *)r {
    if ([PKIcli ok:r]) return [self success:[NSNull null]];
    return [self fail:@"unknown error" message:[@"not sent: " stringByAppendingString:[self why:r]] status:500];
}

+ (NSString *)num:(id)value {
    return [NSString stringWithFormat:@"%.2f", [value doubleValue]];
}

// /session/<id>/wda/tap -> /wda/tap, /session/<id>/element/<id>/rect -> /element/rect, query dropped.
+ (NSString *)normalized:(NSString *)path {
    NSString *route = path;
    NSRange query = [route rangeOfString:@"?"];
    if (query.location != NSNotFound) route = [route substringToIndex:query.location];
    if ([route hasPrefix:@"/session/"]) {
        NSString *rest = [route substringFromIndex:9];
        NSRange slash = [rest rangeOfString:@"/"];
        route = slash.location == NSNotFound ? @"/session" : [rest substringFromIndex:slash.location];
    }
    NSArray<NSString *> *parts = [route componentsSeparatedByString:@"/"];
    if (parts.count >= 4 && [parts[1] isEqualToString:@"element"] && ![parts[2] isEqualToString:@"active"]) {
        NSArray *tail = [parts subarrayWithRange:NSMakeRange(3, parts.count - 3)];
        route = [@"/element/" stringByAppendingString:[tail componentsJoinedByString:@"/"]];
    }
    return route;
}

+ (NSDictionary *)handleMethod:(NSString *)method path:(NSString *)path body:(NSDictionary *)body {
    NSString *key = [NSString stringWithFormat:@"%@ %@", method, [self normalized:path]];
    if ([key isEqualToString:@"GET /status"]) {
        return [self success:@{@"ready": @YES, @"state": @"success", @"message": @"pokiautod via icli"}];
    }
    if ([key isEqualToString:@"GET /poki/diag"]) {
        return [self success:@{@"icli": [PKIcli path] ?: @"not found", @"screen": [PKIcli run:@[@"screen", @"info"]]}];
    }
    if ([key isEqualToString:@"POST /session"]) {
        return [self success:@{@"sessionId": @"pokid", @"capabilities": @{}}];
    }
    if ([key isEqualToString:@"DELETE /session"] || [key isEqualToString:@"GET /wda/shutdown"]) {
        return [self success:[NSNull null]];
    }
    if ([key isEqualToString:@"POST /appium/settings"]) {
        return [self success:@{}];
    }
    if ([key isEqualToString:@"GET /screenshot"]) {
        NSDictionary *r = [PKIcli run:@[@"screen", @"shot", @"--base64"] timeout:30];
        if ([PKIcli ok:r] && [r[@"data"] isKindOfClass:[NSString class]]) return [self success:r[@"data"]];
        return [self fail:@"unable to capture screen" message:[self why:r] status:500];
    }
    if ([key isEqualToString:@"GET /wda/screen"]) {
        NSDictionary *r = [PKIcli run:@[@"screen", @"info"]];
        if (!r[@"width"] || !r[@"height"]) return [self fail:@"unknown error" message:[self why:r] status:500];
        return [self success:@{@"screenSize": @{@"width": r[@"width"], @"height": r[@"height"]}}];
    }
    if ([key isEqualToString:@"GET /wda/locked"]) {
        NSDictionary *r = [PKIcli run:@[@"screen", @"info"]];
        BOOL locked = [r[@"locked"] boolValue] || [r[@"screen_off"] boolValue];
        return [self success:locked ? @YES : @NO];
    }
    if ([key isEqualToString:@"GET /wda/activeAppInfo"]) {
        NSDictionary *r = [PKIcli run:@[@"app", @"frontmost"]];
        id bundle = r[@"bundle_id"];
        return [self success:@{@"bundleId": [bundle isKindOfClass:[NSString class]] ? bundle : @"", @"name": @"", @"pid": @0}];
    }
    if ([key isEqualToString:@"POST /wda/homescreen"]) return [self finish:[PKIcli run:@[@"button", @"home"]]];
    if ([key isEqualToString:@"POST /wda/lock"]) return [self finish:[PKIcli run:@[@"button", @"power"]]];
    if ([key isEqualToString:@"POST /wda/pressButton"]) {
        NSDictionary *names = @{@"home": @"home", @"lock": @"power", @"power": @"power", @"volumeup": @"volume-up", @"volumedown": @"volume-down"};
        NSString *button = names[[[NSString stringWithFormat:@"%@", body[@"name"] ?: @""] lowercaseString]];
        if (!button) return [self fail:@"invalid argument" message:@"this button is not supported" status:400];
        return [self finish:[PKIcli run:@[@"button", button]]];
    }
    if ([key isEqualToString:@"POST /wda/apps/launch"] || [key isEqualToString:@"POST /wda/apps/activate"] || [key isEqualToString:@"POST /wda/apps/terminate"]) {
        id bundle = body[@"bundleId"];
        if (![bundle isKindOfClass:[NSString class]] || [bundle length] == 0) return [self fail:@"invalid argument" message:@"bundleId is needed" status:400];
        NSArray *args = [key hasSuffix:@"terminate"] ? @[@"app", @"kill", bundle, @"--force"] : @[@"app", @"launch", bundle];
        return [self finish:[PKIcli run:args timeout:20]];
    }
    if ([key isEqualToString:@"GET /source"]) {
        NSDictionary *r = [PKIcli run:@[@"ui", @"tree", @"--max-elements", @"400"] timeout:30];
        id elements = r[@"elements"];
        if (![PKIcli ok:r] || ![elements isKindOfClass:[NSArray class]]) {
            return [self fail:@"unknown error" message:[@"no element tree: " stringByAppendingString:[self why:r]] status:500];
        }
        return [self success:[PKTranslate sourceXMLFromElements:elements]];
    }
    if ([key isEqualToString:@"POST /wda/getPasteboard"]) {
        NSDictionary *r = [PKIcli run:@[@"clipboard", @"get"]];
        id text = r[@"text"];
        NSString *plain = [text isKindOfClass:[NSString class]] ? text : @"";
        return [self success:[[plain dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]];
    }
    if ([key isEqualToString:@"POST /wda/setPasteboard"]) {
        id encoded = body[@"content"];
        NSData *data = [encoded isKindOfClass:[NSString class]] ? [[NSData alloc] initWithBase64EncodedString:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (!text) return [self fail:@"invalid argument" message:@"content must be base64 text" status:400];
        return [self finish:[PKIcli run:@[@"clipboard", @"set", @"--", text]]];
    }
    NSDictionary *input = [PKInput handle:key body:body];
    if (input) return input;
    if ([key hasPrefix:@"GET /element/"] || [key hasPrefix:@"POST /element/"]) {
        return [self fail:@"no such element" message:@"the jailbreak backend does not track elements" status:404];
    }
    return [self fail:@"unknown command" message:key status:404];
}

@end
