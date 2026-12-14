-- The host's job records and the record that ends the run, in order, as the
-- rows `decode` in main.roc reads. `id` is NULL on the end record and
-- `outcome` on every record but `job.completed`.
--
-- `lost` is the number of records missing from the whole recording, the
-- same on every row. The platform numbers records from 1 and leaves a
-- number unused when it drops a record, so the highest number less the
-- number of records is how many were lost, whichever rows this query keeps.
SELECT seq,
       name,
       payload ->> 'id' AS id,
       payload ->> 'outcome' AS outcome,
       (SELECT max(seq) - count(*) FROM trace) AS lost
FROM trace
WHERE scope = 'host' AND (name LIKE 'job.%' OR name = 'run.end')
ORDER BY seq;
