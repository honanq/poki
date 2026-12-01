#import <Foundation/Foundation.h>
#import <signal.h>
#import "PKHTTPServer.h"
#import "PKIcli.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        NSLog(@"[pokiautod] starting, icli at %@", [PKIcli path] ?: @"(not found)");
        PKHTTPServer *server = [[PKHTTPServer alloc] initWithPort:8100];
        if (![server start]) {
            NSLog(@"[pokiautod] could not bind 127.0.0.1:8100");
            return 1;
        }
        NSLog(@"[pokiautod] listening on 127.0.0.1:8100");
        dispatch_main();
    }
    return 0;
}
