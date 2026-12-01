#import <Foundation/Foundation.h>

@interface PKTranslate : NSObject
/// One finger of W3C pointer actions as icli touch-sequence events; nil with *problem set when it cannot be done.
+ (NSArray *)touchEventsFromActions:(NSDictionary *)body problem:(NSString **)problem;
/// icli ui tree elements as WebDriverAgent's XML source.
+ (NSString *)sourceXMLFromElements:(NSArray *)elements;
@end
