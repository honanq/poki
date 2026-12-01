#import "PKHTTPServer.h"
#import "PKRoutes.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

@implementation PKHTTPServer {
    int _port;
    int _listenFD;
}

- (instancetype)initWithPort:(int)port {
    if ((self = [super init])) {
        _port = port;
        _listenFD = -1;
    }
    return self;
}

- (BOOL)start {
    _listenFD = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFD < 0) return NO;
    int on = 1;
    setsockopt(_listenFD, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)_port);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
    if (bind(_listenFD, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(_listenFD, 16) < 0) {
        close(_listenFD);
        _listenFD = -1;
        return NO;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ [self acceptLoop]; });
    return YES;
}

- (void)acceptLoop {
    for (;;) {
        int fd = accept(_listenFD, NULL, NULL);
        if (fd < 0) {
            usleep(100000);
            continue;
        }
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ [self handleClient:fd]; });
    }
}

- (void)send:(NSData *)data to:(int)fd {
    const char *bytes = data.bytes;
    NSUInteger sent = 0;
    while (sent < data.length) {
        ssize_t n = write(fd, bytes + sent, data.length - sent);
        if (n <= 0) return;
        sent += (NSUInteger)n;
    }
}

- (void)handleClient:(int)fd {
    @autoreleasepool {
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
        struct timeval limit = {15, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
        NSMutableData *buffer = [NSMutableData data];
        NSData *blank = [NSData dataWithBytes:"\r\n\r\n" length:4];
        NSRange end = NSMakeRange(NSNotFound, 0);
        char chunk[16384];
        while (end.location == NSNotFound && buffer.length < 65536) {
            ssize_t got = read(fd, chunk, sizeof(chunk));
            if (got <= 0) { close(fd); return; }
            [buffer appendBytes:chunk length:(NSUInteger)got];
            end = [buffer rangeOfData:blank options:0 range:NSMakeRange(0, buffer.length)];
        }
        if (end.location == NSNotFound) { close(fd); return; }
        NSData *headData = [buffer subdataWithRange:NSMakeRange(0, end.location)];
        NSString *head = [[NSString alloc] initWithData:headData encoding:NSUTF8StringEncoding] ?: @"";
        NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
        NSArray<NSString *> *first = [lines.firstObject componentsSeparatedByString:@" "];
        if (first.count < 2) { close(fd); return; }
        NSUInteger length = 0;
        for (NSString *line in lines) {
            if ([line.lowercaseString hasPrefix:@"content-length:"]) {
                NSInteger declared = [[line substringFromIndex:15] integerValue];
                if (declared > 0) length = (NSUInteger)declared;
            }
        }
        NSUInteger start = end.location + 4;
        while (length <= 8 * 1024 * 1024 && buffer.length - start < length) {
            ssize_t got = read(fd, chunk, sizeof(chunk));
            if (got <= 0) break;
            [buffer appendBytes:chunk length:(NSUInteger)got];
        }
        NSUInteger have = MIN(length, buffer.length - start);
        NSData *raw = [buffer subdataWithRange:NSMakeRange(start, have)];
        id parsed = have > 0 ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
        NSDictionary *json = [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
        NSString *method = first[0];
        NSString *path = first[1];
        NSDictionary *result = nil;
        @try {
            result = [PKRoutes handleMethod:method path:path body:json];
        } @catch (NSException *exception) {
            NSDictionary *error = @{@"value": @{@"error": @"unknown error", @"message": exception.reason ?: @"exception"}};
            result = @{@"status": @500, @"body": [NSJSONSerialization dataWithJSONObject:error options:0 error:nil] ?: [NSData data]};
        }
        NSInteger status = [result[@"status"] integerValue];
        NSData *payload = result[@"body"];
        if (status != 200) NSLog(@"[pokiautod] %@ %@ -> %ld", method, path, (long)status);
        NSString *reason = status == 200 ? @"OK" : (status == 400 ? @"Bad Request" : (status == 404 ? @"Not Found" : @"Internal Server Error"));
        NSString *header = [NSString stringWithFormat:@"HTTP/1.1 %ld %@\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n", (long)status, reason, (unsigned long)payload.length];
        [self send:[header dataUsingEncoding:NSUTF8StringEncoding] to:fd];
        [self send:payload to:fd];
        close(fd);
    }
}

@end
