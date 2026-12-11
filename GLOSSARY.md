# WQFiles

WQFiles is an iOS file browser, app data manager, and cache cleaner built on `worse_query` that accesses app and group containers without a jailbreak.

## Language

**Profile**:
A named, mutable account data slot for an app, containing its container data (`Documents` and `Library`) and its **Bound App Groups**.
_Avoid_: Account, slot, clone, backup

**Active Profile**:
The single **Profile** whose data currently resides in the app's live container and **Bound App Groups**.
_Avoid_: Current account, online profile

**Inactive Profile**:
A **Profile** whose data is currently archived in WQFiles storage rather than in the app's live container.
_Avoid_: Standby profile, offline profile

**Managed App**:
An installed app that has enabled multi-account switching and has at least one **Profile**.
_Avoid_: Multi-account app

**Bound App Groups**:
The set of App Group containers (`group.*`) associated with a **Managed App** so that their data switches together with its **Profile**.
_Avoid_: Linked groups, shared folders

**Backup**:
An immutable, point-in-time snapshot of an app or App Group stored in `AppBackups` for archival, sharing, or restoration, separate from **Profile** switching.
_Avoid_: Profile, archive
