#import <Foundation/Foundation.h>
#import <EventKit/EventKit.h>

NS_ASSUME_NONNULL_BEGIN

/// What Apple keeps to itself of reminders and calendars: flags, tags, sub-tasks and who a list is shared with.
/// Apple describes none of these calls. They are compiled only into the open edition (`GM_EDITION=GM_OPEN`); the
/// App Store edition has no trace of them (Tools/check-app-store.sh). Every call may fail after an update of the
/// system: it then answers with nothing, and the app goes on with what EventKit gives.
@interface GMAppleExtras : NSObject

/// By list: "rich" (flags, tags and sub-tasks are kept), "groceries" (sorted into aisles), "shared", "toMe", "owner", "people" (each "name", "address").
+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)lists:(NSArray<NSString *> *)ids;

/// By reminder: "flag", "tags", "url", "parent" (its reminder), "assignee" and "assigneeName".
+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)reminders:(NSArray<NSString *> *)ids;

/// A new sub-task; gives back its id.
+ (nullable NSString *)addSubtask:(NSString *)title to:(NSString *)parent;

/// Writes what is not nil. An empty address takes the link away.
+ (BOOL)change:(NSString *)reminder flag:(nullable NSNumber *)flag tags:(nullable NSArray<NSString *> *)tags url:(nullable NSString *)url;

/// "shared", "toMe", "owner", "people"; nil for a calendar that is not shared.
+ (nullable NSDictionary<NSString *, id> *)sharingOf:(EKCalendar *)calendar;

@end

NS_ASSUME_NONNULL_END
