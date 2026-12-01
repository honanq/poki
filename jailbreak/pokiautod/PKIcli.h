#import <Foundation/Foundation.h>

/// Runs the icli command line tool that lives in the RootHide jbroot and returns its JSON.
@interface PKIcli : NSObject
+ (NSString *)path;
+ (NSDictionary *)run:(NSArray<NSString *> *)args;
+ (NSDictionary *)run:(NSArray<NSString *> *)args timeout:(NSTimeInterval)seconds;
/// The command exited 0 and printed no error.
+ (BOOL)ok:(NSDictionary *)result;
@end
