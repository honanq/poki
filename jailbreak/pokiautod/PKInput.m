#import "PKInput.h"
#import "PKIcli.h"
#import "PKRoutes.h"
#import "PKTranslate.h"

@implementation PKInput

+ (NSDictionary *)needs:(NSString *)what {
    return [PKRoutes fail:@"invalid argument" message:[what stringByAppendingString:@" are needed"] status:400];
}

+ (NSDictionary *)handle:(NSString *)key body:(NSDictionary *)body {
    if ([key isEqualToString:@"POST /wda/tap"]) {
        if (!body[@"x"] || !body[@"y"]) return [self needs:@"x and y"];
        return [PKRoutes finish:[PKIcli run:@[@"screen", @"tap", [PKRoutes num:body[@"x"]], [PKRoutes num:body[@"y"]]]]];
    }
    if ([key isEqualToString:@"POST /wda/touchAndHold"]) {
        if (!body[@"x"] || !body[@"y"]) return [self needs:@"x and y"];
        double seconds = MAX(0.1, [body[@"duration"] doubleValue] ?: 1.0);
        NSArray *args = @[@"screen", @"long-press", [PKRoutes num:body[@"x"]], [PKRoutes num:body[@"y"]], @"--seconds", [PKRoutes num:@(seconds)]];
        return [PKRoutes finish:[PKIcli run:args timeout:15 + seconds]];
    }
    if ([key isEqualToString:@"POST /wda/pressAndDragWithVelocity"] || [key isEqualToString:@"POST /wda/dragfromtoforduration"]) {
        if (!body[@"fromX"] || !body[@"fromY"] || !body[@"toX"] || !body[@"toY"]) return [self needs:@"fromX, fromY, toX and toY"];
        BOOL byVelocity = [key containsString:@"Velocity"];
        double dx = [body[@"toX"] doubleValue] - [body[@"fromX"] doubleValue];
        double dy = [body[@"toY"] doubleValue] - [body[@"fromY"] doubleValue];
        double velocity = MAX(1.0, [body[@"velocity"] doubleValue] ?: 1000.0);
        double hold = MAX(0.0, [body[byVelocity ? @"pressDuration" : @"duration"] doubleValue]);
        double moving = byVelocity ? MAX(0.05, hypot(dx, dy) / velocity) : 0.3;
        NSMutableArray *args = [NSMutableArray arrayWithObjects:@"screen", hold < 0.05 ? @"swipe" : @"drag", @"--from-x", [PKRoutes num:body[@"fromX"]], @"--from-y", [PKRoutes num:body[@"fromY"]], @"--to-x", [PKRoutes num:body[@"toX"]], @"--to-y", [PKRoutes num:body[@"toY"]], @"--seconds", [PKRoutes num:@(moving)], nil];
        if (hold >= 0.05) {
            [args addObject:@"--hold"];
            [args addObject:[PKRoutes num:@(hold)]];
        }
        return [PKRoutes finish:[PKIcli run:args timeout:15 + hold + moving]];
    }
    if ([key isEqualToString:@"POST /actions"]) {
        NSString *problem = nil;
        NSArray *events = [PKTranslate touchEventsFromActions:body problem:&problem];
        if (!events) return [PKRoutes fail:@"invalid argument" message:problem ?: @"unusable actions" status:400];
        double total = 0;
        for (NSDictionary *event in events) total += [event[@"delay_ms"] doubleValue];
        NSData *json = [NSJSONSerialization dataWithJSONObject:events options:0 error:nil];
        NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
        if (!text) return [PKRoutes fail:@"invalid argument" message:@"the actions could not be encoded" status:400];
        return [PKRoutes finish:[PKIcli run:@[@"screen", @"touch-sequence", @"--events", text] timeout:15 + total / 1000.0]];
    }
    if ([key isEqualToString:@"POST /wda/keys"]) {
        NSMutableString *text = [NSMutableString string];
        for (id piece in body[@"value"]) {
            if ([piece isKindOfClass:[NSString class]]) [text appendString:piece];
        }
        if (text.length == 0) return [self needs:@"keys"];
        return [PKRoutes finish:[PKIcli run:@[@"input", @"paste", @"--", text] timeout:10 + text.length * 0.05]];
    }
    return nil;
}

@end
