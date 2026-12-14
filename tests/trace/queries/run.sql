-- The suite's own records and each member's grade, in order, as the rows
-- `SuiteRun.decode` reads. The filter leaves gaps between the sequence
-- numbers it keeps, so `lost` carries the count of records missing from the
-- whole run.
SELECT r.seq,
       (SELECT lost FROM trace_integrity) AS lost,
       r.phase,
       r.name,
       coalesce(r.payload ->> 'members', 0) AS members,
       coalesce(r.payload ->> 'status', '') AS status,
       coalesce(r.payload ->> 'ending', '') AS ending,
       coalesce(r.payload ->> 'exit_code', 0) AS exit_code,
       coalesce(r.payload ->> 'reason', '') AS reason
FROM trace r
WHERE r.scope = 'host' AND r.name IN ('suite', 'member', 'run.end')
ORDER BY r.seq;
