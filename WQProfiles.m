#import "WQProfiles.h"
#import "WQProfilesAdapter.h"
#import "WQProfilesSupport.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const kWQProfilesChangedNotification = @"WQProfilesChangedNotification";

#pragma mark - Paths & manifest I/O

NSString *wq_profiles_root(void)
{
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Profiles"];
}

static NSString *wq_profile_journal_path(void)
{
    return [wq_profiles_root() stringByAppendingPathComponent:@".switch-journal.plist"];
}

static NSString *wq_profile_app_dir(NSString *bundleID)
{
    return [wq_profiles_root() stringByAppendingPathComponent:bundleID];
}

static NSString *wq_profile_manifest_path(NSString *bundleID)
{
    return [wq_profile_app_dir(bundleID) stringByAppendingPathComponent:@"manifest.plist"];
}

static NSString *wq_profile_archive_dir(NSString *bundleID, NSString *profileID)
{
    return [wq_profile_app_dir(bundleID) stringByAppendingPathComponent:profileID];
}

static NSString *wq_profile_staging_dir(NSString *bundleID)
{
    return [wq_profile_app_dir(bundleID) stringByAppendingPathComponent:@".staging"];
}

static BOOL wq_write_plist_atomic(NSDictionary *dict, NSString *path, NSString **errorOut)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = path.stringByDeletingLastPathComponent;
    NSError *dirErr = nil;
    if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
        if (errorOut) *errorOut = dirErr.localizedDescription ?: @"Cannot create profile directory";
        return NO;
    }
    NSError *serErr = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&serErr];
    if (!data) {
        if (errorOut) *errorOut = serErr.localizedDescription ?: @"Cannot serialize profile data";
        return NO;
    }
    return wq_profiles_write_data_durably(data, path, errorOut);
}

static NSDictionary *_Nullable wq_read_manifest(NSString *bundleID)
{
    if (!WQAppsSupportBundleIDValid(bundleID)) return nil;
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:wq_profile_manifest_path(bundleID)];
    if (!dict) return nil;
    return WQProfilesManifestValid(dict, bundleID, nil) ? dict : nil;
}

#pragma mark - Container & App Group discovery

static NSString *_Nullable wq_find_app_container(NSString *bundleID)
{
    wq_profiles_ensure_display_names_loaded();
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    for (NSString *path in wq_profiles_container_paths()) {
        if (![path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"]) continue;
        if ([[path stringByResolvingSymlinksInPath] isEqualToString:home]) continue;
        if (![wq_profiles_bundle_id_for_container(path) isEqualToString:bundleID]) continue;
        struct stat st;
        if (wq_profiles_stat(path, &st) && S_ISDIR(st.st_mode)) return path;
    }
    return nil;
}

static NSDictionary<NSString *, NSString *> *wq_find_group_containers(NSArray<NSString *> *groupIDs)
{
    wq_profiles_ensure_display_names_loaded();
    NSDictionary<NSString *, NSString *> *all = wq_profiles_group_folders();
    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary new];
    NSSet<NSString *> *wanted = [NSSet setWithArray:groupIDs ?: @[]];
    [all enumerateKeysAndObjectsUsingBlock:^(NSString *folder, NSString *gid, BOOL *__unused stop) {
        if (![wanted containsObject:gid]) return;
        struct stat st;
        if (wq_profiles_stat(folder, &st) && S_ISDIR(st.st_mode) && !result[gid]) {
            result[gid] = folder;
        }
    }];
    return result;
}

static NSArray<NSString *> *wq_recommended_group_ids(NSString *bundleID)
{
    wq_profiles_ensure_display_names_loaded();
    NSMutableDictionary<NSString *, NSNumber *> *relations = [NSMutableDictionary new];
    for (NSString *groupID in wq_profiles_group_folders().allValues) {
        NSInteger rel = WQAppsSupportGroupRelation(groupID, bundleID);
        if (rel > 0) relations[groupID] = @(rel);
    }
    return [relations.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSComparisonResult r = [relations[b] compare:relations[a]];
        return r != NSOrderedSame ? r : [a compare:b];
    }];
}

static NSArray<NSString *> *wq_all_known_group_ids(void)
{
    wq_profiles_ensure_display_names_loaded();
    NSMutableSet<NSString *> *set = [NSMutableSet setWithArray:wq_profiles_group_folders().allValues];
    return [set.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

static NSArray<NSDictionary<NSString *, NSString *> *> *wq_list_installed_apps(void)
{
    wq_profiles_ensure_display_names_loaded();
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    NSMutableDictionary<NSString *, NSString *> *seen = [NSMutableDictionary new];
    for (NSString *path in wq_profiles_container_paths()) {
        if (![path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"]) continue;
        if ([[path stringByResolvingSymlinksInPath] isEqualToString:home]) continue;
        NSString *bid = wq_profiles_bundle_id_for_container(path);
        if (!WQAppsSupportBundleIDValid(bid) || seen[bid]) continue;
        struct stat st;
        if (!wq_profiles_stat(path, &st) || !S_ISDIR(st.st_mode)) continue;
        seen[bid] = wq_profiles_display_name(bid) ?: bid;
    }
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray new];
    [seen enumerateKeysAndObjectsUsingBlock:^(NSString *bid, NSString *name, BOOL *__unused stop) {
        [rows addObject:@{@"bundleID": bid, @"name": name}];
    }];
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return rows;
}

#pragma mark - Write quiescence check

static BOOL wq_tree_is_quiescent(NSString *dir, NSString **errorOut)
{
    if (!dir.length) return YES;
    wq_profiles_grant(dir);
    struct stat st;
    if (!wq_profiles_stat(dir, &st)) return YES; // missing part has no writes
    if (!S_ISDIR(st.st_mode)) return YES;

    BOOL exists1 = NO;
    NSString *err = nil;
    NSString *sig1 = WQAppsSupportTreeSignature(dir, YES, &exists1, &err);
    if (!sig1) {
        if (errorOut) *errorOut = err ?: WQProfilesLocalized(@"Cannot inspect container state");
        return NO;
    }
    // Check whether another process holds an active lock on any SQLite set
    // (uncheckpointed -wal files left by a closed app are moved intact as a whole).
    NSArray<NSString *> *children = wq_profiles_list(dir, NULL);
    for (NSString *child in children) {
        if ([child isEqualToString:kWQContainerMetadataName]) continue;
        NSString *childPath = [dir stringByAppendingPathComponent:child];
        NSString *refusal = wq_profiles_sqlite_lock_refusal(childPath);
        if (WQProfilesSQLiteMemberBlocksSwitch(refusal, errorOut)) return NO;
    }
    usleep(120000); // 120ms quiescence window
    BOOL exists2 = NO;
    NSString *sig2 = WQAppsSupportTreeSignature(dir, YES, &exists2, &err);
    if (!sig2 || exists1 != exists2 || ![sig1 isEqualToString:sig2]) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"The app is currently writing data. Force-close it in the app switcher and try again.");
        return NO;
    }
    return YES;
}

static BOOL wq_containers_are_quiescent(NSString *appContainer, NSDictionary<NSString *, NSString *> *groupContainers, NSString **errorOut)
{
    for (NSString *part in @[@"Documents", @"Library"]) {
        NSString *p = [appContainer stringByAppendingPathComponent:part];
        if (!wq_tree_is_quiescent(p, errorOut)) return NO;
    }
    for (NSString *gid in groupContainers) {
        if (!wq_tree_is_quiescent(groupContainers[gid], errorOut)) return NO;
    }
    return YES;
}

#pragma mark - Tiered Move / APFS CoW Clone / Copy transfer

static BOOL wq_transfer_tree_contents(NSString *srcDir, NSString *dstDir, BOOL keepMetadata, NSString **errorOut)
{
    wq_profiles_grant(srcDir);
    wq_profiles_grant(dstDir);
    struct stat srcSt;
    if (!wq_profiles_stat(srcDir, &srcSt) || !S_ISDIR(srcSt.st_mode)) {
        return YES; // missing source subtree (e.g., app has no Documents yet)
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *mkdirErr = nil;
    if (![fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:&mkdirErr]) {
        if (errorOut) *errorOut = mkdirErr.localizedDescription ?: @"Cannot create destination directory";
        return NO;
    }

    int srcFD = wq_profiles_open_dir_no_links(srcDir);
    int dstFD = wq_profiles_open_dir_no_links(dstDir);
    if (srcFD < 0 || dstFD < 0) {
        int saved = errno;
        if (srcFD >= 0) close(srcFD);
        if (dstFD >= 0) close(dstFD);
        if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(saved)];
        return NO;
    }

    DIR *dirp = fdopendir(srcFD);
    if (!dirp) {
        int saved = errno;
        close(srcFD);
        close(dstFD);
        if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(saved)];
        return NO;
    }

    BOOL ok = YES;
    struct dirent *ent = NULL;
    while ((ent = readdir(dirp)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        NSString *name = [fm stringWithFileSystemRepresentation:ent->d_name length:strlen(ent->d_name)];
        if (keepMetadata && [name isEqualToString:kWQContainerMetadataName]) continue;

        struct stat st;
        if (fstatat(dirfd(dirp), ent->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno == ENOENT) continue;
            ok = NO;
            if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(errno)];
            break;
        }
        // Skip sockets, FIFOs, and device nodes.
        if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode) && !S_ISLNK(st.st_mode)) continue;

        // Tier 1: Atomic renameatx_np on the same APFS volume.
        if (renameatx_np(dirfd(dirp), ent->d_name, dstFD, ent->d_name, RENAME_EXCL) == 0) {
            continue;
        }

        // Tier 2 / 3: Cross-container fallback per type.
        if (S_ISDIR(st.st_mode)) {
            NSString *subSrc = [srcDir stringByAppendingPathComponent:name];
            NSString *subDst = [dstDir stringByAppendingPathComponent:name];
            if (!wq_transfer_tree_contents(subSrc, subDst, NO, errorOut)) {
                ok = NO;
                break;
            }
            unlinkat(dirfd(dirp), ent->d_name, AT_REMOVEDIR);
        } else if (S_ISLNK(st.st_mode)) {
            char target[PATH_MAX];
            ssize_t len = readlinkat(dirfd(dirp), ent->d_name, target, sizeof(target) - 1);
            if (len < 0) {
                ok = NO;
                if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(errno)];
                break;
            }
            target[len] = '\0';
            if (symlinkat(target, dstFD, ent->d_name) != 0) {
                ok = NO;
                if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(errno)];
                break;
            }
            unlinkat(dirfd(dirp), ent->d_name, 0);
        } else if (S_ISREG(st.st_mode)) {
            int rfd = openat(dirfd(dirp), ent->d_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
            if (rfd < 0) {
                ok = NO;
                if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(errno)];
                break;
            }
            BOOL cloned = (fclonefileat(rfd, dstFD, ent->d_name, 0) == 0);
            if (cloned) {
                struct stat dstSt;
                if (fstatat(dstFD, ent->d_name, &dstSt, AT_SYMLINK_NOFOLLOW) != 0 || dstSt.st_size != st.st_size) {
                    unlinkat(dstFD, ent->d_name, 0);
                    cloned = NO;
                }
            }
            if (!cloned) {
                // Tier 3: Streaming copy with free-space check.
                struct statfs space;
                if (fstatfs(dstFD, &space) == 0) {
                    unsigned long long avail = (unsigned long long)space.f_bavail * (unsigned long long)space.f_bsize;
                    if ((unsigned long long)st.st_size > avail) {
                        close(rfd);
                        ok = NO;
                        if (errorOut) *errorOut = WQProfilesLocalized(@"Not enough free space to move profile data.");
                        break;
                    }
                }
                int wfd = openat(dstFD, ent->d_name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, st.st_mode & 0777);
                if (wfd < 0) {
                    int saved = errno;
                    close(rfd);
                    ok = NO;
                    if (errorOut) *errorOut = [NSString stringWithUTF8String:strerror(saved)];
                    break;
                }
                char buf[65536];
                ssize_t n;
                BOOL copyOK = YES;
                while ((n = read(rfd, buf, sizeof(buf))) > 0) {
                    ssize_t off = 0;
                    while (off < n) {
                        ssize_t w = write(wfd, buf + off, (size_t)(n - off));
                        if (w <= 0) { copyOK = NO; break; }
                        off += w;
                    }
                    if (!copyOK) break;
                }
                if (n < 0) copyOK = NO;
                if (copyOK && fsync(wfd) != 0) copyOK = NO;
                close(wfd);
                if (!copyOK) {
                    unlinkat(dstFD, ent->d_name, 0);
                    close(rfd);
                    ok = NO;
                    if (errorOut) *errorOut = WQProfilesLocalized(@"Failed to copy file while moving profile data.");
                    break;
                }
            }
            close(rfd);
            unlinkat(dirfd(dirp), ent->d_name, 0);
        }
    }

    closedir(dirp); // also closes srcFD
    close(dstFD);
    return ok;
}

static BOOL wq_archive_container_to_dir(NSString *appContainer, NSDictionary<NSString *, NSString *> *groupContainers,
                                        NSString *destRoot, NSString **errorOut)
{
    unsigned long long freed = 0;
    wq_profiles_purge_contents([appContainer stringByAppendingPathComponent:@"tmp"], &freed);
    for (NSString *part in @[@"Documents", @"Library"]) {
        NSString *src = [appContainer stringByAppendingPathComponent:part];
        NSString *dst = [destRoot stringByAppendingPathComponent:part];
        if (!wq_transfer_tree_contents(src, dst, NO, errorOut)) return NO;
    }
    NSString *groupsRoot = [destRoot stringByAppendingPathComponent:@"Groups"];
    for (NSString *gid in groupContainers) {
        NSString *src = groupContainers[gid];
        NSString *dst = [groupsRoot stringByAppendingPathComponent:gid];
        if (!wq_transfer_tree_contents(src, dst, YES, errorOut)) return NO;
    }
    return YES;
}

static BOOL wq_restore_dir_to_container(NSString *sourceRoot, NSString *appContainer,
                                        NSDictionary<NSString *, NSString *> *groupContainers, NSString **errorOut)
{
    unsigned long long freed = 0;
    wq_profiles_purge_contents([appContainer stringByAppendingPathComponent:@"tmp"], &freed);
    for (NSString *part in @[@"Documents", @"Library"]) {
        NSString *src = [sourceRoot stringByAppendingPathComponent:part];
        NSString *dst = [appContainer stringByAppendingPathComponent:part];
        if (!wq_transfer_tree_contents(src, dst, NO, errorOut)) return NO;
    }
    NSString *groupsRoot = [sourceRoot stringByAppendingPathComponent:@"Groups"];
    for (NSString *gid in groupContainers) {
        NSString *src = [groupsRoot stringByAppendingPathComponent:gid];
        NSString *dst = groupContainers[gid];
        if (!wq_transfer_tree_contents(src, dst, YES, errorOut)) return NO;
    }
    return YES;
}

static BOOL wq_clear_containers(NSString *appContainer, NSDictionary<NSString *, NSString *> *groupContainers, NSString **errorOut)
{
    unsigned long long freed = 0;
    for (NSString *part in @[@"Documents", @"Library", @"tmp"]) {
        NSString *p = [appContainer stringByAppendingPathComponent:part];
        wq_profiles_grant(p);
        struct stat st;
        if (wq_profiles_stat(p, &st) && S_ISDIR(st.st_mode)) {
            if (!wq_profiles_purge_contents(p, &freed)) {
                if (errorOut) *errorOut = WQProfilesLocalizedFormat(@"Failed to clear %@", part);
                return NO;
            }
        }
    }
    for (NSString *gid in groupContainers) {
        NSString *gp = groupContainers[gid];
        wq_profiles_grant(gp);
        if (!wq_profiles_purge_contents_keeping_metadata(gp, &freed)) {
            if (errorOut) *errorOut = WQProfilesLocalizedFormat(@"Failed to clear App Group %@", gid);
            return NO;
        }
    }
    return YES;
}

#pragma mark - Crash Recovery

NSString *_Nullable wq_recover_interrupted_profile_switch(void)
{
    NSString *jPath = wq_profile_journal_path();
    NSDictionary *journal = [NSDictionary dictionaryWithContentsOfFile:jPath];
    if (!journal) return nil;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *bundleID = [journal[@"BundleID"] isKindOfClass:NSString.class] ? journal[@"BundleID"] : @"";
    NSString *fromID = [journal[@"FromProfileID"] isKindOfClass:NSString.class] ? journal[@"FromProfileID"] : @"";
    NSString *toID = [journal[@"ToProfileID"] isKindOfClass:NSString.class] ? journal[@"ToProfileID"] : @"";
    NSString *container = [journal[@"Container"] isKindOfClass:NSString.class] ? journal[@"Container"] : @"";
    NSArray<NSString *> *boundGroups = [journal[@"BoundGroupIDs"] isKindOfClass:NSArray.class] ? journal[@"BoundGroupIDs"] : @[];
    BOOL creatingBlank = [journal[@"CreatingBlank"] boolValue];

    BOOL containerGone = NO;
    if (WQProfilesJournalFieldsValid(journal)) {
        dev_t expectedDev = (dev_t)[journal[@"ContainerDevice"] unsignedLongLongValue];
        ino_t expectedIno = (ino_t)[journal[@"ContainerInode"] unsignedLongLongValue];
        struct stat st;
        int rc = lstat(container.fileSystemRepresentation, &st);
        if (rc != 0 && errno == ENOENT) {
            wq_profiles_grant(container);
            rc = lstat(container.fileSystemRepresentation, &st);
        }
        if (rc != 0) containerGone = (errno == ENOENT);
        else containerGone = !S_ISDIR(st.st_mode) || st.st_dev != expectedDev || st.st_ino != expectedIno;
    }

    NSString *toArchive = wq_profile_archive_dir(bundleID, toID);
    BOOL targetArchivePresent = [fm fileExistsAtPath:toArchive];
    WQProfileJournalFate fate = WQProfilesJournalFateFor(journal, containerGone, targetArchivePresent);

    NSString *staging = bundleID.length ? wq_profile_staging_dir(bundleID) : nil;
    NSString *stagingOut = staging ? [staging stringByAppendingPathComponent:@"out"] : nil;

    switch (fate) {
        case WQProfileJournalFateNone:
            if (staging) [fm removeItemAtPath:staging error:nil];
            [fm removeItemAtPath:jPath error:nil];
            return nil;

        case WQProfileJournalFateCleanPreparing:
            if (staging) [fm removeItemAtPath:staging error:nil];
            [fm removeItemAtPath:jPath error:nil];
            wq_profiles_log(@"profile recovery (%@): cleaned interrupted Preparing phase", bundleID);
            return nil;

        case WQProfileJournalFateCloseContainerGone:
            [fm removeItemAtPath:jPath error:nil];
            wq_profiles_log(@"profile recovery (%@): container missing or replaced; closed journal", bundleID);
            return WQProfilesLocalizedFormat(@"An interrupted profile switch for %@ was closed because the app was removed or reinstalled. Archived profile data was preserved.", bundleID);

        case WQProfileJournalFateRollbackArchiving: {
            NSDictionary<NSString *, NSString *> *groups = wq_find_group_containers(boundGroups);
            NSString *err = nil;
            if (stagingOut && [fm fileExistsAtPath:stagingOut]) {
                wq_restore_dir_to_container(stagingOut, container, groups, &err);
            }
            if (staging) [fm removeItemAtPath:staging error:nil];
            [fm removeItemAtPath:jPath error:nil];
            wq_profiles_log(@"profile recovery (%@): rolled back ArchivingCurrent to %@", bundleID, fromID);
            return WQProfilesLocalizedFormat(@"Recovered interrupted profile switch for %@. Kept active profile intact.", bundleID);
        }

        case WQProfileJournalFateFinishActivating: {
            NSDictionary<NSString *, NSString *> *groups = wq_find_group_containers(boundGroups);
            NSString *err = nil;
            wq_clear_containers(container, groups, &err);
            if (!creatingBlank && targetArchivePresent) {
                wq_restore_dir_to_container(toArchive, container, groups, &err);
                [fm removeItemAtPath:toArchive error:nil];
            }
            NSDictionary *manifest = wq_read_manifest(bundleID);
            if (manifest) {
                NSDictionary *updated = creatingBlank
                    ? WQProfilesManifestAddingProfile(manifest, toID, journal[@"ToProfileName"] ?: toID, [NSDate date], YES, &err)
                    : WQProfilesManifestSettingActive(manifest, toID, [NSDate date], &err);
                if (updated) wq_write_plist_atomic(updated, wq_profile_manifest_path(bundleID), &err);
            }
            if (staging) [fm removeItemAtPath:staging error:nil];
            [fm removeItemAtPath:jPath error:nil];
            wq_profiles_log(@"profile recovery (%@): completed ActivatingTarget -> %@", bundleID, toID);
            return WQProfilesLocalizedFormat(@"Completed an interrupted profile switch for %@.", bundleID);
        }

        case WQProfileJournalFateSetAsideUnknown:
        default: {
            NSString *aside = [wq_profiles_root() stringByAppendingPathComponent:@".switch-journal.unknown.plist"];
            [fm removeItemAtPath:aside error:nil];
            [fm moveItemAtPath:jPath toPath:aside error:nil];
            wq_profiles_log(@"profile recovery: unknown journal state moved aside");
            return WQProfilesLocalized(@"An interrupted profile switch was found with an unknown state. Its journal was set aside.");
        }
    }
}

#pragma mark - Transactional operations (serial wq_io queue)

static BOOL wq_enable_profiles_for_app(NSString *bundleID, NSString *initialName, NSArray<NSString *> *boundGroupIDs, NSString **errorOut)
{
    if (wq_read_manifest(bundleID)) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"Multi-profile is already enabled for this app.");
        return NO;
    }
    NSString *pid = [NSString stringWithFormat:@"p_%@", [NSUUID.UUID.UUIDString.lowercaseString substringToIndex:8]];
    NSDictionary *manifest = WQProfilesManifestCreate(bundleID, pid, initialName, boundGroupIDs, [NSDate date], errorOut);
    if (!manifest) return NO;
    return wq_write_plist_atomic(manifest, wq_profile_manifest_path(bundleID), errorOut);
}

static BOOL wq_execute_profile_transition(NSString *bundleID, NSString *_Nullable targetProfileID,
                                          NSString *_Nullable newBlankName, NSString **errorOut)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:wq_profile_journal_path()]) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"Another profile switch was interrupted. Relaunch WQ Files to recover first.");
        return NO;
    }
    NSDictionary *manifest = wq_read_manifest(bundleID);
    if (!manifest) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"Profile manifest not found or corrupted.");
        return NO;
    }
    NSString *fromID = manifest[@"ActiveProfileID"];
    BOOL creatingBlank = (targetProfileID == nil);
    NSString *toID = creatingBlank
        ? [NSString stringWithFormat:@"p_%@", [NSUUID.UUID.UUIDString.lowercaseString substringToIndex:8]]
        : targetProfileID;
    if (!creatingBlank && [fromID isEqualToString:toID]) return YES;

    NSString *cleanBlankName = nil;
    if (creatingBlank) {
        cleanBlankName = WQProfilesSanitizedName(newBlankName ?: @"");
        if (!cleanBlankName) {
            if (errorOut) *errorOut = WQProfilesLocalized(@"Please enter a valid profile name.");
            return NO;
        }
        NSDictionary *preview = WQProfilesManifestAddingProfile(manifest, toID, cleanBlankName, [NSDate date], YES, errorOut);
        if (!preview) return NO;
    }

    NSString *appContainer = wq_find_app_container(bundleID);
    if (!appContainer) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"The app's data container could not be found.");
        return NO;
    }
    struct stat containerSt;
    if (!wq_profiles_stat(appContainer, &containerSt) || !S_ISDIR(containerSt.st_mode)) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"Cannot access the app's data container.");
        return NO;
    }

    NSArray<NSString *> *boundGroupIDs = manifest[@"BoundGroupIDs"] ?: @[];
    NSDictionary<NSString *, NSString *> *groupContainers = wq_find_group_containers(boundGroupIDs);
    if (groupContainers.count != boundGroupIDs.count) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"One or more bound App Group containers could not be found.");
        return NO;
    }

    NSString *toArchive = wq_profile_archive_dir(bundleID, toID);
    if (!creatingBlank && ![fm fileExistsAtPath:toArchive]) {
        if (errorOut) *errorOut = WQProfilesLocalized(@"The target profile's archived data is missing.");
        return NO;
    }

    // Write Quiescence Check: block if target app is actively writing.
    if (!wq_containers_are_quiescent(appContainer, groupContainers, errorOut)) {
        return NO;
    }

    // Phase 1: Preparing
    NSMutableDictionary *journal = [@{
        @"Format": @1,
        @"Phase": kWQProfileJournalPhasePreparing,
        @"BundleID": bundleID,
        @"FromProfileID": fromID,
        @"ToProfileID": toID,
        @"BoundGroupIDs": boundGroupIDs,
        @"Container": appContainer,
        @"ContainerDevice": @(containerSt.st_dev),
        @"ContainerInode": @(containerSt.st_ino),
        @"CreatingBlank": @(creatingBlank),
    } mutableCopy];
    if (cleanBlankName) journal[@"ToProfileName"] = cleanBlankName;
    if (!wq_write_plist_atomic(journal, wq_profile_journal_path(), errorOut)) return NO;

    NSString *staging = wq_profile_staging_dir(bundleID);
    NSString *stagingOut = [staging stringByAppendingPathComponent:@"out"];
    [fm removeItemAtPath:staging error:nil];

    // Phase 2: ArchivingCurrent
    journal[@"Phase"] = kWQProfileJournalPhaseArchiving;
    if (!wq_write_plist_atomic(journal, wq_profile_journal_path(), errorOut)) return NO;

    if (!wq_archive_container_to_dir(appContainer, groupContainers, stagingOut, errorOut)) {
        // Best-effort rollback of anything already moved into stagingOut.
        wq_restore_dir_to_container(stagingOut, appContainer, groupContainers, NULL);
        [fm removeItemAtPath:staging error:nil];
        [fm removeItemAtPath:wq_profile_journal_path() error:nil];
        return NO;
    }

    NSString *fromArchive = wq_profile_archive_dir(bundleID, fromID);
    [fm removeItemAtPath:fromArchive error:nil];
    NSError *mvErr = nil;
    if (![fm moveItemAtPath:stagingOut toPath:fromArchive error:&mvErr]) {
        if (errorOut) *errorOut = mvErr.localizedDescription ?: @"Failed to finalize archived profile";
        wq_restore_dir_to_container(stagingOut, appContainer, groupContainers, NULL);
        [fm removeItemAtPath:staging error:nil];
        [fm removeItemAtPath:wq_profile_journal_path() error:nil];
        return NO;
    }

    // Phase 3: ActivatingTarget
    journal[@"Phase"] = kWQProfileJournalPhaseActivating;
    if (!wq_write_plist_atomic(journal, wq_profile_journal_path(), errorOut)) return NO;

    if (!wq_clear_containers(appContainer, groupContainers, errorOut)) return NO;
    if (!creatingBlank) {
        if (!wq_restore_dir_to_container(toArchive, appContainer, groupContainers, errorOut)) return NO;
        [fm removeItemAtPath:toArchive error:nil];
    }

    NSDictionary *updatedManifest = creatingBlank
        ? WQProfilesManifestAddingProfile(manifest, toID, cleanBlankName, [NSDate date], YES, errorOut)
        : WQProfilesManifestSettingActive(manifest, toID, [NSDate date], errorOut);
    if (!updatedManifest || !wq_write_plist_atomic(updatedManifest, wq_profile_manifest_path(bundleID), errorOut)) {
        return NO;
    }

    // Phase 4: Committed
    journal[@"Phase"] = kWQProfileJournalPhaseCommitted;
    wq_write_plist_atomic(journal, wq_profile_journal_path(), NULL);
    [fm removeItemAtPath:staging error:nil];
    [fm removeItemAtPath:wq_profile_journal_path() error:nil];
    wq_profiles_log(@"profiles: %@ switched %@ -> %@ (blank=%d)", bundleID, fromID, toID, creatingBlank);
    return YES;
}

#pragma mark - UI: Bound App Groups Picker

@interface WQProfileGroupsPickerViewController : UITableViewController
- (instancetype)initWithBundleID:(NSString *)bundleID
                selectedGroupIDs:(NSArray<NSString *> *)selected
                      onComplete:(void (^)(NSArray<NSString *> *groupIDs))onComplete;
@end

@implementation WQProfileGroupsPickerViewController {
    NSString *_bundleID;
    NSArray<NSString *> *_allGroups;
    NSMutableSet<NSString *> *_selected;
    void (^_onComplete)(NSArray<NSString *> *);
}

- (instancetype)initWithBundleID:(NSString *)bundleID
                selectedGroupIDs:(NSArray<NSString *> *)selected
                      onComplete:(void (^)(NSArray<NSString *> *))onComplete
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _bundleID = [bundleID copy];
        _selected = [NSMutableSet setWithArray:selected ?: @[]];
        _onComplete = [onComplete copy];
        self.title = WQProfilesLocalized(@"Bound App Groups");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(doneTapped)];
    dispatch_async(wq_profiles_io_queue(), ^{
        NSArray<NSString *> *recommended = wq_recommended_group_ids(self->_bundleID);
        NSArray<NSString *> *all = wq_all_known_group_ids();
        NSMutableArray<NSString *> *ordered = [recommended mutableCopy];
        for (NSString *gid in all) {
            if (![ordered containsObject:gid]) [ordered addObject:gid];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_allGroups = ordered;
            [self.tableView reloadData];
        });
    });
}

- (void)doneTapped
{
    NSArray<NSString *> *result = [_selected.allObjects sortedArrayUsingSelector:@selector(compare:)];
    [self.navigationController popViewControllerAnimated:YES];
    if (_onComplete) _onComplete(result);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView; (void)section;
    return (NSInteger)_allGroups.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"g"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"g"];
    NSString *gid = _allGroups[(NSUInteger)indexPath.row];
    UIListContentConfiguration *cfg = [UIListContentConfiguration cellConfiguration];
    cfg.text = gid;
    cfg.textProperties.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    cell.contentConfiguration = cfg;
    cell.accessoryType = [_selected containsObject:gid] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *gid = _allGroups[(NSUInteger)indexPath.row];
    if ([_selected containsObject:gid]) [_selected removeObject:gid];
    else [_selected addObject:gid];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

@end

#pragma mark - UI: Single App Profile Manager

@interface WQAppProfilesViewController : UITableViewController
- (instancetype)initWithBundleID:(NSString *)bundleID appName:(NSString *)appName;
@end

@implementation WQAppProfilesViewController {
    NSString *_bundleID;
    NSString *_appName;
    NSDictionary *_manifest;
    BOOL _busy;
}

- (instancetype)initWithBundleID:(NSString *)bundleID appName:(NSString *)appName
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _bundleID = [bundleID copy];
        _appName = [appName copy];
        self.title = appName.length ? appName : bundleID;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    wq_profiles_install_background(self);
    [self reloadManifest];
}

- (void)reloadManifest
{
    dispatch_async(wq_profiles_io_queue(), ^{
        NSDictionary *m = wq_read_manifest(self->_bundleID);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_manifest = m;
            [self.tableView reloadData];
        });
    });
}

- (NSDictionary *_Nullable)activeProfileEntry
{
    NSString *activeID = _manifest[@"ActiveProfileID"];
    for (NSDictionary *p in _manifest[@"Profiles"]) {
        if ([p[@"ProfileID"] isEqualToString:activeID]) return p;
    }
    return nil;
}

- (NSArray<NSDictionary *> *)inactiveProfileEntries
{
    NSString *activeID = _manifest[@"ActiveProfileID"];
    NSMutableArray *out = [NSMutableArray new];
    for (NSDictionary *p in _manifest[@"Profiles"]) {
        if (![p[@"ProfileID"] isEqualToString:activeID]) [out addObject:p];
    }
    return out;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    (void)tableView;
    return _manifest ? 3 : 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    (void)tableView;
    if (section == 0) return WQProfilesLocalized(@"Active Profile");
    if (section == 1) return WQProfilesLocalized(@"Other Profiles");
    return WQProfilesLocalized(@"Actions & Configuration");
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    if (section == 0) return [self activeProfileEntry] ? 1 : 0;
    if (section == 1) return MAX((NSInteger)[self inactiveProfileEntries].count, 1);
    return 2;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"p"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"p"];
    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 0) {
        NSDictionary *active = [self activeProfileEntry];
        cfg.text = active[@"Name"];
        cfg.secondaryText = WQProfilesLocalized(@"Currently in app container (cannot be deleted)");
        cfg.image = [UIImage systemImageNamed:@"checkmark.circle.fill"];
        cell.accessoryType = UITableViewCellAccessoryDetailButton;
    } else if (indexPath.section == 1) {
        NSArray *others = [self inactiveProfileEntries];
        if (others.count == 0) {
            cfg.text = WQProfilesLocalized(@"No other profiles yet");
            cfg.secondaryText = WQProfilesLocalized(@"Create a blank profile below to log into another account.");
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            NSDictionary *p = others[(NSUInteger)indexPath.row];
            cfg.text = p[@"Name"];
            cfg.secondaryText = WQProfilesLocalized(@"Tap to switch to this profile");
            cfg.image = [UIImage systemImageNamed:@"person.crop.circle"];
        }
    } else {
        if (indexPath.row == 0) {
            cfg.text = WQProfilesLocalized(@"New Blank Profile…");
            cfg.image = [UIImage systemImageNamed:@"plus.circle"];
        } else {
            NSArray *groups = _manifest[@"BoundGroupIDs"] ?: @[];
            cfg.text = WQProfilesLocalized(@"Bound App Groups");
            cfg.secondaryText = WQProfilesLocalizedFormat(@"%lu bound", (unsigned long)groups.count);
            cfg.image = [UIImage systemImageNamed:@"folder.badge.person.crop"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    }
    cell.contentConfiguration = cfg;
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    if (indexPath.section == 1) return [self inactiveProfileEntries].count > 0;
    return NO;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    if (indexPath.section != 1) return nil;
    NSArray *others = [self inactiveProfileEntries];
    if ((NSUInteger)indexPath.row >= others.count) return nil;
    NSDictionary *entry = others[(NSUInteger)indexPath.row];
    NSString *pid = entry[@"ProfileID"];
    NSString *name = entry[@"Name"];

    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                      title:WQProfilesLocalized(@"Delete")
                                                                    handler:^(UIContextualAction *__unused a, UIView *__unused v, void (^done)(BOOL)) {
        done(YES);
        [self confirmDeleteProfileID:pid name:name];
    }];
    UIContextualAction *ren = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                      title:WQProfilesLocalized(@"Rename")
                                                                    handler:^(UIContextualAction *__unused a, UIView *__unused v, void (^done)(BOOL)) {
        done(YES);
        [self promptRenameProfileID:pid currentName:name];
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del, ren]];
}

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    if (indexPath.section == 0) {
        NSDictionary *active = [self activeProfileEntry];
        if (active) [self promptRenameProfileID:active[@"ProfileID"] currentName:active[@"Name"]];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_busy) return;
    if (indexPath.section == 0) {
        NSDictionary *active = [self activeProfileEntry];
        if (active) [self promptRenameProfileID:active[@"ProfileID"] currentName:active[@"Name"]];
    } else if (indexPath.section == 1) {
        NSArray *others = [self inactiveProfileEntries];
        if ((NSUInteger)indexPath.row < others.count) {
            NSDictionary *target = others[(NSUInteger)indexPath.row];
            [self confirmSwitchToProfileID:target[@"ProfileID"] name:target[@"Name"]];
        }
    } else if (indexPath.section == 2) {
        if (indexPath.row == 0) [self promptNewBlankProfile];
        else [self openBoundGroupsPicker];
    }
}

- (void)confirmSwitchToProfileID:(NSString *)profileID name:(NSString *)name
{
    UIAlertController *ac = wq_profiles_alert_controller(
        WQProfilesLocalizedFormat(@"Switch to %@?", name),
        WQProfilesLocalized(@"Make sure the target app is closed in the app switcher. Current data will be saved to the active profile first."),
        UIAlertControllerStyleAlert);
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Switch"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        self->_busy = YES;
        dispatch_async(wq_profiles_io_queue(), ^{
            NSString *err = nil;
            BOOL ok = wq_execute_profile_transition(self->_bundleID, profileID, nil, &err);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_busy = NO;
                [self reloadManifest];
                [NSNotificationCenter.defaultCenter postNotificationName:kWQProfilesChangedNotification object:nil];
                if (ok) wq_profiles_alert(self, WQProfilesLocalized(@"Profile Switched"), WQProfilesLocalizedFormat(@"Active profile is now %@.", name));
                else wq_profiles_alert(self, WQProfilesLocalized(@"Switch Failed"), err ?: WQProfilesLocalized(@"Unknown error"));
            });
        });
    })];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)promptNewBlankProfile
{
    UIAlertController *ac = wq_profiles_alert_controller(
        WQProfilesLocalized(@"New Blank Profile"),
        WQProfilesLocalized(@"Current data will be archived to the active profile, and the app container will be cleared so you can sign in to a new account."),
        UIAlertControllerStyleAlert);
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = WQProfilesLocalized(@"Profile name (e.g. Account 2)");
    }];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Create & Clear"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        NSString *name = ac.textFields.firstObject.text ?: @"";
        self->_busy = YES;
        dispatch_async(wq_profiles_io_queue(), ^{
            NSString *err = nil;
            BOOL ok = wq_execute_profile_transition(self->_bundleID, nil, name, &err);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_busy = NO;
                [self reloadManifest];
                [NSNotificationCenter.defaultCenter postNotificationName:kWQProfilesChangedNotification object:nil];
                if (ok) wq_profiles_alert(self, WQProfilesLocalized(@"Blank Profile Ready"), WQProfilesLocalized(@"You can now open the target app and sign in to the new account."));
                else wq_profiles_alert(self, WQProfilesLocalized(@"Failed to Create Profile"), err ?: WQProfilesLocalized(@"Unknown error"));
            });
        });
    })];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)promptRenameProfileID:(NSString *)profileID currentName:(NSString *)currentName
{
    UIAlertController *ac = wq_profiles_alert_controller(WQProfilesLocalized(@"Rename Profile"), nil, UIAlertControllerStyleAlert);
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = currentName; }];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Save"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *newName = ac.textFields.firstObject.text ?: @"";
        dispatch_async(wq_profiles_io_queue(), ^{
            NSString *err = nil;
            NSDictionary *m = wq_read_manifest(self->_bundleID);
            NSDictionary *updated = m ? WQProfilesManifestRenamingProfile(m, profileID, newName, &err) : nil;
            BOOL ok = updated && wq_write_plist_atomic(updated, wq_profile_manifest_path(self->_bundleID), &err);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self reloadManifest];
                [NSNotificationCenter.defaultCenter postNotificationName:kWQProfilesChangedNotification object:nil];
                if (!ok) wq_profiles_alert(self, WQProfilesLocalized(@"Rename Failed"), err ?: WQProfilesLocalized(@"Unknown error"));
            });
        });
    })];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)confirmDeleteProfileID:(NSString *)profileID name:(NSString *)name
{
    UIAlertController *ac = wq_profiles_alert_controller(
        WQProfilesLocalizedFormat(@"Delete Profile %@?", name),
        WQProfilesLocalized(@"This permanently removes the archived data for this profile."),
        UIAlertControllerStyleAlert);
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Delete"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        dispatch_async(wq_profiles_io_queue(), ^{
            NSString *err = nil;
            NSDictionary *m = wq_read_manifest(self->_bundleID);
            NSDictionary *updated = m ? WQProfilesManifestRemovingProfile(m, profileID, &err) : nil;
            BOOL ok = updated && wq_write_plist_atomic(updated, wq_profile_manifest_path(self->_bundleID), &err);
            if (ok) [NSFileManager.defaultManager removeItemAtPath:wq_profile_archive_dir(self->_bundleID, profileID) error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self reloadManifest];
                [NSNotificationCenter.defaultCenter postNotificationName:kWQProfilesChangedNotification object:nil];
                if (!ok) wq_profiles_alert(self, WQProfilesLocalized(@"Delete Failed"), err ?: WQProfilesLocalized(@"Unknown error"));
            });
        });
    })];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)openBoundGroupsPicker
{
    NSArray<NSString *> *current = _manifest[@"BoundGroupIDs"] ?: @[];
    WQProfileGroupsPickerViewController *picker = [[WQProfileGroupsPickerViewController alloc]
        initWithBundleID:_bundleID selectedGroupIDs:current onComplete:^(NSArray<NSString *> *groupIDs) {
            dispatch_async(wq_profiles_io_queue(), ^{
                NSString *err = nil;
                NSDictionary *m = wq_read_manifest(self->_bundleID);
                NSDictionary *updated = m ? WQProfilesManifestSettingBoundGroups(m, groupIDs, &err) : nil;
                BOOL ok = updated && wq_write_plist_atomic(updated, wq_profile_manifest_path(self->_bundleID), &err);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self reloadManifest];
                    if (!ok) wq_profiles_alert(self, WQProfilesLocalized(@"Update Failed"), err ?: WQProfilesLocalized(@"Unknown error"));
                });
            });
        }];
    [self.navigationController pushViewController:picker animated:YES];
}

@end

#pragma mark - UI: App Picker for Onboarding

@interface WQProfileAppPickerViewController : UITableViewController <UISearchResultsUpdating>
- (instancetype)initWithManagedBundleIDs:(NSSet<NSString *> *)managed onPick:(void (^)(NSString *bundleID, NSString *name))onPick;
@end

@implementation WQProfileAppPickerViewController {
    NSSet<NSString *> *_managed;
    NSArray<NSDictionary<NSString *, NSString *> *> *_allApps;
    NSArray<NSDictionary<NSString *, NSString *> *> *_filtered;
    void (^_onPick)(NSString *, NSString *);
}

- (instancetype)initWithManagedBundleIDs:(NSSet<NSString *> *)managed onPick:(void (^)(NSString *, NSString *))onPick
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _managed = [managed copy];
        _onPick = [onPick copy];
        self.title = WQProfilesLocalized(@"Add App");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
    sc.searchResultsUpdater = self;
    sc.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = sc;
    self.definesPresentationContext = YES;
    dispatch_async(wq_profiles_io_queue(), ^{
        NSArray<NSDictionary<NSString *, NSString *> *> *apps = wq_list_installed_apps();
        NSMutableArray *avail = [NSMutableArray new];
        for (NSDictionary *row in apps) {
            if (![self->_managed containsObject:row[@"bundleID"]]) [avail addObject:row];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_allApps = avail;
            self->_filtered = avail;
            [self.tableView reloadData];
        });
    });
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    NSString *q = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (q.length == 0) {
        _filtered = _allApps;
    } else {
        NSMutableArray *m = [NSMutableArray new];
        for (NSDictionary *row in _allApps) {
            if ([row[@"name"] localizedCaseInsensitiveContainsString:q] ||
                [row[@"bundleID"] localizedCaseInsensitiveContainsString:q]) {
                [m addObject:row];
            }
        }
        _filtered = m;
    }
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView; (void)section;
    return (NSInteger)_filtered.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"a"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"a"];
    NSDictionary *row = _filtered[(NSUInteger)indexPath.row];
    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    cfg.text = row[@"name"];
    cfg.secondaryText = row[@"bundleID"];
    cfg.image = wq_profiles_app_icon(row[@"bundleID"]) ?: [UIImage systemImageNamed:@"app.fill"];
    cfg.imageProperties.maximumSize = CGSizeMake(32, 32);
    cfg.imageProperties.cornerRadius = 7;
    cell.contentConfiguration = cfg;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = _filtered[(NSUInteger)indexPath.row];
    NSString *bid = row[@"bundleID"];
    NSString *name = row[@"name"];
    [self.navigationController popViewControllerAnimated:YES];
    if (_onPick) _onPick(bid, name);
}

@end

#pragma mark - UI: Independent Profiles Tab Root

@implementation WQProfilesViewController {
    NSArray<NSDictionary *> *_managedApps; // {bundleID, name, activeName, count}
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = WQProfilesLocalized(@"Profiles");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    wq_profiles_install_background(self);
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addAppTapped)];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reloadManagedApps)
                                               name:kWQProfilesChangedNotification object:nil];
    [self reloadManagedApps];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self reloadManagedApps];
}

- (void)reloadManagedApps
{
    dispatch_async(wq_profiles_io_queue(), ^{
        wq_profiles_ensure_display_names_loaded();
        NSString *root = wq_profiles_root();
        NSArray<NSString *> *dirs = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil] ?: @[];
        NSMutableArray<NSDictionary *> *items = [NSMutableArray new];
        for (NSString *bid in dirs) {
            NSDictionary *m = wq_read_manifest(bid);
            if (!m) continue;
            NSString *activeID = m[@"ActiveProfileID"];
            NSString *activeName = activeID;
            for (NSDictionary *p in m[@"Profiles"]) {
                if ([p[@"ProfileID"] isEqualToString:activeID]) {
                    activeName = p[@"Name"];
                    break;
                }
            }
            [items addObject:@{
                @"bundleID": bid,
                @"name": wq_profiles_display_name(bid) ?: bid,
                @"activeName": activeName ?: @"",
                @"count": @([m[@"Profiles"] count]),
            }];
        }
        [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_managedApps = items;
            [self.tableView reloadData];
        });
    });
}

- (void)addAppTapped
{
    NSMutableSet<NSString *> *managed = [NSMutableSet new];
    for (NSDictionary *item in _managedApps) [managed addObject:item[@"bundleID"]];
    WQProfileAppPickerViewController *picker = [[WQProfileAppPickerViewController alloc]
        initWithManagedBundleIDs:managed onPick:^(NSString *bundleID, NSString *name) {
            [self startOnboardingForBundleID:bundleID appName:name];
        }];
    [self.navigationController pushViewController:picker animated:YES];
}

- (void)startOnboardingForBundleID:(NSString *)bundleID appName:(NSString *)appName
{
    UIAlertController *notice = wq_profiles_alert_controller(
        WQProfilesLocalized(@"Keychain Notice"),
        WQProfilesLocalized(@"Profiles switch only local app container data and Bound App Groups. System Keychain items are not switched; apps that store tokens in Keychain may stay signed in."),
        UIAlertControllerStyleAlert);
    [notice addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [notice addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Continue"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        dispatch_async(wq_profiles_io_queue(), ^{
            NSArray<NSString *> *recommended = wq_recommended_group_ids(bundleID);
            dispatch_async(dispatch_get_main_queue(), ^{
                WQProfileGroupsPickerViewController *groupsVC = [[WQProfileGroupsPickerViewController alloc]
                    initWithBundleID:bundleID selectedGroupIDs:recommended onComplete:^(NSArray<NSString *> *groupIDs) {
                        [self promptInitialProfileNameForBundleID:bundleID appName:appName boundGroups:groupIDs];
                    }];
                [self.navigationController pushViewController:groupsVC animated:YES];
            });
        });
    })];
    [self presentViewController:notice animated:YES completion:nil];
}

- (void)promptInitialProfileNameForBundleID:(NSString *)bundleID appName:(NSString *)appName boundGroups:(NSArray<NSString *> *)groupIDs
{
    UIAlertController *ac = wq_profiles_alert_controller(
        WQProfilesLocalized(@"Name Current Account"),
        WQProfilesLocalized(@"Give a name to the data currently inside this app's container. It will become your initial Active Profile."),
        UIAlertControllerStyleAlert);
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = WQProfilesLocalized(@"Account 1");
    }];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [ac addAction:wq_profiles_alert_action(WQProfilesLocalized(@"Enable Profiles"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *initialName = ac.textFields.firstObject.text ?: @"";
        dispatch_async(wq_profiles_io_queue(), ^{
            NSString *err = nil;
            BOOL ok = wq_enable_profiles_for_app(bundleID, initialName, groupIDs, &err);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self reloadManagedApps];
                if (ok) {
                    WQAppProfilesViewController *vc = [[WQAppProfilesViewController alloc] initWithBundleID:bundleID appName:appName];
                    [self.navigationController pushViewController:vc animated:YES];
                } else {
                    wq_profiles_alert(self, WQProfilesLocalized(@"Setup Failed"), err ?: WQProfilesLocalized(@"Unknown error"));
                }
            });
        });
    })];
    [self presentViewController:ac animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView; (void)section;
    return MAX((NSInteger)_managedApps.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"m"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"m"];
    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    if (_managedApps.count == 0) {
        cfg.text = WQProfilesLocalized(@"No Managed Apps");
        cfg.secondaryText = WQProfilesLocalized(@"Tap + to enable multi-profile switching for an app.");
        cfg.image = [UIImage systemImageNamed:@"person.2.crop.square.stack"];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        NSDictionary *item = _managedApps[(NSUInteger)indexPath.row];
        cfg.text = item[@"name"];
        cfg.secondaryText = WQProfilesLocalizedFormat(@"Active: %@ · %@ profiles", item[@"activeName"], item[@"count"]);
        cfg.image = wq_profiles_app_icon(item[@"bundleID"]) ?: [UIImage systemImageNamed:@"app.fill"];
        cfg.imageProperties.maximumSize = CGSizeMake(32, 32);
        cfg.imageProperties.cornerRadius = 7;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    cell.contentConfiguration = cfg;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_managedApps.count == 0) return;
    NSDictionary *item = _managedApps[(NSUInteger)indexPath.row];
    WQAppProfilesViewController *vc = [[WQAppProfilesViewController alloc] initWithBundleID:item[@"bundleID"] appName:item[@"name"]];
    [self.navigationController pushViewController:vc animated:YES];
}

@end
