#import <Foundation/Foundation.h>

@interface PKHTTPServer : NSObject
- (instancetype)initWithPort:(int)port;
- (BOOL)start;
@end
