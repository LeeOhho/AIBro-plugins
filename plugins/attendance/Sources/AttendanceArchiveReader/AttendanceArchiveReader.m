#import "AttendanceArchiveReader.h"
#import <libproc.h>
#import <os/log.h>
#import <sys/sysctl.h>

// Version-specific adapter to Apple's log reader. There is no private framework load command in
// the plugin. Unknown system builds use the public OSLogStore implementation in AttendanceCore.
@protocol AttendanceSystemLogStore
+ (id)localStore;
- (void)prepareWithCompletionHandler:(void (^)(id, NSError *))completion;
@end
@protocol AttendanceSystemLogStream
- (id)initWithSource:(id)source;
- (void)setCatalogFilter:(id)plan;
- (void)setFilterPredicate:(NSPredicate *)predicate;
- (void)setEventHandler:(void (^)(id<AttendanceArchiveRow>))handler;
- (void)setInvalidationHandler:(void (^)(int))handler;
- (void)activateStreamFromDate:(NSDate *)start toDate:(NSDate *)end;
@end
@protocol AttendanceSystemLogFilter
- (id)initWithPredicate:(NSPredicate *)predicate collection:(id)collection;
@end

static uint64_t readBytes(void) {
    struct rusage_info_v2 usage = {0};
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0 ? usage.ri_diskio_bytesread : 0;
}

NSPredicate *AttendanceCatalogPredicate(NSArray<NSString *> *categories) {
    NSMutableArray *terms = [NSMutableArray arrayWithCapacity:categories.count];
    for (NSString *category in categories)
        [terms addObject:[NSPredicate predicateWithFormat:@"category == %@", category]];
    return [NSCompoundPredicate orPredicateWithSubpredicates:terms];
}

BOOL AttendanceArchiveReaderAvailable(void) {
    char build[64] = {0};
    size_t length = sizeof(build);
    return sysctlbyname("kern.osversion", build, &length, NULL, 0) == 0 && strcmp(build, "26A434") == 0;
}

BOOL AttendanceReadArchive(NSDate *start, NSDate *end, NSArray<NSString *> *categories,
                            BOOL (^visit)(id<AttendanceArchiveRow> row)) {
    if (!AttendanceArchiveReaderAvailable() || !categories.count || !visit) return NO;
    @try {
        os_log_t diagnostic = os_log_create("com.aibro.plugin.attendance", "backfill");
        BOOL measure = os_log_type_enabled(diagnostic, OS_LOG_TYPE_INFO);
        uint64_t opened = 0, planned = 0, before = measure ? readBytes() : 0;
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/LoggingSupport.framework"];
        if (![[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:@"1966.1.1"] || ![bundle load]) return NO;
        Class storeClass = NSClassFromString(@"OSLogEventStore"), streamClass = NSClassFromString(@"OSLogEventStream");
        Class filterClass = NSClassFromString(@"_OSLogCatalogFilter"), rowClass = NSClassFromString(@"OSLogEventProxy");
        if (![storeClass respondsToSelector:@selector(localStore)] ||
            ![storeClass instancesRespondToSelector:@selector(prepareWithCompletionHandler:)] ||
            ![filterClass instancesRespondToSelector:@selector(initWithPredicate:collection:)] ||
            ![streamClass instancesRespondToSelector:@selector(initWithSource:)] ||
            ![streamClass instancesRespondToSelector:@selector(setFilterPredicate:)] ||
            ![streamClass instancesRespondToSelector:@selector(setCatalogFilter:)] ||
            ![streamClass instancesRespondToSelector:@selector(setEventHandler:)] ||
            ![streamClass instancesRespondToSelector:@selector(setInvalidationHandler:)] ||
            ![streamClass instancesRespondToSelector:@selector(activateStreamFromDate:toDate:)]) return NO;
        for (NSString *field in @[@"date",@"category",@"process",@"composedMessage",@"formatString"]) {
            if (![rowClass instancesRespondToSelector:NSSelectorFromString(field)]) return NO;
        }
        id<AttendanceSystemLogStore> store = [(Class<AttendanceSystemLogStore>)storeClass localStore];
        if (!store) return NO;
        dispatch_semaphore_t prepared = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
        __block id source;
        [store prepareWithCompletionHandler:^(id value, NSError *error) {
            source = error ? nil : value;
            dispatch_semaphore_signal(prepared);
        }];
        // The parent enforces a single ten-second deadline for the lifetime of this disposable process.
        dispatch_semaphore_wait(prepared, DISPATCH_TIME_FOREVER);
        if (!source) return NO;
        if (measure) opened = readBytes();
        id<AttendanceSystemLogStream> stream = [(id<AttendanceSystemLogStream>)[streamClass alloc] initWithSource:source];
        // Categories live in each trace chunk's catalog. No system-wide symbol collection is
        // needed to index these names. The real source still resolves process names and messages.
        id plan = [(id<AttendanceSystemLogFilter>)[filterClass alloc]
                   initWithPredicate:AttendanceCatalogPredicate(categories) collection:nil];
        if (!plan || !stream) return NO;
        [stream setFilterPredicate:[NSPredicate predicateWithFormat:@"category IN %@ AND type == 'logEvent'", categories]];
        [stream setCatalogFilter:plan];
        if (measure) planned = readBytes();
        __block BOOL good = YES;
        __block int reason = -1;
        [stream setEventHandler:^(id<AttendanceArchiveRow> row) {
            @autoreleasepool {
                if (!good) return;
                NSDate *date = row.date;
                if (!date) { good = NO; return; }
                if ([date compare:start] != NSOrderedAscending && [date compare:end] != NSOrderedDescending)
                    good = visit(row);
            }
        }];
        [stream setInvalidationHandler:^(int why) { reason = why; dispatch_semaphore_signal(finished); }];
        // The stream's endpoints need not be inclusive. Trim with the decoded NSDate above.
        [stream activateStreamFromDate:[start dateByAddingTimeInterval:-1] toDate:[end dateByAddingTimeInterval:1]];
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        // Only normal end-of-range is authoritative. Errors, malformed rows and termination
        // produce no partial scan. The resident process retries through the public API.
        if (measure)
            os_log_info(diagnostic, "archive phases source=%{public}llu plan=%{public}llu stream=%{public}llu",
                        opened - before, planned - opened, readBytes() - planned);
        return reason == 5 && good;
    } @catch (NSException *exception) {
        return NO;
    }
}
