-- The app's actions and the record that ends the run, in order, as the rows
-- `decode` in main.roc reads. The app records each action under the name
-- `action`, with the action as JSON text in `payload`.
--
-- `lost` is the number of records missing from the whole recording, the
-- same on every row. The platform numbers records from 1 and leaves a
-- number unused when it drops a record, so the highest number less the
-- number of records is how many were lost, whichever rows this query keeps.
SELECT seq,
       name,
       payload,
       (SELECT max(seq) - count(*) FROM trace) AS lost
FROM trace
WHERE (scope = 'app' AND name = 'action') OR (scope = 'host' AND name = 'run.end')
ORDER BY seq;
