-- The app's actions of one run, in order, as the rows `decode` in main.roc
-- reads. `payload` holds each action as the platform stored it.
SELECT seq, payload
FROM trace
WHERE scope = 'app' AND name = 'action'
ORDER BY seq;
