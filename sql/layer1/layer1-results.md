-- =====================================================================
-- Checkpoint 1.4: Break the Iceberg table on purpose (Athena only)
-- ---------------------------------------------------------------------
-- Run each step in the Athena console, one statement at a time.
-- Replace these placeholders first:
--   osha          -> your Glue database
--   inspection      -> your existing Iceberg table (left untouched)
--   s3://your-bucket -> your bucket
--
-- Everything runs on COPIES, so the September table stays as-is.
-- After each query, note "Data scanned" and "Run time" from the
-- console's query stats in the results log at the bottom.
-- Expected cost: well under a dollar.
-- =====================================================================


-- ---------------------------------------------------------------------
-- STEP 0. Baseline: confirm the source table and look at its metadata
-- ---------------------------------------------------------------------
SELECT COUNT(*) FROM osha.inspection;
--5199043

-- Snapshot history: every commit the table has seen
SELECT committed_at, snapshot_id, operation
FROM "osha"."inspection$snapshots"
ORDER BY committed_at;
/*
1
2026-09-10 00:30:41.597 UTC
981526970255273649
append
2
2026-09-11 01:21:11.848 UTC
3444477721277861777
append
*/

-- File layout: how many data files, and how big
SELECT COUNT(*) AS file_count,
       ROUND(AVG(file_size_in_bytes) / 1048576.0, 1) AS avg_mb,
       ROUND(SUM(file_size_in_bytes) / 1048576.0, 1) AS total_mb
FROM "osha"."inspection$files";
#	file_count	avg_mb	total_mb
#1	58	4.3	251.1


-- ---------------------------------------------------------------------
-- STEP 1. Two test copies: one unpartitioned, one partitioned by year
--         (also re-measures Finding 2 with numbers you can show)
-- ---------------------------------------------------------------------
CREATE TABLE osha.insp_flat
WITH (
  table_type  = 'ICEBERG',
  is_external = false,
  location    = 's3://dol-data-jd/iceberg-test/insp_flat/'
) AS
SELECT * FROM osha.inspection;

CREATE TABLE osha.insp_part
WITH (
  table_type   = 'ICEBERG',
  is_external  = false,
  location     = 's3://dol-data-jd/iceberg-test/insp_part/',
  partitioning = ARRAY['year(open_date)']
) AS
SELECT * FROM osha.inspection;

-- Same query against each. Record data scanned and run time for both.
SELECT COUNT(*) FROM osha.insp_flat
WHERE open_date BETWEEN DATE '2020-01-01' AND DATE '2020-12-31';
/*
Time in queue:
101 ms
Run time:
851 ms
Engine:
Athena v3
Data scanned:
7.87 MB
*/

SELECT COUNT(*) FROM osha.insp_part
WHERE open_date BETWEEN DATE '2020-01-01' AND DATE '2020-12-31';
-- Finding 2 check: if both scans are under 10 MB, the bill is identical.
/*

Time in queue:
74 ms
Run time:
945 ms
Engine:
Athena v3
Data scanned:
57.92 KB
*/

-- ---------------------------------------------------------------------
-- STEP 2. Schema evolution
-- ---------------------------------------------------------------------
ALTER TABLE osha.insp_part ADD COLUMNS (test_note string);

-- Old rows should show NULL for the new column; no files rewritten.
SELECT activity_nr, test_note FROM osha.insp_part LIMIT 5;

-- Rename it. Iceberg tracks columns by ID, so data should survive.
ALTER TABLE osha.insp_part CHANGE COLUMN test_note writer_note string;
SELECT activity_nr, writer_note FROM osha.insp_part LIMIT 5;

-- Did either change create a new snapshot? (Schema changes usually don't.)
SELECT committed_at, operation FROM "osha"."insp_part$snapshots"
ORDER BY committed_at;


-- ---------------------------------------------------------------------
-- STEP 3. Concurrent writes (the conflict test)
-- ---------------------------------------------------------------------
-- Open TWO Athena query tabs. Paste one statement in each and click
-- Run in both within a second or two of each other.

-- Tab A:
UPDATE osha.insp_part SET writer_note = 'writer A'
WHERE year(open_date) = 2021;

-- Tab B:
UPDATE osha.insp_part SET writer_note = 'writer B'
WHERE year(open_date) = 2020;

-- Expect one to succeed and one to fail with a commit conflict
-- (ICEBERG_COMMIT_ERROR or similar). Copy the exact error text.
-- If both succeed, they ran one after the other. Try again faster.

-- Which writer won?
SELECT writer_note, COUNT(*) FROM osha.insp_part
WHERE year(open_date) = 2020 GROUP BY writer_note;
--writer B won

-- Athena writes UPDATEs as merge-on-read: look for new delete files.
SELECT content, COUNT(*) AS files
FROM "osha"."insp_part$files" GROUP BY content;
-- content 0 = data files, 1 = position delete files
--content = 0 , files = 60 

-- ---------------------------------------------------------------------
-- STEP 4. Time travel: read the table as it was before the update
-- ---------------------------------------------------------------------
-- Pick the snapshot_id from just before the UPDATE:
SELECT committed_at, snapshot_id, operation
FROM "osha"."insp_part$snapshots" ORDER BY committed_at;

SELECT writer_note, COUNT(*)
FROM osha.insp_part FOR VERSION AS OF 6202285196176972667  -- paste id
WHERE year(open_date) = 2020 GROUP BY writer_note;
-- Should show NULL: the pre-update state, read from the same table.
-- both my updates worked the first time so got writerA , 52992

-- ---------------------------------------------------------------------
-- STEP 5. Small-files problem, then compaction
-- ---------------------------------------------------------------------
-- Run this INSERT about 10 times. Each run commits a tiny new file.
INSERT INTO osha.insp_part
SELECT * FROM osha.insp_part
WHERE year(open_date) = 2021 LIMIT 500;

-- Count the damage
SELECT COUNT(*) AS file_count,
       ROUND(AVG(file_size_in_bytes) / 1024.0, 1) AS avg_kb
FROM "osha"."insp_part$files";

#  #	file_count	avg_kb
#  1	70	3804.3


-- Compact: rewrite small files and fold in the delete files
OPTIMIZE osha.insp_part REWRITE DATA USING BIN_PACK;

-- Re-count. Fewer, larger files, and the delete files should be gone.
SELECT content, COUNT(*) AS files,
       ROUND(AVG(file_size_in_bytes) / 1048576.0, 2) AS avg_mb
FROM "osha"."insp_part$files" GROUP BY content;

#. #	content	files	avg_mb
#. 1	0	57	4.4


-- Remove expired snapshots and orphaned files from S3
VACUUM osha.insp_part;


-- ---------------------------------------------------------------------
-- STEP 6. Partition evolution (expected to fail, and that's a finding)
-- ---------------------------------------------------------------------
-- Iceberg supports changing a table's partition spec in place.
-- Athena may not expose this; Spark (EMR or a Glue job) does.
ALTER TABLE osha.insp_part ADD PARTITION FIELD month(open_date);
-- Record the exact error. "Athena can't evolve partitions" is a real
-- engine limitation worth one line in the next write-up.

# line 1:32: mismatched input 'PARTITION'. Expecting: '.', 'ADD'

-- ---------------------------------------------------------------------
-- STEP 7. Clean up the test copies
-- ---------------------------------------------------------------------
DROP TABLE osha.insp_flat;
DROP TABLE osha.insp_part;
-- Then confirm s3://your-bucket/iceberg-test/ is empty; delete it if not.


-- =====================================================================
-- RESULTS LOG (fill in as you go)
-- ---------------------------------------------------------------------
-- Step 0  source rows: 5199043  files: 58  avg MB: 4.3
-- Step 1  flat query: 7.87 MB scanned, 101 ms
--         part query: 57.92 KB scanned, 74 ms
-- Step 2  new snapshot after ADD/RENAME?  N
-- Step 3  conflict error text: ICEBERG_COMMIT_ERROR: Failed to commit Iceberg update to table: osha.insp_part
This query ran against the "osha" database, unless qualified by the query. Please post the error message on our forum  or contact customer support  with Query Id: 9a75613c-4046-4d1c-bf3e-e92728141450
--         winner: WriterA (was started first)  delete files created: 3
-- Step 4  time travel showed pre-update state? Y
-- Step 5  files before OPTIMIZE: 70  after: 57_
-- Step 6  partition evolution error: sline 1:32: mismatched input 'PARTITION'. Expecting: '.', 'ADD'
-- =====================================================================
