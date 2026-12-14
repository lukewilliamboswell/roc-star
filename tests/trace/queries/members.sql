-- Every record of each suite member, in order, as the rows
-- `SuiteStream.decode` reads: one recording for each member, named after its
-- place, kind and name.
--
-- The supervisor runs one member at a time, so a member's records are one
-- unbroken run of sequence numbers. All of them are kept, so that
-- `Model.in_sequence` can see a record lost among them, and `lost` counts
-- the records lost anywhere in the run.
--
-- `facts` is a record's payload when the supervisor composed it. The
-- payload of an app's `Star.event!` is the app's own value, whose keys may
-- be spelled like the supervisor's.
WITH recorded AS (
    SELECT *, CASE WHEN NOT (scope = 'app' AND phase = 'point') THEN payload END AS facts FROM trace
)
SELECT printf('%03d-%s-%s', t.seq_order, t.kind, t.name) AS trace,
       r.seq,
       (SELECT lost FROM trace_integrity) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'detail') AS detail,
       CASE WHEN (SELECT value FROM trace_meta WHERE key = 'host_os') = 'windows' THEN 'windows' ELSE 'posix' END AS system,
       r.scope,
       r.phase,
       r.name,
       coalesce(r.facts ->> 'kind', '') AS kind,
       coalesce(r.facts ->> 'role', '') AS role,
       coalesce(r.facts ->> 'tag', '') AS tag,
       coalesce(r.facts ->> 'verdict', -1) AS verdict,
       coalesce(r.facts -> 'needs', '[]') AS needs,
       coalesce(r.facts -> 'names', '[]') AS names,
       coalesce(r.facts ->> 'sha256', '') AS sha256,
       coalesce(r.facts ->> 'claim', -1) AS claim,
       coalesce(r.facts ->> 'inputs', -1) AS inputs,
       coalesce(r.facts ->> 'accepted', -1) AS accepted,
       coalesce(r.facts ->> 'error', '') AS error,
       coalesce(r.facts ->> 'reason', '') AS reason,
       coalesce(r.facts ->> 'status', '') AS status,
       coalesce(r.facts ->> 'exited', -1) AS exited,
       coalesce(r.facts ->> 'exit_code', -1) AS exit_code,
       coalesce(r.facts ->> 'truncated', -1) AS truncated,
       coalesce(r.facts ->> 'reaped', -1) AS reaped,
       coalesce(r.facts ->> 'unread_bytes', 0) AS unread
FROM recorded r
JOIN targets t USING (target_id)
ORDER BY trace, r.seq;
