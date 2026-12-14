-- The suite's own records and each member's grade, in order, as the rows
-- `SuiteRun.decode` reads.
SELECT r.seq,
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
