#import "WQProfilesAdapter.h"
#import "WQProfiles.h"
#import "WQAccess.h"
#import "WQAccessSafety.h"
#import "WQLaunchServices.h"
#import "WQLocalization.h"
#import "WQUI.h"
#include <stdarg.h>

#pragma mark - Localization

// Look up WQProfiles.strings in the active language's .lproj bundle, falling
// back to en.lproj/WQProfiles.strings when the picked language has no standalone
// table (so the other 42 upstream Localizable.strings files stay untouched).
static NSBundle *_Nullable wq_profiles_bundle_for_language(NSString *code)
{
    if (!code.length || [code containsString:@"/"] || [code hasPrefix:@"."]) return nil;
    NSBundle *main = NSBundle.mainBundle;
    NSString *path = [main pathForResource:code ofType:@"lproj"]
        ?: [main.resourcePath stringByAppendingPathComponent:[code stringByAppendingPathExtension:@"lproj"]];
    NSBundle *picked = path ? [NSBundle bundleWithPath:path] : nil;
    return [picked pathForResource:@"WQProfiles" ofType:@"strings"] ? picked : nil;
}

static NSBundle *wq_profiles_strings_bundle(void)
{
    static NSBundle *bundle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundle = wq_profiles_bundle_for_language(WQLanguageInUse())
            ?: wq_profiles_bundle_for_language(@"en")
            ?: NSBundle.mainBundle;
    });
    return bundle;
}

NSString *WQProfilesLocalized(NSString *key)
{
    if (!key.length || WQIsVerbatim(key)) return key;
    NSString *value = [wq_profiles_strings_bundle() localizedStringForKey:key value:nil table:@"WQProfiles"];
    return value ?: key;
}

NSString *WQProfilesLocalizedFormat(NSString *key, ...)
{
    va_list args;
    va_start(args, key);
    NSString *text = [[NSString alloc] initWithFormat:WQProfilesLocalized(key) arguments:args];
    va_end(args);
    return text;
}

#pragma mark - Queue & Logging

dispatch_queue_t wq_profiles_io_queue(void)
{
    return wq_io();
}

void wq_profiles_log(NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    wq_log(@"%@", message);
}

#pragma mark - Container & App Group Discovery

void wq_profiles_ensure_display_names_loaded(void)
{
    if (!wq_display_names_loaded()) wq_load_display_names();
}

NSArray<NSString *> *wq_profiles_container_paths(void)
{
    return wq_ls_container_paths(nil) ?: @[];
}

NSDictionary<NSString *, NSString *> *wq_profiles_group_folders(void)
{
    return wq_ls_group_folders();
}

NSString *_Nullable wq_profiles_bundle_id_for_container(NSString *path)
{
    return wq_bundle_id_for_container(path);
}

NSString *_Nullable wq_profiles_display_name(NSString *bundleID)
{
    return wq_display_name(bundleID);
}

#pragma mark - File Access & Safety Primitives

BOOL wq_profiles_grant(NSString *path)
{
    return wq_grant(path);
}

BOOL wq_profiles_stat(NSString *path, struct stat *st)
{
    return wq_stat(path, st);
}

NSArray<NSString *> *_Nullable wq_profiles_list(NSString *dir, NSString *_Nullable *_Nullable errorText)
{
    return wq_list(dir, errorText);
}

int wq_profiles_open_dir_no_links(NSString *path)
{
    return WQOpenDirectoryNoLinks(path);
}

BOOL wq_profiles_purge_contents(NSString *dir, unsigned long long *freed)
{
    return wq_purge_contents(dir, freed);
}

BOOL wq_profiles_purge_contents_keeping_metadata(NSString *dir, unsigned long long *freed)
{
    return wq_purge_contents_keeping_metadata(dir, freed);
}

BOOL wq_profiles_write_data_durably(NSData *data, NSString *path, NSString *_Nullable *_Nullable errorText)
{
    return wq_write_data_durably(data, path, errorText);
}

NSString *_Nullable wq_profiles_sqlite_lock_refusal(NSString *path)
{
    return wq_sqlite_family_refusal(path);
}

#pragma mark - UI Helpers

UIImage *_Nullable wq_profiles_app_icon(NSString *_Nullable bundleID)
{
    return wq_app_icon(bundleID);
}

void wq_profiles_install_background(UIViewController *vc)
{
    wq_prism_install_background(vc);
}

void wq_profiles_alert(UIViewController *host, NSString *title, NSString *_Nullable message)
{
    wq_alert(host, WQVerbatim(title), WQVerbatim(message));
}

UIAlertController *wq_profiles_alert_controller(NSString *_Nullable title, NSString *_Nullable message, UIAlertControllerStyle style)
{
    return wq_alert_controller(WQVerbatim(title), WQVerbatim(message), style);
}

UIAlertAction *wq_profiles_alert_action(NSString *title, UIAlertActionStyle style, void (^_Nullable handler)(UIAlertAction *))
{
    return wq_alert_action(WQVerbatim(title), style, handler);
}
