#pragma once

#import "WQAppsSupport.h"

NS_ASSUME_NONNULL_BEGIN

// Portable, side-effect-free validation and state-transition helpers for
// Multi-Profile Switching, shared by WQProfiles.m and its macOS unit tests.

static NSString *const kWQProfileJournalPhasePreparing = @"Preparing";
static NSString *const kWQProfileJournalPhaseArchiving = @"ArchivingCurrent";
static NSString *const kWQProfileJournalPhaseActivating = @"ActivatingTarget";
static NSString *const kWQProfileJournalPhaseCommitted = @"Committed";

typedef NS_ENUM(NSInteger, WQProfileJournalFate) {
    WQProfileJournalFateNone = 0,
    WQProfileJournalFateCleanPreparing,
    WQProfileJournalFateRollbackArchiving,
    WQProfileJournalFateFinishActivating,
    WQProfileJournalFateCloseContainerGone,
    WQProfileJournalFateSetAsideUnknown,
};

// Whole-container profile switching moves SQLite database sets intact (including
// any uncheckpointed -wal/-journal files left by a force-closed app), so only
// an active cross-process lock refusal blocks a switch.
static inline BOOL WQProfilesSQLiteMemberBlocksSwitch(NSString *_Nullable lockRefusal,
                                                      NSString *_Nullable *_Nullable errorOut)
{
    if (!lockRefusal.length) return NO;
    if (errorOut) *errorOut = lockRefusal;
    return YES;
}

static inline BOOL WQProfilesValidProfileID(NSString *profileID)
{
    if (![profileID isKindOfClass:NSString.class] || profileID.length < 1 || profileID.length > 64) return NO;
    if ([profileID hasPrefix:@"."] || [profileID containsString:@".."] || [profileID containsString:@"/"]) return NO;
    static NSCharacterSet *bad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [[NSCharacterSet characterSetWithCharactersInString:
                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"] invertedSet];
    });
    return [profileID rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static inline NSString *_Nullable WQProfilesSanitizedName(NSString *name)
{
    if (![name isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || trimmed.length > 64) return nil;
    if ([trimmed rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    return trimmed;
}

static inline BOOL WQProfilesFailure(NSString *_Nullable *_Nullable errorOut, NSString *message)
{
    if (errorOut) *errorOut = message;
    return NO;
}

static inline BOOL WQProfilesManifestValid(NSDictionary *manifest, NSString *bundleID, NSString *_Nullable *_Nullable errorOut)
{
    if (![manifest isKindOfClass:NSDictionary.class]) {
        return WQProfilesFailure(errorOut, @"The profile manifest is not a dictionary");
    }
    if (!WQAppsSupportIsInteger(manifest[@"Format"]) || [manifest[@"Format"] unsignedIntegerValue] != 1) {
        return WQProfilesFailure(errorOut, @"The profile manifest format is unsupported");
    }
    NSString *manifestBundle = manifest[@"BundleID"];
    if (![manifestBundle isKindOfClass:NSString.class] || !WQAppsSupportBundleIDValid(manifestBundle) ||
        (bundleID.length > 0 && ![manifestBundle isEqualToString:bundleID])) {
        return WQProfilesFailure(errorOut, @"The profile manifest belongs to a different app");
    }
    NSString *activeID = manifest[@"ActiveProfileID"];
    if (!WQProfilesValidProfileID(activeID)) {
        return WQProfilesFailure(errorOut, @"The active profile identifier is invalid");
    }
    NSArray *boundGroups = manifest[@"BoundGroupIDs"];
    if (boundGroups) {
        if (![boundGroups isKindOfClass:NSArray.class]) {
            return WQProfilesFailure(errorOut, @"BoundGroupIDs must be an array");
        }
        NSMutableSet *seenGroups = [NSMutableSet new];
        for (id gid in boundGroups) {
            if (!WQAppsSupportIsGroupID(gid) || [seenGroups containsObject:gid]) {
                return WQProfilesFailure(errorOut, @"BoundGroupIDs contains an invalid or duplicate group identifier");
            }
            [seenGroups addObject:gid];
        }
    }
    NSArray *profiles = manifest[@"Profiles"];
    if (![profiles isKindOfClass:NSArray.class] || profiles.count == 0) {
        return WQProfilesFailure(errorOut, @"The profile manifest contains no profiles");
    }
    NSMutableSet<NSString *> *seenIDs = [NSMutableSet new];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet new];
    BOOL foundActive = NO;
    for (id item in profiles) {
        if (![item isKindOfClass:NSDictionary.class]) {
            return WQProfilesFailure(errorOut, @"A profile entry is not a dictionary");
        }
        NSString *pid = item[@"ProfileID"];
        NSString *name = WQProfilesSanitizedName(item[@"Name"]);
        if (!WQProfilesValidProfileID(pid) || !name) {
            return WQProfilesFailure(errorOut, @"A profile entry has an invalid ID or name");
        }
        if ([seenIDs containsObject:pid] || [seenNames containsObject:name.lowercaseString]) {
            return WQProfilesFailure(errorOut, @"Duplicate profile ID or name in manifest");
        }
        [seenIDs addObject:pid];
        [seenNames addObject:name.lowercaseString];
        if ([pid isEqualToString:activeID]) foundActive = YES;
    }
    if (!foundActive) {
        return WQProfilesFailure(errorOut, @"ActiveProfileID does not match any profile entry");
    }
    return YES;
}

static inline NSDictionary *_Nullable WQProfilesManifestCreate(NSString *bundleID, NSString *initialProfileID,
                                                              NSString *initialName, NSArray<NSString *> *boundGroupIDs,
                                                              NSDate *now, NSString *_Nullable *_Nullable errorOut)
{
    NSString *cleanName = WQProfilesSanitizedName(initialName);
    if (!WQAppsSupportBundleIDValid(bundleID) || !WQProfilesValidProfileID(initialProfileID) || !cleanName) {
        WQProfilesFailure(errorOut, @"Invalid bundle ID, profile ID, or profile name");
        return nil;
    }
    NSMutableArray<NSString *> *validGroups = [NSMutableArray new];
    NSMutableSet<NSString *> *seen = [NSMutableSet new];
    for (NSString *gid in boundGroupIDs ?: @[]) {
        if (!WQAppsSupportIsGroupID(gid) || [seen containsObject:gid]) {
            WQProfilesFailure(errorOut, @"Invalid or duplicate App Group identifier");
            return nil;
        }
        [seen addObject:gid];
        [validGroups addObject:gid];
    }
    NSDate *ts = now ?: [NSDate date];
    return @{
        @"Format": @1,
        @"BundleID": bundleID,
        @"ActiveProfileID": initialProfileID,
        @"BoundGroupIDs": validGroups,
        @"Profiles": @[
            @{
                @"ProfileID": initialProfileID,
                @"Name": cleanName,
                @"CreatedAt": ts,
                @"LastActivatedAt": ts,
            }
        ],
    };
}

static inline NSDictionary *_Nullable WQProfilesManifestAddingProfile(NSDictionary *manifest, NSString *profileID,
                                                                     NSString *name, NSDate *now, BOOL makeActive,
                                                                     NSString *_Nullable *_Nullable errorOut)
{
    if (!WQProfilesManifestValid(manifest, @"", errorOut)) return nil;
    NSString *cleanName = WQProfilesSanitizedName(name);
    if (!WQProfilesValidProfileID(profileID) || !cleanName) {
        WQProfilesFailure(errorOut, @"Invalid profile ID or name");
        return nil;
    }
    NSArray<NSDictionary *> *existing = manifest[@"Profiles"];
    for (NSDictionary *entry in existing) {
        if ([entry[@"ProfileID"] isEqualToString:profileID]) {
            WQProfilesFailure(errorOut, @"A profile with this identifier already exists");
            return nil;
        }
        if ([entry[@"Name"] caseInsensitiveCompare:cleanName] == NSOrderedSame) {
            WQProfilesFailure(errorOut, @"A profile with this name already exists");
            return nil;
        }
    }
    NSDate *ts = now ?: [NSDate date];
    NSMutableArray<NSDictionary *> *updated = [existing mutableCopy];
    [updated addObject:@{
        @"ProfileID": profileID,
        @"Name": cleanName,
        @"CreatedAt": ts,
        @"LastActivatedAt": makeActive ? ts : [NSDate distantPast],
    }];
    NSMutableDictionary *next = [manifest mutableCopy];
    next[@"Profiles"] = updated;
    if (makeActive) next[@"ActiveProfileID"] = profileID;
    return next;
}

static inline NSDictionary *_Nullable WQProfilesManifestRenamingProfile(NSDictionary *manifest, NSString *profileID,
                                                                       NSString *newName, NSString *_Nullable *_Nullable errorOut)
{
    if (!WQProfilesManifestValid(manifest, @"", errorOut)) return nil;
    NSString *cleanName = WQProfilesSanitizedName(newName);
    if (!cleanName) {
        WQProfilesFailure(errorOut, @"Invalid profile name");
        return nil;
    }
    NSArray<NSDictionary *> *existing = manifest[@"Profiles"];
    NSInteger targetIndex = NSNotFound;
    for (NSUInteger i = 0; i < existing.count; i++) {
        NSDictionary *entry = existing[i];
        if ([entry[@"ProfileID"] isEqualToString:profileID]) {
            targetIndex = (NSInteger)i;
        } else if ([entry[@"Name"] caseInsensitiveCompare:cleanName] == NSOrderedSame) {
            WQProfilesFailure(errorOut, @"A profile with this name already exists");
            return nil;
        }
    }
    if (targetIndex == NSNotFound) {
        WQProfilesFailure(errorOut, @"Profile not found");
        return nil;
    }
    NSMutableArray<NSDictionary *> *updated = [existing mutableCopy];
    NSMutableDictionary *entry = [existing[(NSUInteger)targetIndex] mutableCopy];
    entry[@"Name"] = cleanName;
    updated[(NSUInteger)targetIndex] = entry;
    NSMutableDictionary *next = [manifest mutableCopy];
    next[@"Profiles"] = updated;
    return next;
}

static inline NSDictionary *_Nullable WQProfilesManifestRemovingProfile(NSDictionary *manifest, NSString *profileID,
                                                                       NSString *_Nullable *_Nullable errorOut)
{
    if (!WQProfilesManifestValid(manifest, @"", errorOut)) return nil;
    if ([manifest[@"ActiveProfileID"] isEqualToString:profileID]) {
        WQProfilesFailure(errorOut, @"Cannot delete the active profile");
        return nil;
    }
    NSMutableArray<NSDictionary *> *updated = [NSMutableArray new];
    BOOL removed = NO;
    for (NSDictionary *entry in manifest[@"Profiles"]) {
        if ([entry[@"ProfileID"] isEqualToString:profileID]) {
            removed = YES;
            continue;
        }
        [updated addObject:entry];
    }
    if (!removed) {
        WQProfilesFailure(errorOut, @"Profile not found");
        return nil;
    }
    NSMutableDictionary *next = [manifest mutableCopy];
    next[@"Profiles"] = updated;
    return next;
}

static inline NSDictionary *_Nullable WQProfilesManifestSettingActive(NSDictionary *manifest, NSString *profileID,
                                                                     NSDate *now, NSString *_Nullable *_Nullable errorOut)
{
    if (!WQProfilesManifestValid(manifest, @"", errorOut)) return nil;
    NSArray<NSDictionary *> *existing = manifest[@"Profiles"];
    NSInteger targetIndex = NSNotFound;
    for (NSUInteger i = 0; i < existing.count; i++) {
        if ([existing[i][@"ProfileID"] isEqualToString:profileID]) {
            targetIndex = (NSInteger)i;
            break;
        }
    }
    if (targetIndex == NSNotFound) {
        WQProfilesFailure(errorOut, @"Profile not found");
        return nil;
    }
    NSMutableArray<NSDictionary *> *updated = [existing mutableCopy];
    NSMutableDictionary *entry = [existing[(NSUInteger)targetIndex] mutableCopy];
    entry[@"LastActivatedAt"] = now ?: [NSDate date];
    updated[(NSUInteger)targetIndex] = entry;
    NSMutableDictionary *next = [manifest mutableCopy];
    next[@"ActiveProfileID"] = profileID;
    next[@"Profiles"] = updated;
    return next;
}

static inline NSDictionary *_Nullable WQProfilesManifestSettingBoundGroups(NSDictionary *manifest, NSArray<NSString *> *groupIDs,
                                                                         NSString *_Nullable *_Nullable errorOut)
{
    if (!WQProfilesManifestValid(manifest, @"", errorOut)) return nil;
    NSMutableArray<NSString *> *clean = [NSMutableArray new];
    NSMutableSet<NSString *> *seen = [NSMutableSet new];
    for (id gid in groupIDs ?: @[]) {
        if (!WQAppsSupportIsGroupID(gid) || [seen containsObject:gid]) {
            WQProfilesFailure(errorOut, @"Invalid or duplicate App Group identifier");
            return nil;
        }
        [seen addObject:gid];
        [clean addObject:gid];
    }
    NSMutableDictionary *next = [manifest mutableCopy];
    next[@"BoundGroupIDs"] = clean;
    return next;
}

static inline BOOL WQProfilesJournalFieldsValid(NSDictionary *journal)
{
    if (![journal isKindOfClass:NSDictionary.class]) return NO;
    if (!WQAppsSupportIsInteger(journal[@"Format"]) || [journal[@"Format"] unsignedIntegerValue] != 1) return NO;
    NSString *phase = journal[@"Phase"];
    if (![phase isKindOfClass:NSString.class]) return NO;
    if (![phase isEqualToString:kWQProfileJournalPhasePreparing] &&
        ![phase isEqualToString:kWQProfileJournalPhaseArchiving] &&
        ![phase isEqualToString:kWQProfileJournalPhaseActivating] &&
        ![phase isEqualToString:kWQProfileJournalPhaseCommitted]) {
        return NO;
    }
    NSString *bundleID = journal[@"BundleID"];
    NSString *fromID = journal[@"FromProfileID"];
    NSString *toID = journal[@"ToProfileID"];
    NSString *container = journal[@"Container"];
    if (!WQAppsSupportBundleIDValid(bundleID) || !WQProfilesValidProfileID(fromID) ||
        !WQProfilesValidProfileID(toID) || [fromID isEqualToString:toID] ||
        ![container isKindOfClass:NSString.class] || container.length == 0) {
        return NO;
    }
    if (!WQAppsSupportIsInteger(journal[@"ContainerDevice"]) || !WQAppsSupportIsInteger(journal[@"ContainerInode"])) return NO;
    if ([journal[@"ContainerDevice"] compare:@1] == NSOrderedAscending ||
        [journal[@"ContainerInode"] compare:@1] == NSOrderedAscending) {
        return NO;
    }
    if (!WQAppsSupportIsBool(journal[@"CreatingBlank"])) return NO;
    return YES;
}

static inline WQProfileJournalFate WQProfilesJournalFateFor(NSDictionary *journal, BOOL containerGone, BOOL targetArchivePresent)
{
    if (!WQProfilesJournalFieldsValid(journal)) return WQProfileJournalFateSetAsideUnknown;
    NSString *phase = journal[@"Phase"];
    if ([phase isEqualToString:kWQProfileJournalPhaseCommitted]) return WQProfileJournalFateNone;
    if ([phase isEqualToString:kWQProfileJournalPhasePreparing]) return WQProfileJournalFateCleanPreparing;
    if (containerGone) return WQProfileJournalFateCloseContainerGone;
    if ([phase isEqualToString:kWQProfileJournalPhaseArchiving]) return WQProfileJournalFateRollbackArchiving;
    if ([phase isEqualToString:kWQProfileJournalPhaseActivating]) {
        BOOL creatingBlank = [journal[@"CreatingBlank"] boolValue];
        if (!creatingBlank && !targetArchivePresent) return WQProfileJournalFateSetAsideUnknown;
        return WQProfileJournalFateFinishActivating;
    }
    return WQProfileJournalFateSetAsideUnknown;
}

NS_ASSUME_NONNULL_END
