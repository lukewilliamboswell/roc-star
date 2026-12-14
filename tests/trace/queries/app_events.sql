-- The records of each fuzz member, in order, as the rows
-- `TransferOrder.decode` reads: one recording for each member. A fuzz member
-- is where an app's events are recorded: `scope` is `app` on the events its
-- examples made, and the host's `app.gap` says how many events of an
-- example the worker dropped.
--
-- `value` is what the app gave `Star.event!`, as the JSON the platform
-- encoded, and is empty for every other record. `worker_seq` is the event's
-- number in the app's own order for its input.
--
-- The host's rows are kept too, so that `Model.in_sequence` can see a record
-- lost among them, and `lost` counts the records lost anywhere in the run.
SELECT printf('%03d-%s', t.seq_order, t.name) AS trace,
       r.seq,
       (SELECT lost FROM trace_integrity) AS lost,
       r.scope,
       r.phase,
       r.name,
       coalesce(r.worker_seq, 0) AS worker_seq,
       CASE WHEN r.scope = 'app' AND r.phase = 'point' THEN coalesce(r.payload, '') ELSE '' END AS value,
       CASE WHEN r.scope = 'host' AND r.name = 'app.gap' THEN coalesce(r.payload ->> 'dropped', 0) ELSE 0 END AS dropped
FROM trace r
JOIN targets t USING (target_id)
WHERE t.kind = 'fuzz'
ORDER BY trace, r.seq;
