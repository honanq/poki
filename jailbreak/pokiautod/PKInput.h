#import <Foundation/Foundation.h>

@interface PKInput : NSObject
/// Touch, drag and typing routes; nil when the key is not one of them.
+ (NSDictionary *)handle:(NSString *)key body:(NSDictionary *)body;
@end
