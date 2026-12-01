#import <Foundation/Foundation.h>

@interface PKRoutes : NSObject
+ (NSDictionary *)handleMethod:(NSString *)method 
                          path:(NSString *)path 
                          body:(NSDictionary *)body 
                         token:(NSString *)expectedToken;
@end
