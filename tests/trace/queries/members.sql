-- Every record of each suite member, in order, as the rows
-- `SuiteStream.decode` reads: one recording for each member, named after its
-- place, kind and name.
--
-- The supervisor runs one member at a time, so a member's records are one
-- unbroken run of sequence numbers. All of them are kept, so that
-- `Model.in_sequence` can see a record lost among them, and `lost` counts
-- the records lost anywhere in the run.
SELECT printf('%03d-%s-%s', t.seq_order, t.kind, t.name) AS trace,
       r.seq,
       (SELECT lost FROM v_trace_integrity) AS lost,
       (SELECT value FROM trace_meta WHERE key = 'detail') AS detail,
       CASE WHEN (SELECT value FROM trace_meta WHERE key = 'host_build') LIKE '%+windows-%' THEN 'windows' ELSE 'posix' END AS system,
       r.scope,
       r.phase,
       r.name,
       coalesce(r.payload ->> 'kind', '') AS kind,
       coalesce(r.payload ->> 'role', '') AS role,
       coalesce(r.payload ->> 'tag', '') AS tag,
       coalesce(r.payload ->> 'verdict', -1) AS verdict,
       coalesce(r.payload -> 'needs', '[]') AS needs,
       coalesce(r.payload -> 'names', '[]') AS names,
       coalesce(r.payload ->> 'sha256', '') AS sha256,
       coalesce(r.payload ->> 'claim', -1) AS claim,
       coalesce(r.payload ->> 'inputs', -1) AS inputs,
       coalesce(r.payload ->> 'accepted', -1) AS accepted,
       coalesce(r.payload ->> 'error', '') AS error,
       coalesce(r.payload ->> 'reason', '') AS reason,
       coalesce(r.payload ->> 'status', '') AS status,
       coalesce(r.payload ->> 'exited', -1) AS exited,
       coalesce(r.payload ->> 'code', -1) AS code,
       coalesce(r.payload ->> 'truncated', -1) AS truncated,
       coalesce(r.payload ->> 'reaped', -1) AS reaped,
       coalesce(r.payload ->> 'unread_bytes', 0) AS unread
FROM trace r
JOIN targets t USING (target_id)
ORDER BY trace, r.seq;
