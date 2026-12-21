-- The job records of one run and the record that ends it, in order, as the
-- rows `decode` in main.roc reads.
SELECT seq,
       name,
       payload ->> 'id' AS id,
       payload ->> 'outcome' AS outcome
FROM trace
WHERE scope = 'host' AND (name LIKE 'job.%' OR name = 'run.end')
ORDER BY seq;
