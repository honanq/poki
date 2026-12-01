#import <Foundation/Foundation.h>

/// WebDriverAgent's routes as Poki's runner client uses them, answered through icli.
@interface PKRoutes : NSObject
+ (NSDictionary *)handleMethod:(NSString *)method path:(NSString *)path body:(NSDictionary *)body;
+ (NSDictionary *)success:(id)value;
+ (NSDictionary *)fail:(NSString *)code message:(NSString *)message status:(NSInteger)status;
+ (NSDictionary *)finish:(NSDictionary *)icliResult;
+ (NSString *)why:(NSDictionary *)icliResult;
+ (NSString *)num:(id)value;
@end
