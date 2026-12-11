# Use Move/Clone-First Strategy for Profile Switching

We decided to switch **Profile** data using move or APFS clone operations backed by a crash-recovery journal, rather than reusing the full-copy-then-clear flow used by **Backup** restore.

## Considered Options

- **Copy + Clear (reuse `WQApps` restore)**: Simpler and already battle-tested, but requires double disk space and takes minutes for multi-gigabyte apps on every account switch.
- **Move / APFS Clone + Journal**: Minimizes extra disk usage and makes switching near-instant on the same APFS volume, at the cost of requiring strict pre-switch write checks (blocking when the target app is running) and transactional recovery if interrupted.

## Consequences

- Switching must block and prompt the user to force-close the target app whenever active writes are detected, rather than offering a "switch anyway" fallback.
- If `worse_query` sandbox constraints prevent cross-container `rename` on some iOS builds, the implementation must fall back to APFS `clonefile` or staged move while preserving the same journaled atomicity guarantees.
