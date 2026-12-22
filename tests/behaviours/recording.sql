-- A whole recording: an order is paid, and then ships.
CREATE TABLE trace (seq INTEGER PRIMARY KEY, scope TEXT NOT NULL, name TEXT NOT NULL, payload TEXT);
CREATE TABLE trace_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE VIEW trace_integrity AS
SELECT count(*) AS records,
       coalesce(max(seq), 0) - count(*) AS lost,
       EXISTS (SELECT 1 FROM trace WHERE name = 'run.end') AS ended
FROM trace;
INSERT INTO trace VALUES (1, 'app', 'event', 'pay'), (2, 'app', 'event', 'ship'), (3, 'app', 'event', 'pay'), (4, 'host', 'run.end', NULL);
