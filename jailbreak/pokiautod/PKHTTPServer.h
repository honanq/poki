#import <Foundation/Foundation.h>

@interface PKHTTPServer : NSObject
- (instancetype)initWithPort:(int)port token:(NSString *)token;
- (BOOL)start;
@end
