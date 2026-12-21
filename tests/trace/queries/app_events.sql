-- The app's records of each fuzz member, in order, as the rows
-- `TransferOrder.decode` reads: one recording for each member. A fuzz member
-- is where an app's events are recorded: `scope` is `app` on the events its
-- examples made, and the host's `app.gap` says how many events of an
-- example the worker dropped.
--
-- `value` is what the app gave `Star.event!`, as the JSON the platform
-- encoded, and is NULL on every other record. `worker_seq` is the event's
-- number in the app's own order for its input.
SELECT printf('%03d-%s', t.seq_order, t.name) AS trace,
       r.seq,
       r.scope,
       r.phase,
       r.name,
       r.worker_seq,
       CASE WHEN r.scope = 'app' AND r.phase = 'point' THEN r.payload END AS value,
       CASE WHEN r.scope = 'host' THEN r.payload ->> 'dropped' END AS dropped
FROM trace r
JOIN targets t USING (target_id)
WHERE t.kind = 'fuzz' AND (r.scope = 'app' OR r.name = 'app.gap')
ORDER BY trace, r.seq;
