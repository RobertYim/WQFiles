#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Root folder for profile archives and manifests: Documents/Profiles.
NSString *wq_profiles_root(void);

// Standalone localization lookup for WQProfiles strings.
NSString *WQProfilesLocalized(NSString *key);
NSString *WQProfilesLocalizedFormat(NSString *key, ...) NS_FORMAT_FUNCTION(1, 2);

// Idempotent crash recovery called on the serial I/O queue at launch.
// Returns a user-facing summary message if an interrupted profile switch was
// recovered or closed, or nil when nothing needed attention.
NSString *_Nullable wq_recover_interrupted_profile_switch(void);

// Independent Profiles tab root controller listing all Managed Apps.
@interface WQProfilesViewController : UITableViewController
@end

NS_ASSUME_NONNULL_END
