# Retry architecture
- Keep provider generation in server-only helpers; authenticated wrappers and scheduled handlers call helpers, never RPC stubs, to preserve Worker boundaries.
- Stage retry schema and cron configuration outside automatically applied migration/deployment paths until explicit approval; execution flags default off to protect existing records.
- Share database-enforced usage reservations and token-fenced queue leases across interactive and scheduled execution; fail closed when enforcement is unavailable.
- Test retry SQL against a disposable local database and provider calls against fakes; never use production queue records in tests.
- Route usage certification through service-role-only RPCs and use atomic reservations whenever the schema is present, even with retry execution disabled, to close client tampering and concurrent quota bypasses.
- Serialize usage append and reservation completion with the same owner/day advisory lock as reservation creation so evidence transitions cannot expose extra quota slots.
- Tombstone removed queue entries instead of deleting them so enqueue cannot recreate rows with reset attempts or lost history.