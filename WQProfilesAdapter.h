#pragma once

#import <UIKit/UIKit.h>
#include <sys/stat.h>

NS_ASSUME_NONNULL_BEGIN

// Thin Branch-by-Abstraction adapter isolating WQProfiles from upstream
// WQAccess, WQAccessSafety, WQLaunchServices, WQLocalization, and WQUI APIs.

// Serial I/O queue & logging
dispatch_queue_t wq_profiles_io_queue(void);
void wq_profiles_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// Container & App Group discovery
void wq_profiles_ensure_display_names_loaded(void);
NSArray<NSString *> *wq_profiles_container_paths(void);
NSDictionary<NSString *, NSString *> *wq_profiles_group_folders(void);
NSString *_Nullable wq_profiles_bundle_id_for_container(NSString *path);
NSString *_Nullable wq_profiles_display_name(NSString *bundleID);

// File access & safety primitives
BOOL wq_profiles_grant(NSString *path);
BOOL wq_profiles_stat(NSString *path, struct stat *st);
NSArray<NSString *> *_Nullable wq_profiles_list(NSString *dir, NSString *_Nullable *_Nullable errorText);
int wq_profiles_open_dir_no_links(NSString *path);
BOOL wq_profiles_purge_contents(NSString *dir, unsigned long long *freed);
BOOL wq_profiles_purge_contents_keeping_metadata(NSString *dir, unsigned long long *freed);
BOOL wq_profiles_write_data_durably(NSData *data, NSString *path, NSString *_Nullable *_Nullable errorText);

// Whole-container switching moves SQLite sets intact, so only active locks block.
NSString *_Nullable wq_profiles_sqlite_lock_refusal(NSString *path);

// UI helpers (alert strings passed here are already localized via WQProfilesLocalized)
UIImage *_Nullable wq_profiles_app_icon(NSString *_Nullable bundleID);
void wq_profiles_install_background(UIViewController *vc);
void wq_profiles_alert(UIViewController *host, NSString *title, NSString *_Nullable message);
UIAlertController *wq_profiles_alert_controller(NSString *_Nullable title, NSString *_Nullable message, UIAlertControllerStyle style);
UIAlertAction *wq_profiles_alert_action(NSString *title, UIAlertActionStyle style, void (^_Nullable handler)(UIAlertAction *));

NS_ASSUME_NONNULL_END
