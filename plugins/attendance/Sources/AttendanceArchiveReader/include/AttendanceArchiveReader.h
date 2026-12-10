#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// This transient row is valid only during the callback. Message and format are decoded on demand.
@protocol AttendanceArchiveRow <NSObject>
@property (readonly) NSDate *date;
@property (readonly) NSString *process, *category, *formatString, *composedMessage;
@end

// Optional optimization for the tested system build. Does not modify the caller's security context.
FOUNDATION_EXPORT NSPredicate *AttendanceCatalogPredicate(NSArray<NSString *> *categories);
FOUNDATION_EXPORT BOOL AttendanceArchiveReaderAvailable(void);
FOUNDATION_EXPORT BOOL AttendanceReadArchive(NSDate *start, NSDate *end, NSArray<NSString *> *categories,
                                              BOOL (^visit)(id<AttendanceArchiveRow> row));
NS_ASSUME_NONNULL_END
