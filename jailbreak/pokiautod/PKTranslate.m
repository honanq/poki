#import "PKTranslate.h"

@implementation PKTranslate

// delay_ms is the pause after an event, so a wait is added to the last event.
+ (void)wait:(double)ms in:(NSMutableArray *)events {
    if (events.count == 0 || ms <= 0) return;
    NSMutableDictionary *last = [events.lastObject mutableCopy];
    double total = [last[@"delay_ms"] doubleValue] + ms;
    last[@"delay_ms"] = @((NSInteger)MIN(60000.0, round(total)));
    events[events.count - 1] = last;
}

+ (NSDictionary *)event:(NSString *)phase x:(double)x y:(double)y {
    return @{@"phase": phase, @"x": @(x), @"y": @(y), @"delay_ms": @0};
}

+ (NSArray *)touchEventsFromActions:(NSDictionary *)body problem:(NSString **)problem {
    NSMutableArray *fingers = [NSMutableArray array];
    for (id source in body[@"actions"]) {
        if ([source isKindOfClass:[NSDictionary class]] && [source[@"type"] isEqual:@"pointer"]) [fingers addObject:source];
    }
    if (fingers.count != 1) {
        if (problem) *problem = fingers.count == 0 ? @"no pointer actions" : @"multi-finger gestures are not supported by the jailbreak backend";
        return nil;
    }
    NSMutableArray *events = [NSMutableArray array];
    double x = 0, y = 0;
    BOOL down = NO;
    for (id step in fingers.firstObject[@"actions"]) {
        if (![step isKindOfClass:[NSDictionary class]]) continue;
        NSString *type = step[@"type"];
        double ms = [step[@"duration"] doubleValue];
        if ([type isEqualToString:@"pointerMove"]) {
            if (step[@"x"]) x = [step[@"x"] doubleValue];
            if (step[@"y"]) y = [step[@"y"] doubleValue];
            if (down) {
                [self wait:ms in:events];
                [events addObject:[self event:@"move" x:x y:y]];
            }
        } else if ([type isEqualToString:@"pointerDown"]) {
            down = YES;
            [events addObject:[self event:@"down" x:x y:y]];
        } else if ([type isEqualToString:@"pointerUp"]) {
            if (down) [events addObject:[self event:@"up" x:x y:y]];
            down = NO;
        } else if ([type isEqualToString:@"pause"]) {
            [self wait:ms in:events];
        }
    }
    if (down) [events addObject:[self event:@"up" x:x y:y]];
    if (events.count == 0) {
        if (problem) *problem = @"the pointer never touched the screen";
        return nil;
    }
    return events;
}

// XML attribute text in single quotes: escaped, and without the control characters XML refuses.
+ (NSString *)attribute:(id)value {
    NSString *text = [value isKindOfClass:[NSString class]] ? value : (value ? [NSString stringWithFormat:@"%@", value] : @"");
    static NSCharacterSet *escaped;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *characters = [[NSCharacterSet characterSetWithRange:NSMakeRange(0, 0x20)] mutableCopy];
        [characters removeCharactersInString:@"\t\n"];
        [characters addCharactersInString:@"&<>'"];
        escaped = [characters copy];
    });
    NSRange hit = [text rangeOfCharacterFromSet:escaped];
    if (hit.location == NSNotFound) return text;

    NSMutableString *clean = [NSMutableString stringWithCapacity:text.length];
    NSUInteger offset = 0;
    while (hit.location != NSNotFound) {
        if (hit.location > offset) {
            [clean appendString:[text substringWithRange:NSMakeRange(offset, hit.location - offset)]];
        }
        switch ([text characterAtIndex:hit.location]) {
            case '&': [clean appendString:@"&amp;"]; break;
            case '<': [clean appendString:@"&lt;"]; break;
            case '>': [clean appendString:@"&gt;"]; break;
            case '\'': [clean appendString:@"&apos;"]; break;
            default: break;  // Discard the same control characters as the legacy source.
        }
        offset = NSMaxRange(hit);
        hit = [text rangeOfCharacterFromSet:escaped options:0 range:NSMakeRange(offset, text.length - offset)];
    }
    if (offset < text.length) [clean appendString:[text substringFromIndex:offset]];
    return clean;
}

+ (NSString *)sourceXMLFromElements:(NSArray *)elements {
    NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version='1.0' encoding='UTF-8'?>\n<AppiumAUT><XCUIElementTypeApplication type='XCUIElementTypeApplication' name='' label='' x='0' y='0' width='0' height='0' visible='true' enabled='true'>"];
    for (id item in elements) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *e = item;
        NSDictionary *frame = [e[@"frame"] isKindOfClass:[NSDictionary class]] ? e[@"frame"] : @{};
        id role = e[@"role"];
        NSString *type = [role isEqual:@"button"] ? @"XCUIElementTypeButton" : ([role isEqual:@"text"] ? @"XCUIElementTypeStaticText" : @"XCUIElementTypeOther");
        NSString *label = [self attribute:e[@"label"]];
        NSString *identifier = [self attribute:e[@"identifier"]];
        NSString *name = identifier.length > 0 ? identifier : label;
        BOOL visible = e[@"visible"] ? [e[@"visible"] boolValue] : YES;
        BOOL enabled = e[@"enabled"] ? [e[@"enabled"] boolValue] : YES;
        [xml appendFormat:@"<%@ type='%@' name='%@' label='%@' value='%@' x='%.1f' y='%.1f' width='%.1f' height='%.1f' visible='%@' enabled='%@'/>", type, type, name, label, [self attribute:e[@"value"]], [frame[@"x"] doubleValue], [frame[@"y"] doubleValue], [frame[@"width"] doubleValue], [frame[@"height"] doubleValue], visible ? @"true" : @"false", enabled ? @"true" : @"false"];
    }
    [xml appendString:@"</XCUIElementTypeApplication></AppiumAUT>"];
    return xml;
}

@end
