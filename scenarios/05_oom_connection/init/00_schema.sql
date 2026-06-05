-- Scenario 5 — a wide table with DELIBERATELY UNINDEXED grouping/sort columns so
-- the attack query is forced into a block-nested-loop join + on-disk/in-memory temp
-- table + filesort, each of which pulls per-connection buffers.
CREATE DATABASE IF NOT EXISTS chaos;
USE chaos;

DROP TABLE IF EXISTS big;
CREATE TABLE big (
  id      INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  grp     INT          NOT NULL,   -- UNINDEXED  → GROUP BY builds a temp table
  sortkey INT          NOT NULL,   -- UNINDEXED  → ORDER BY does a filesort
  pad     VARCHAR(120) NOT NULL,
  pad2    VARCHAR(120) NOT NULL
) ENGINE=InnoDB;
