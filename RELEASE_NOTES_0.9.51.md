> **Requires:** iOS 26.0 – 26.7.2, or iOS 27.0 up to 27.3 beta 1. **Not supported:** iOS 27.3 beta 2 and later, where Apple patched worse_query. Tested on iOS 27.0.1, 27.2.1, 27.3 beta 1 (confirmed by a user) and 26.7.1; see [Tested devices](https://github.com/kolbicz/WQFiles#tested-devices).
> **Needs:** a sideloading tool that keeps the App Group entitlement; see [Signing](https://github.com/kolbicz/WQFiles#signing-the-app-group) in the README.

# Worse Query Files 0.9.51

Pick the right icon for sideloaded apps, App Store icons for apps sold only in your language's store, and fixes for restoring SQLite databases and keeping unsaved edits.

## New

- **Choose Icon:** long-press an app in **Apps** and choose **Choose Icon…** to search the App Store and pick the app whose icon it should show. Useful for sideloaded apps re-signed under another bundle ID, which can't be found by their ID. **Reset Icon** goes back to the usual icon. Works with **App Store Icons** off too; only the search text is sent to Apple.

## Fixed

- **App Store Icons for apps from another country's store:** apps sold only in one store (for example China-only apps on a device set to the US region) kept the placeholder. WQ Files now also looks in the store for your device language before the US store. Apps marked as not found are looked up again after updating.
- **App Store Icons after a bad network answer:** a page that wasn't an App Store answer (a Wi-Fi login page, for example) marked apps as "not in the App Store" for a week. It no longer does.
- **SQLite restore could leave out rows:** restoring a database backed up together with its `-wal` file, over a database with an empty `-wal`, reported success but left out the changes that were only in the `-wal`. They are restored now.
- **Moving or renaming a database in use:** a database another app has open could be moved or renamed away from its `-wal` file, losing that app's latest changes. It is refused now, like deleting it.
- **Unsaved changes and New Design:** switching **New Design** in Settings threw away unsaved changes in an editor in another tab. It now asks you to save them first.
- **Large text files shown as hex:** a text file over 4 MB could open as hex when the preview cut fell inside a character (common in Chinese, Japanese or emoji-heavy text). It opens as text now.
- **ZIP permissions:** extracting a ZIP made every file `0644`, so scripts lost their executable bit and private files became readable to all. Stored permissions are kept now (without setuid, setgid or sticky bits).
- **Importing over a file that just changed:** when you confirmed replacing a file and it changed before the import ran, the newer version was overwritten. That import is refused now, as it already was for several files.
- **Custom inspectors with similar names:** an inspector whose name starts with a space and a dot was installed hidden, and two inspectors whose names differ only by `/` or `:` replaced each other. Both now install side by side and show up in the list.
- **Simplified Chinese:** the messages after an interrupted restore said the restore had completed; they now say the data was put back to how it was before the restore.

## Changed

- **App Store Icons footer** in Settings now says which details go to Apple and points to **Choose Icon** for sideloaded apps.
- **Translations:** two inspector error messages are translated now, and some German wording is clearer.
- **README:** lists all 44 languages.

## Credit

New design: GpGp700. Sandbox technique: [worse_query](https://github.com/forcequitOS/worse_query) by Taj C (forcequit). Container enumeration: [KAMUI](https://github.com/murk-sus/kamui-escape) by murk-sus. Resumable scans: hhh2210. Custom inspectors idea: deltaII. Shortcuts read switch: Earth10514TW. Translations: Mr3242-Scripter (30 languages), iosrxwy and FrogTool (Simplified Chinese), kinboy56 (Japanese), hfip (Arabic), hooray804 (Korean), Reinascape (Russian), romlayvn-93 (Vietnamese), buraakkcayir (Turkish review). Thanks to the user who reported the missing App Store icons. GPL-3.0-or-later.
