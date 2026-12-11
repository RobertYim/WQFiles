#import <Foundation/Foundation.h>
#import "WQProfilesSupport.h"
#include <stdio.h>
#include <stdlib.h>

static int gFailures = 0;

static void check(BOOL cond, const char *msg)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", msg);
        gFailures++;
    }
}

int main(void)
{
    @autoreleasepool {
        // 1. Profile ID & name validation
        check(WQProfilesValidProfileID(@"prof_1"), "valid profile ID");
        check(WQProfilesValidProfileID(@"main-account"), "valid hyphen profile ID");
        check(!WQProfilesValidProfileID(@""), "empty profile ID rejected");
        check(!WQProfilesValidProfileID(@"../evil"), "traversal profile ID rejected");
        check(!WQProfilesValidProfileID(@".hidden"), "dot-prefix profile ID rejected");
        check(!WQProfilesValidProfileID(@"a/b"), "slash profile ID rejected");

        check([WQProfilesSanitizedName(@"  Account A  ") isEqualToString:@"Account A"], "trimmed name");
        check(WQProfilesSanitizedName(@"   ") == nil, "whitespace-only name rejected");
        check(WQProfilesSanitizedName(@"bad\nname") == nil, "control char in name rejected");

        // 2. Manifest creation & validation
        NSString *err = nil;
        NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1000];
        NSDictionary *m = WQProfilesManifestCreate(@"com.example.app", @"p1", @"Main",
                                                   @[@"group.com.example.app"], t0, &err);
        check(m != nil && err == nil, "create initial manifest");
        check(WQProfilesManifestValid(m, @"com.example.app", &err), "valid initial manifest");
        check(!WQProfilesManifestValid(m, @"com.other.app", &err), "wrong bundle ID rejected");

        // 3. Adding, renaming, switching, and forbidding active delete
        err = nil;
        NSDictionary *m2 = WQProfilesManifestAddingProfile(m, @"p2", @"Alt", t0, YES, &err);
        check(m2 != nil && err == nil, "add second profile as active");
        check([m2[@"ActiveProfileID"] isEqualToString:@"p2"], "p2 is active");

        err = nil;
        check(WQProfilesManifestAddingProfile(m2, @"p3", @"alt", t0, NO, &err) == nil,
              "case-insensitive duplicate name rejected");

        err = nil;
        check(WQProfilesManifestRemovingProfile(m2, @"p2", &err) == nil,
              "deleting active profile is forbidden");

        err = nil;
        NSDictionary *m3 = WQProfilesManifestRemovingProfile(m2, @"p1", &err);
        check(m3 != nil && err == nil, "deleting inactive profile succeeds");
        check([m3[@"Profiles"] count] == 1, "one profile remains");

        err = nil;
        NSDictionary *m4 = WQProfilesManifestRenamingProfile(m2, @"p1", @"Primary", &err);
        check(m4 != nil && err == nil, "renaming profile succeeds");
        check([m4[@"Profiles"][0][@"Name"] isEqualToString:@"Primary"], "renamed profile name updated");

        err = nil;
        NSDictionary *m5 = WQProfilesManifestSettingActive(m4, @"p1", t0, &err);
        check(m5 != nil && [m5[@"ActiveProfileID"] isEqualToString:@"p1"], "set active profile");

        err = nil;
        NSDictionary *m6 = WQProfilesManifestSettingBoundGroups(m5, @[@"group.com.example.app", @"group.com.example.shared"], &err);
        check(m6 != nil && [m6[@"BoundGroupIDs"] count] == 2, "update bound groups");
        check(WQProfilesManifestSettingBoundGroups(m5, @[@"invalid"], &err) == nil, "invalid group rejected");

        // 4. Switch journal fate matrix
        NSDictionary *baseJournal = @{
            @"Format": @1,
            @"Phase": kWQProfileJournalPhasePreparing,
            @"BundleID": @"com.example.app",
            @"FromProfileID": @"p1",
            @"ToProfileID": @"p2",
            @"Container": @"/var/mobile/Containers/Data/Application/1234",
            @"ContainerDevice": @1,
            @"ContainerInode": @42,
            @"CreatingBlank": @NO,
        };
        check(WQProfilesJournalFateFor(baseJournal, NO, YES) == WQProfileJournalFateCleanPreparing,
              "Preparing -> CleanPreparing");

        NSMutableDictionary *jArch = [baseJournal mutableCopy];
        jArch[@"Phase"] = kWQProfileJournalPhaseArchiving;
        check(WQProfilesJournalFateFor(jArch, NO, YES) == WQProfileJournalFateRollbackArchiving,
              "ArchivingCurrent -> RollbackArchiving");
        check(WQProfilesJournalFateFor(jArch, YES, YES) == WQProfileJournalFateCloseContainerGone,
              "ArchivingCurrent + containerGone -> CloseContainerGone");

        NSMutableDictionary *jAct = [baseJournal mutableCopy];
        jAct[@"Phase"] = kWQProfileJournalPhaseActivating;
        check(WQProfilesJournalFateFor(jAct, NO, YES) == WQProfileJournalFateFinishActivating,
              "ActivatingTarget + archive present -> FinishActivating");
        check(WQProfilesJournalFateFor(jAct, NO, NO) == WQProfileJournalFateSetAsideUnknown,
              "ActivatingTarget + archive missing -> SetAsideUnknown");

        jAct[@"CreatingBlank"] = @YES;
        check(WQProfilesJournalFateFor(jAct, NO, NO) == WQProfileJournalFateFinishActivating,
              "ActivatingTarget + CreatingBlank -> FinishActivating even without archive");

        NSMutableDictionary *jDone = [baseJournal mutableCopy];
        jDone[@"Phase"] = kWQProfileJournalPhaseCommitted;
        check(WQProfilesJournalFateFor(jDone, NO, NO) == WQProfileJournalFateNone,
              "Committed -> None");
    }
    if (gFailures > 0) {
        fprintf(stderr, "%d WQProfilesSupport test(s) failed\n", gFailures);
        return 1;
    }
    printf("All WQProfilesSupport regression tests passed.\n");
    return 0;
}
