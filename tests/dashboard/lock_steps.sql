-- The steps one example recorded, in order, as `the recorded lock` reads them.
SELECT payload
FROM trace
WHERE scope = 'app' AND name = 'lock step'
ORDER BY seq;
