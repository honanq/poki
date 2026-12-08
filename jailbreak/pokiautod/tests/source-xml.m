#import "../PKTranslate.h"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        NSArray *rows = @[
            @{@"role": @"text", @"label": @"收件箱 📬", @"value": @42},
            @{@"role": @"button", @"label": @"A&B <中文> '📬'\r\x01", @"identifier": @"a&b"},
            @{@"role": @"text", @"label": @"line1\tline2\nline3"},
        ];
        NSString *xml = [PKTranslate sourceXMLFromElements:rows];
        assert([xml containsString:@"label='收件箱 📬' value='42'"]);
        assert([xml containsString:@"name='a&amp;b' label='A&amp;B &lt;中文&gt; &apos;📬&apos;'"]);
        assert([xml containsString:@"label='line1\tline2\nline3'"]);
        NSXMLParser *parser = [[NSXMLParser alloc] initWithData:[xml dataUsingEncoding:NSUTF8StringEncoding]];
        assert([parser parse]);
    }
    return 0;
}
