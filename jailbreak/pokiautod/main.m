#import <Foundation/Foundation.h>
#import "PKHTTPServer.h"
#import "PKRoutes.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSLog(@"[pokiautod] Starting Poki automation daemon");
        
        // 确保 Poki 数据目录存在
        NSString *pokiDir = @"/var/mobile/Documents/wiki.qaq.poki";
        [[NSFileManager defaultManager] createDirectoryAtPath:pokiDir 
                                  withIntermediateDirectories:YES 
                                                   attributes:@{NSFilePosixPermissions: @0755} 
                                                        error:nil];
        
        // 生成一次性口令，写入 Poki 数据目录
        NSString *token = [[NSUUID UUID] UUIDString];
        NSString *tokenPath = [pokiDir stringByAppendingPathComponent:@"automation_token"];
        [token writeToFile:tokenPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600} 
                                         ofItemAtPath:tokenPath 
                                                error:nil];
        NSLog(@"[pokiautod] Token written to %@", tokenPath);
        
        // 启动 HTTP 服务器
        PKHTTPServer *server = [[PKHTTPServer alloc] initWithPort:8100 token:token];
        if (![server start]) {
            NSLog(@"[pokiautod] Failed to bind 127.0.0.1:8100");
            return 1;
        }
        
        NSLog(@"[pokiautod] Listening on 127.0.0.1:8100");
        [[NSRunLoop currentRunLoop] run];
        return 0;
    }
}
