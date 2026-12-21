# Keep Profiles Separate from AppBackups

We decided to model **Profile** as an independent domain concept stored under `Documents/Profiles/` rather than extending the existing `AppBackups` timestamped snapshot list.

## Considered Options

- **Extend `AppBackups`**: Reuse existing backup folders and mark one as the active profile. Rejected because `AppBackups` entries are immutable point-in-time snapshots meant for restore/sharing, whereas a **Profile** is a mutable live slot whose contents are swapped in and out on every switch.
- **Separate `Documents/Profiles/`**: Keeps mutable account slots isolated from immutable snapshots, prevents accidental deletion or confusion in the backup list, and remains visible in the Files app alongside `AppBackups`.

## Consequences

- MVP **Profile** management does not need to support ZIP sharing or import; users continue using **Backup** for archival and cross-device transfer.
- Storing under `Documents/Profiles/` makes **Profile** folders visible in the iOS Files app, so the app must tolerate or guard against missing/altered folders via recovery checks.
