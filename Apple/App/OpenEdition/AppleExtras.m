#if GM_OPEN
#import "AppleExtras.h"
#import <dlfcn.h>

@interface NSObject (GMReminderKit)
+ (id)objectIDWithURL:(NSURL *)url;
- (NSUUID *)uuid;
- (id)initWithStore:(id)store;
- (id)fetchReminderWithObjectID:(id)oid error:(NSError **)error;
- (id)fetchRemindersWithObjectIDs:(NSArray *)oids error:(NSError **)error;
- (id)fetchListWithObjectID:(id)oid error:(NSError **)error;
- (id)updateReminder:(id)reminder;
- (id)addReminderWithTitle:(NSString *)title toReminderSubtaskContextChangeItem:(id)context;
- (BOOL)saveSynchronouslyWithError:(NSError **)error;
- (id)flaggedContext;
- (void)setFlagged:(NSInteger)flagged;
- (id)hashtagContext;
- (id)addHashtagWithType:(NSInteger)type name:(NSString *)name;
- (void)removeHashtag:(id)hashtag;
- (id)subtaskContext;
- (id)attachmentContext;
- (id)setURLAttachmentWithURL:(NSURL *)url;
- (void)removeAttachment:(id)attachment;
@end

static id value(id object, NSString *key) {
    @try { return [object valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static NSString *text(id object, NSString *key) {
    id v = value(object, key);
    return [v isKindOfClass:NSString.class] ? v : @"";
}

static BOOL yes(id object, NSString *key) {
    id v = value(object, key);
    return [v isKindOfClass:NSNumber.class] && [v boolValue];
}

@implementation GMAppleExtras

+ (id)store {
    static id store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/ReminderKit.framework/ReminderKit", RTLD_NOW);
        store = [NSClassFromString(@"REMStore") new];
    });
    return store;
}

+ (id)oid:(NSString *)kind of:(NSString *)uuid {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"x-apple-reminderkit://%@/%@", kind, uuid]];
    return url ? [NSClassFromString(@"REMObjectID") objectIDWithURL:url] : nil;
}

+ (NSString *)idOf:(id)object {
    id oid = value(object, @"objectID");
    return oid ? [[oid uuid] UUIDString] ?: @"" : @"";
}

+ (NSString *)nameOf:(id)person {
    NSString *name = text(person, @"displayName");
    if (name.length) return name;
    return [[NSString stringWithFormat:@"%@ %@", text(person, @"firstName"), text(person, @"lastName")]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

+ (NSString *)addressOf:(id)person {
    return [text(person, @"address") stringByReplacingOccurrencesOfString:@"mailto:" withString:@""];
}

+ (NSDictionary *)lists:(NSArray<NSString *> *)ids {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *one in ids) {
        @try {
            id list = [[self store] fetchListWithObjectID:[self oid:@"REMCDList" of:one] error:nil];
            if (!list) continue;
            id can = value(value(list, @"account"), @"capabilities");
            id context = value(list, @"shareeContext"), owner = value(context, @"sharedOwner");
            NSMutableArray *people = [NSMutableArray array];
            for (id p in value(context, @"sharees") ?: value(list, @"sharees")) {
                if (owner && [[self idOf:p] isEqual:[self idOf:owner]]) continue;
                [people addObject:@{@"name": [self nameOf:p], @"address": [self addressOf:p]}];
            }
            NSString *name = text(list, @"sharedOwnerName");
            out[one] = @{@"rich": @(yes(can, @"supportsFlagged") && yes(can, @"supportsHashtags") && yes(can, @"supportsSubtasks") && yes(can, @"supportsAttachments")),
                         @"groceries": @(yes(value(list, @"groceryContext"), @"shouldCategorizeGroceryItems")),
                         @"shared": @(yes(list, @"isShared")), @"toMe": @(yes(list, @"isSharedToMe")),
                         @"owner": name.length ? name : owner ? [self nameOf:owner] : @"", @"people": people};
        } @catch (NSException *e) {}
    }
    return out;
}

+ (NSDictionary *)reminders:(NSArray<NSString *> *)ids {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    @try {
        NSMutableArray *oids = [NSMutableArray array];
        for (NSString *one in ids) { id o = [self oid:@"REMCDReminder" of:one]; if (o) [oids addObject:o]; }
        if (!oids.count) return out;
        id found = [[self store] fetchRemindersWithObjectIDs:oids error:nil];
        NSArray *all = [found isKindOfClass:NSDictionary.class] ? [found allValues] : found;
        for (id r in all) {
            @try {
                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                d[@"flag"] = @([value(r, @"flagged") integerValue] != 0);
                NSMutableArray *tags = [NSMutableArray array];
                for (id t in value(r, @"hashtags")) { NSString *n = text(t, @"name"); if (n.length) [tags addObject:n]; }
                d[@"tags"] = [tags sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
                id link = value([value(value(r, @"attachmentContext"), @"urlAttachments") firstObject], @"url");
                if ([link isKindOfClass:NSURL.class]) d[@"url"] = [link absoluteString];
                id parent = value(r, @"parentReminderID");
                if (parent) d[@"parent"] = [[parent uuid] UUIDString];
                id given = value(value(r, @"assignmentContext"), @"currentAssignment"), who = value(given, @"assigneeID");
                if (who) {
                    for (id p in value(value(value(r, @"list"), @"shareeContext"), @"sharees"))
                        if ([value(p, @"objectID") isEqual:who]) { d[@"assignee"] = [self addressOf:p]; d[@"assigneeName"] = [self nameOf:p]; }
                }
                out[[self idOf:r]] = d;
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    return out;
}

+ (NSString *)addSubtask:(NSString *)title to:(NSString *)parent {
    @try {
        id store = [self store], r = [store fetchReminderWithObjectID:[self oid:@"REMCDReminder" of:parent] error:nil];
        if (!r) return nil;
        id save = [[NSClassFromString(@"REMSaveRequest") alloc] initWithStore:store];
        id context = [[save updateReminder:r] subtaskContext];
        if (!context) return nil;
        id made = [save addReminderWithTitle:title toReminderSubtaskContextChangeItem:context];
        NSString *uuid = made ? [self idOf:made] : @"";
        return uuid.length && [save saveSynchronouslyWithError:nil] ? uuid : nil;
    } @catch (NSException *e) { return nil; }
}

+ (BOOL)change:(NSString *)reminder flag:(NSNumber *)flag tags:(NSArray<NSString *> *)tags url:(NSString *)url {
    if (!flag && !tags && !url) return YES;
    @try {
        id store = [self store], r = [store fetchReminderWithObjectID:[self oid:@"REMCDReminder" of:reminder] error:nil];
        if (!r) return NO;
        id save = [[NSClassFromString(@"REMSaveRequest") alloc] initWithStore:store], item = [save updateReminder:r];
        if (flag) {
            id context = [item flaggedContext];
            if (!context) return NO;
            [context setFlagged:flag.boolValue ? 1 : 0];
        }
        if (tags) {
            id context = [item hashtagContext];
            if (!context) return NO;
            NSMutableArray *add = [tags mutableCopy];
            for (id t in [value(context, @"hashtags") copy]) {
                NSString *name = text(t, @"name");
                if ([add containsObject:name]) [add removeObject:name]; else [context removeHashtag:t];
            }
            for (NSString *name in add) [context addHashtagWithType:0 name:name];
        }
        if (url) {
            id context = [item attachmentContext];
            if (!context) return NO;
            NSURL *to = url.length ? [NSURL URLWithString:url] : nil;
            if (to) [context setURLAttachmentWithURL:to];
            else for (id a in [value(context, @"urlAttachments") copy]) [context removeAttachment:a];
        }
        return [save saveSynchronouslyWithError:nil];
    } @catch (NSException *e) { return NO; }
}

+ (NSDictionary *)sharingOf:(EKCalendar *)calendar {
    // 0: not shared, 1: shared by the person, 2: shared with them.
    NSInteger state = [value(calendar, @"sharingStatus") integerValue];
    if (!state) return nil;
    NSMutableArray *people = [NSMutableArray array];
    for (id p in value(calendar, @"sharees")) {
        NSString *address = text(p, @"emailAddress");
        [people addObject:@{@"name": text(p, @"name"), @"address": address.length ? address : text(p, @"phoneNumber")}];
    }
    return @{@"shared": @YES, @"toMe": @(state == 2), @"owner": text(calendar, @"sharedOwnerName"), @"people": people};
}

@end
#endif
