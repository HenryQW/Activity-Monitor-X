# Sparse sample tiers with carry-forward

Raw, minute and hour tiers store a process row only when it moved past small jitter thresholds (or a heartbeat expired); readers carry the last row forward until the next row or the end of the process (the last row of an ended process covers only the time it has data for, D101). About 94 % of processes are idle, and a dense design was measured at about 6.5 GB against about 0.7 GB sparse. Process tables are keyed time first (`WITHOUT ROWID`) with no index that starts with `process_id`, so a tick appends at the right edge; this keeps the daemon under macOS's daily disk-write limit. Readers must never assume a row exists per bucket. Spec §6, decisions D6, D7.

A raw read starts with minute rows where the size cap deleted the raw rows, and changes to raw rows at a whole minute, from which they hold every process (D103). A minute or hour row does not hold over a time without rows in the dense system tier: the Mac slept or the helper was stopped.
