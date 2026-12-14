-- The records of each fuzz member, in order, as the rows
-- `TransferOrder.decode` reads: one recording for each member. A fuzz member
-- is where an app's events are recorded: `scope` is `app` on the events its
-- examples marked, and the host's `app.gap` says how many events of an
-- example the worker dropped.
--
-- The host's rows are kept too, so that `Model.in_sequence` can see a record
-- lost among them, and `lost` counts the records lost anywhere in the run.
SELECT printf('%03d-%s', t.seq_order, t.name) AS trace,
       r.seq,
       (SELECT lost FROM v_trace_integrity) AS lost,
       r.scope,
       r.phase,
       r.name,
       coalesce(r.payload ->> 'dropped', 0) AS dropped
FROM trace r
JOIN targets t USING (target_id)
WHERE t.kind = 'fuzz'
ORDER BY trace, r.seq;
