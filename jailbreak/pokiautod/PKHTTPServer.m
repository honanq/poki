#import "PKHTTPServer.h"
#import "PKRoutes.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

@implementation PKHTTPServer {
    int _port;
    NSString *_token;
    int _listenFD;
}

- (instancetype)initWithPort:(int)port token:(NSString *)token {
    if (self = [super init]) {
        _port = port;
        _token = [token copy];
        _listenFD = -1;
    }
    return self;
}

- (BOOL)start {
    _listenFD = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFD < 0) return NO;
    
    int reuse = 1;
    setsockopt(_listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(_port);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
    
    if (bind(_listenFD, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(_listenFD);
        return NO;
    }
    
    if (listen(_listenFD, 5) < 0) {
        close(_listenFD);
        return NO;
    }
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self acceptLoop];
    });
    
    return YES;
}

- (void)acceptLoop {
    while (YES) {
        int clientFD = accept(_listenFD, NULL, NULL);
        if (clientFD < 0) continue;
        
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self handleClient:clientFD];
        });
    }
}

- (void)handleClient:(int)clientFD {
    @autoreleasepool {
        NSMutableData *buffer = [NSMutableData data];
        char chunk[8192];
        ssize_t n;
        
        // 读取请求头
        BOOL headerDone = NO;
        NSInteger contentLength = 0;
        while (!headerDone && (n = read(clientFD, chunk, sizeof(chunk))) > 0) {
            [buffer appendBytes:chunk length:n];
            NSData *crlfcrlf = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
            NSRange range = [buffer rangeOfData:crlfcrlf options:0 range:NSMakeRange(0, buffer.length)];
            if (range.location != NSNotFound) {
                headerDone = YES;
                NSData *headerData = [buffer subdataWithRange:NSMakeRange(0, range.location)];
                NSString *header = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding];
                
                // 解析 Content-Length
                NSArray *lines = [header componentsSeparatedByString:@"\r\n"];
                for (NSString *line in lines) {
                    if ([line.lowercaseString hasPrefix:@"content-length:"]) {
                        NSString *value = [[line substringFromIndex:15] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                        contentLength = [value integerValue];
                        break;
                    }
                }
                
                // 移除已读的头部
                NSUInteger bodyStart = range.location + 4;
                if (bodyStart < buffer.length) {
                    NSData *bodyPart = [buffer subdataWithRange:NSMakeRange(bodyStart, buffer.length - bodyStart)];
                    buffer = [bodyPart mutableCopy];
                } else {
                    buffer = [NSMutableData data];
                }
            }
        }
        
        if (!headerDone) {
            close(clientFD);
            return;
        }
        
        // 读取请求体
        while (buffer.length < contentLength && (n = read(clientFD, chunk, sizeof(chunk))) > 0) {
            [buffer appendBytes:chunk length:n];
        }
        
        // 解析请求
        NSString *request = [[NSString alloc] initWithData:buffer encoding:NSUTF8StringEncoding];
        if (!request) request = @"";
        
        NSString *firstLine = [request componentsSeparatedByString:@"\r\n"].firstObject ?: @"";
        NSArray *parts = [firstLine componentsSeparatedByString:@" "];
        if (parts.count < 2) {
            close(clientFD);
            return;
        }
        
        NSString *method = parts[0];
        NSString *path = parts[1];
        
        // 提取 body（JSON）
        NSRange bodyRange = [request rangeOfString:@"\r\n\r\n"];
        NSString *bodyStr = @"";
        if (bodyRange.location != NSNotFound && bodyRange.location + 4 < request.length) {
            bodyStr = [request substringFromIndex:bodyRange.location + 4];
        }
        
        NSDictionary *body = nil;
        if (bodyStr.length > 0) {
            NSData *bodyData = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
            body = [NSJSONSerialization JSONObjectWithData:bodyData options:0 error:nil];
        }
        
        // 路由
        NSDictionary *result = [PKRoutes handleMethod:method path:path body:body token:_token];
        
        // 返回响应
        NSInteger status = [result[@"status"] integerValue];
        NSData *responseData = result[@"body"];
        
        NSString *statusText = status == 200 ? @"OK" : (status == 404 ? @"Not Found" : @"Internal Server Error");
        NSString *headers = [NSString stringWithFormat:
            @"HTTP/1.1 %ld %@\r\nContent-Type: application/json\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
            (long)status, statusText, (unsigned long)responseData.length];
        
        NSData *headerData = [headers dataUsingEncoding:NSUTF8StringEncoding];
        write(clientFD, headerData.bytes, headerData.length);
        write(clientFD, responseData.bytes, responseData.length);
        close(clientFD);
    }
}

@end
