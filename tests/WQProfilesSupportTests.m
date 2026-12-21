// Characterization tests for WQProfilesSupport.h and the unlocked SQLite -wal
// set contract against upstream WQAccess.m.
#define WQ_ACCESS_TESTING 1
#import "../WQAccess.m"
#import "WQProfilesSupport.h"
#include <fcntl.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }

static int gFailures = 0;

static void check(BOOL cond, const char *msg)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", msg);
        gFailures++;
    }
}

static void createWALDatabaseWithPendingRow(NSString *dbPath)
{
    sqlite3 *db = NULL;
    check(sqlite3_open(dbPath.fileSystemRepresentation, &db) == SQLITE_OK, "open SQLite fixture");
    sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, NULL);
    int persist = 1;
    sqlite3_file_control(db, NULL, SQLITE_FCNTL_PERSIST_WAL, &persist);
    check(sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;"
                           "CREATE TABLE items(v INTEGER); INSERT INTO items VALUES (42);",
                       NULL, NULL, NULL) == SQLITE_OK, "populate uncheckpointed WAL row");
    sqlite3_close(db);
}

static int countSQLiteRows(NSString *dbPath)
{
    sqlite3 *db = NULL;
    if (sqlite3_open(dbPath.fileSystemRepresentation, &db) != SQLITE_OK) return -1;
    sqlite3_stmt *stmt = NULL;
    int rows = -1;
    if (sqlite3_prepare_v2(db, "SELECT v FROM items;", -1, &stmt, NULL) == SQLITE_OK &&
        sqlite3_step(stmt) == SQLITE_ROW) {
        rows = sqlite3_column_int(stmt, 0);
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    return rows;
}

static void testUnlockedSQLiteWALSetContract(void)
{
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"wq-profiles-wal-%@", NSUUID.UUID.UUIDString]];
    NSString *srcDir = [base stringByAppendingPathComponent:@"src"];
    NSString *dstDir = [base stringByAppendingPathComponent:@"dst"];
    NSFileManager *fm = NSFileManager.defaultManager;
    check([fm createDirectoryAtPath:srcDir withIntermediateDirectories:YES attributes:nil error:nil], "create WAL src dir");
    check([fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil], "create WAL dst dir");

    NSString *dbPath = [srcDir stringByAppendingPathComponent:@"state.sqlite"];
    NSString *walPath = [dbPath stringByAppendingString:@"-wal"];
    createWALDatabaseWithPendingRow(dbPath);

    struct stat walSt;
    check(lstat(walPath.fileSystemRepresentation, &walSt) == 0 && walSt.st_size > 0,
          "fixture has non-empty uncheckpointed -wal file");

    // Upstream's single-file guard refuses pending WAL rows; profile switching
    // moves the entire directory intact and checks only active locks.
    check(wq_sqlite_family_pending_refusal(dbPath) != nil,
          "upstream pending_refusal rejects uncheckpointed WAL for single-file move");
    NSString *lockRefusal = wq_sqlite_family_refusal(dbPath);
    NSString *switchErr = nil;
    check(lockRefusal == nil, "unlocked WAL set has no lock refusal");
    check(!WQProfilesSQLiteMemberBlocksSwitch(lockRefusal, &switchErr) && switchErr == nil,
          "unlocked uncheckpointed WAL set is allowed to switch intact");

    // Moving the intact set preserves committed rows living only in -wal.
    for (NSString *name in [fm contentsOfDirectoryAtPath:srcDir error:nil]) {
        check([fm moveItemAtPath:[srcDir stringByAppendingPathComponent:name]
                          toPath:[dstDir stringByAppendingPathComponent:name] error:nil],
              "move intact SQLite WAL set member");
    }
    NSString *movedDB = [dstDir stringByAppendingPathComponent:@"state.sqlite"];
    check(countSQLiteRows(movedDB) == 42, "moved intact WAL set retains uncommitted-to-main row");

    // Holding an advisory lock on either the DB or its -shm companion blocks switching.
    int lockFD = open(movedDB.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    check(lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0, "acquire lock on db");
    switchErr = nil;
    NSString *activeLock = wq_sqlite_family_refusal(movedDB);
    check(activeLock != nil, "locked db produces lock refusal");
    check(WQProfilesSQLiteMemberBlocksSwitch(activeLock, &switchErr) && [switchErr isEqualToString:activeLock],
          "locked db blocks profile switch with refusal text");
    close(lockFD);

    NSString *shmPath = [movedDB stringByAppendingString:@"-shm"];
    if (lstat(shmPath.fileSystemRepresentation, &walSt) != 0) {
        int createSHM = open(shmPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (createSHM >= 0) close(createSHM);
    }
    int shmFD = open(shmPath.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    check(shmFD >= 0 && flock(shmFD, LOCK_EX | LOCK_NB) == 0, "acquire lock on -shm companion");
    switchErr = nil;
    NSString *shmLock = wq_sqlite_family_refusal(movedDB);
    check(shmLock != nil, "locked -shm companion produces lock refusal for db");
    check(WQProfilesSQLiteMemberBlocksSwitch(shmLock, &switchErr) && [switchErr isEqualToString:shmLock],
          "locked -shm companion blocks profile switch");
    close(shmFD);

    // Once released, switching is unblocked again.
    switchErr = nil;
    check(!WQProfilesSQLiteMemberBlocksSwitch(wq_sqlite_family_refusal(movedDB), &switchErr),
          "released lock unblocks profile switch");

    [fm removeItemAtPath:base error:nil];
}

int main(void)
{
    @autoreleasepool {
        // 1. Profile ID & name validation
        check(WQProfilesValidProfileID(@"prof_1"), "valid profile ID");
        check(WQProfilesValidProfileID(@"main-account"), "valid hyphen profile ID");
        check(WQProfilesValidProfileID([@"" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0]),
              "64-char profile ID accepted");
        check(!WQProfilesValidProfileID([@"" stringByPaddingToLength:65 withString:@"a" startingAtIndex:0]),
              "65-char profile ID rejected");
        check(!WQProfilesValidProfileID(@""), "empty profile ID rejected");
        check(!WQProfilesValidProfileID(@"../evil"), "traversal profile ID rejected");
        check(!WQProfilesValidProfileID(@"a..b"), "double-dot profile ID rejected");
        check(!WQProfilesValidProfileID(@".hidden"), "dot-prefix profile ID rejected");
        check(!WQProfilesValidProfileID(@"a/b"), "slash profile ID rejected");
        check(!WQProfilesValidProfileID(@"bad id"), "space in profile ID rejected");

        check([WQProfilesSanitizedName(@"  Account A  ") isEqualToString:@"Account A"], "trimmed name");
        check(WQProfilesSanitizedName(@"   ") == nil, "whitespace-only name rejected");
        check(WQProfilesSanitizedName(@"bad\nname") == nil, "control char in name rejected");
        check(WQProfilesSanitizedName([@"" stringByPaddingToLength:65 withString:@"n" startingAtIndex:0]) == nil,
              "65-char name rejected");

        // 2. Manifest creation & validation
        NSString *err = nil;
        NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1000];
        NSDictionary *m = WQProfilesManifestCreate(@"com.example.app", @"p1", @"Main",
                                                   @[@"group.com.example.app"], t0, &err);
        check(m != nil && err == nil, "create initial manifest");
        check(WQProfilesManifestValid(m, @"com.example.app", &err), "valid initial manifest");
        check(!WQProfilesManifestValid(m, @"com.other.app", &err), "wrong bundle ID rejected");

        NSMutableDictionary *badFmt = [m mutableCopy];
        badFmt[@"Format"] = @2;
        check(!WQProfilesManifestValid(badFmt, @"com.example.app", &err), "unsupported format rejected");

        NSMutableDictionary *badActive = [m mutableCopy];
        badActive[@"ActiveProfileID"] = @"missing";
        check(!WQProfilesManifestValid(badActive, @"com.example.app", &err), "dangling ActiveProfileID rejected");

        NSMutableDictionary *dupGroup = [m mutableCopy];
        dupGroup[@"BoundGroupIDs"] = @[@"group.com.example.app", @"group.com.example.app"];
        check(!WQProfilesManifestValid(dupGroup, @"com.example.app", &err), "duplicate BoundGroupIDs rejected");

        // 3. Adding, renaming, switching, and forbidding active delete
        err = nil;
        NSDictionary *m2 = WQProfilesManifestAddingProfile(m, @"p2", @"Alt", t0, YES, &err);
        check(m2 != nil && err == nil, "add second profile as active");
        check([m2[@"ActiveProfileID"] isEqualToString:@"p2"], "p2 is active");

        err = nil;
        check(WQProfilesManifestAddingProfile(m2, @"p2", @"Other", t0, NO, &err) == nil,
              "duplicate profile ID rejected");
        err = nil;
        check(WQProfilesManifestAddingProfile(m2, @"p3", @"alt", t0, NO, &err) == nil,
              "case-insensitive duplicate name rejected");

        err = nil;
        check(WQProfilesManifestRemovingProfile(m2, @"p2", &err) == nil,
              "deleting active profile is forbidden");
        err = nil;
        check(WQProfilesManifestRemovingProfile(m2, @"missing", &err) == nil,
              "deleting missing profile fails");

        err = nil;
        NSDictionary *m3 = WQProfilesManifestRemovingProfile(m2, @"p1", &err);
        check(m3 != nil && err == nil, "deleting inactive profile succeeds");
        check([m3[@"Profiles"] count] == 1, "one profile remains");

        err = nil;
        NSDictionary *m4 = WQProfilesManifestRenamingProfile(m2, @"p1", @"Primary", &err);
        check(m4 != nil && err == nil, "renaming profile succeeds");
        check([m4[@"Profiles"][0][@"Name"] isEqualToString:@"Primary"], "renamed profile name updated");
        err = nil;
        check(WQProfilesManifestRenamingProfile(m2, @"p1", @"alt", &err) == nil,
              "renaming to colliding name rejected");

        err = nil;
        NSDictionary *m5 = WQProfilesManifestSettingActive(m4, @"p1", t0, &err);
        check(m5 != nil && [m5[@"ActiveProfileID"] isEqualToString:@"p1"], "set active profile");
        err = nil;
        check(WQProfilesManifestSettingActive(m4, @"missing", t0, &err) == nil,
              "setting missing profile active rejected");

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
        check(WQProfilesJournalFateFor(baseJournal, YES, NO) == WQProfileJournalFateCleanPreparing,
              "Preparing + containerGone -> CleanPreparing");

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
        check(WQProfilesJournalFateFor(jAct, YES, YES) == WQProfileJournalFateCloseContainerGone,
              "ActivatingTarget + containerGone -> CloseContainerGone");

        jAct[@"CreatingBlank"] = @YES;
        check(WQProfilesJournalFateFor(jAct, NO, NO) == WQProfileJournalFateFinishActivating,
              "ActivatingTarget + CreatingBlank -> FinishActivating even without archive");

        NSMutableDictionary *jDone = [baseJournal mutableCopy];
        jDone[@"Phase"] = kWQProfileJournalPhaseCommitted;
        check(WQProfilesJournalFateFor(jDone, NO, NO) == WQProfileJournalFateNone,
              "Committed -> None");

        // Malformed journals fail closed to SetAsideUnknown
        NSMutableDictionary *jSame = [baseJournal mutableCopy];
        jSame[@"ToProfileID"] = @"p1";
        check(WQProfilesJournalFateFor(jSame, NO, YES) == WQProfileJournalFateSetAsideUnknown,
              "FromProfileID == ToProfileID -> SetAsideUnknown");

        NSMutableDictionary *jZeroIno = [baseJournal mutableCopy];
        jZeroIno[@"ContainerInode"] = @0;
        check(WQProfilesJournalFateFor(jZeroIno, NO, YES) == WQProfileJournalFateSetAsideUnknown,
              "zero ContainerInode -> SetAsideUnknown");

        NSMutableDictionary *jBadPhase = [baseJournal mutableCopy];
        jBadPhase[@"Phase"] = @"Bogus";
        check(WQProfilesJournalFateFor(jBadPhase, NO, YES) == WQProfileJournalFateSetAsideUnknown,
              "unknown journal phase -> SetAsideUnknown");

        NSMutableDictionary *jBadBool = [baseJournal mutableCopy];
        jBadBool[@"CreatingBlank"] = @"yes";
        check(WQProfilesJournalFateFor(jBadBool, NO, YES) == WQProfileJournalFateSetAsideUnknown,
              "non-bool CreatingBlank -> SetAsideUnknown");

        // 5. Unlocked SQLite -wal set contract vs upstream WQAccess.m
        testUnlockedSQLiteWALSetContract();
    }
    if (gFailures > 0) {
        fprintf(stderr, "%d WQProfilesSupport test(s) failed\n", gFailures);
        return 1;
    }
    printf("All WQProfilesSupport characterization tests passed.\n");
    return 0;
}
