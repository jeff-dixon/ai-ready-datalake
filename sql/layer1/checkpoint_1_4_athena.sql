-- =====================================================================
-- Checkpoint 1.4: Break the Iceberg table on purpose (Athena only)
-- ---------------------------------------------------------------------
-- Run each step in the Athena console, one statement at a time.
-- Replace these placeholders first:
--   your_db          -> your Glue database
--   inspections      -> your existing Iceberg table (left untouched)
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
SELECT COUNT(*) FROM your_db.inspections;

-- Snapshot history: every commit the table has seen
SELECT committed_at, snapshot_id, operation
FROM "your_db"."inspections$snapshots"
ORDER BY committed_at;

-- File layout: how many data files, and how big
SELECT COUNT(*) AS file_count,
       ROUND(AVG(file_size_in_bytes) / 1048576.0, 1) AS avg_mb,
       ROUND(SUM(file_size_in_bytes) / 1048576.0, 1) AS total_mb
FROM "your_db"."inspections$files";


-- ---------------------------------------------------------------------
-- STEP 1. Two test copies: one unpartitioned, one partitioned by year
--         (also re-measures Finding 2 with numbers you can show)
-- ---------------------------------------------------------------------
CREATE TABLE your_db.insp_flat
WITH (
  table_type  = 'ICEBERG',
  is_external = false,
  location    = 's3://your-bucket/iceberg-test/insp_flat/'
) AS
SELECT * FROM your_db.inspections;

CREATE TABLE your_db.insp_part
WITH (
  table_type   = 'ICEBERG',
  is_external  = false,
  location     = 's3://your-bucket/iceberg-test/insp_part/',
  partitioning = ARRAY['year(open_date)']
) AS
SELECT * FROM your_db.inspections;

-- Same query against each. Record data scanned and run time for both.
SELECT COUNT(*) FROM your_db.insp_flat
WHERE open_date BETWEEN DATE '2020-01-01' AND DATE '2020-12-31';

SELECT COUNT(*) FROM your_db.insp_part
WHERE open_date BETWEEN DATE '2020-01-01' AND DATE '2020-12-31';
-- Finding 2 check: if both scans are under 10 MB, the bill is identical.


-- ---------------------------------------------------------------------
-- STEP 2. Schema evolution
-- ---------------------------------------------------------------------
ALTER TABLE your_db.insp_part ADD COLUMNS (test_note string);

-- Old rows should show NULL for the new column; no files rewritten.
SELECT activity_nr, test_note FROM your_db.insp_part LIMIT 5;

-- Rename it. Iceberg tracks columns by ID, so data should survive.
ALTER TABLE your_db.insp_part CHANGE COLUMN test_note writer_note string;
SELECT activity_nr, writer_note FROM your_db.insp_part LIMIT 5;

-- Did either change create a new snapshot? (Schema changes usually don't.)
SELECT committed_at, operation FROM "your_db"."insp_part$snapshots"
ORDER BY committed_at;


-- ---------------------------------------------------------------------
-- STEP 3. Concurrent writes (the conflict test)
-- ---------------------------------------------------------------------
-- Open TWO Athena query tabs. Paste one statement in each and click
-- Run in both within a second or two of each other.

-- Tab A:
UPDATE your_db.insp_part SET writer_note = 'writer A'
WHERE year(open_date) = 2020;

-- Tab B:
UPDATE your_db.insp_part SET writer_note = 'writer B'
WHERE year(open_date) = 2020;

-- Expect one to succeed and one to fail with a commit conflict
-- (ICEBERG_COMMIT_ERROR or similar). Copy the exact error text.
-- If both succeed, they ran one after the other. Try again faster.

-- Which writer won?
SELECT writer_note, COUNT(*) FROM your_db.insp_part
WHERE year(open_date) = 2020 GROUP BY writer_note;

-- Athena writes UPDATEs as merge-on-read: look for new delete files.
SELECT content, COUNT(*) AS files
FROM "your_db"."insp_part$files" GROUP BY content;
-- content 0 = data files, 1 = position delete files


-- ---------------------------------------------------------------------
-- STEP 4. Time travel: read the table as it was before the update
-- ---------------------------------------------------------------------
-- Pick the snapshot_id from just before the UPDATE:
SELECT committed_at, snapshot_id, operation
FROM "your_db"."insp_part$snapshots" ORDER BY committed_at;

SELECT writer_note, COUNT(*)
FROM your_db.insp_part FOR VERSION AS OF 1234567890123456789  -- paste id
WHERE year(open_date) = 2020 GROUP BY writer_note;
-- Should show NULL: the pre-update state, read from the same table.


-- ---------------------------------------------------------------------
-- STEP 5. Small-files problem, then compaction
-- ---------------------------------------------------------------------
-- Run this INSERT about 10 times. Each run commits a tiny new file.
INSERT INTO your_db.insp_part
SELECT * FROM your_db.insp_part
WHERE year(open_date) = 2021 LIMIT 500;

-- Count the damage
SELECT COUNT(*) AS file_count,
       ROUND(AVG(file_size_in_bytes) / 1024.0, 1) AS avg_kb
FROM "your_db"."insp_part$files";

-- Compact: rewrite small files and fold in the delete files
OPTIMIZE your_db.insp_part REWRITE DATA USING BIN_PACK;

-- Re-count. Fewer, larger files, and the delete files should be gone.
SELECT content, COUNT(*) AS files,
       ROUND(AVG(file_size_in_bytes) / 1048576.0, 2) AS avg_mb
FROM "your_db"."insp_part$files" GROUP BY content;

-- Remove expired snapshots and orphaned files from S3
VACUUM your_db.insp_part;


-- ---------------------------------------------------------------------
-- STEP 6. Partition evolution (expected to fail, and that's a finding)
-- ---------------------------------------------------------------------
-- Iceberg supports changing a table's partition spec in place.
-- Athena may not expose this; Spark (EMR or a Glue job) does.
ALTER TABLE your_db.insp_part ADD PARTITION FIELD month(open_date);
-- Record the exact error. "Athena can't evolve partitions" is a real
-- engine limitation worth one line in the next write-up.


-- ---------------------------------------------------------------------
-- STEP 7. Clean up the test copies
-- ---------------------------------------------------------------------
DROP TABLE your_db.insp_flat;
DROP TABLE your_db.insp_part;
-- Then confirm s3://your-bucket/iceberg-test/ is empty; delete it if not.


-- =====================================================================
-- RESULTS LOG (fill in as you go)
-- ---------------------------------------------------------------------
-- Step 0  source rows: ______  files: ______  avg MB: ______
-- Step 1  flat query: ____ MB scanned, ____ sec
--         part query: ____ MB scanned, ____ sec
-- Step 2  new snapshot after ADD/RENAME? Y / N
-- Step 3  conflict error text: _______________________________
--         winner: ______  delete files created: ______
-- Step 4  time travel showed pre-update state? Y / N
-- Step 5  files before OPTIMIZE: ____  after: ____
-- Step 6  partition evolution error: __________________________
-- =====================================================================
