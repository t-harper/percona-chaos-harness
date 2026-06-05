-- Scenario 4 — REPLICA schema (must match the primary's structure exactly so ROW
-- events apply). sql_log_bin=0 so the replica's own gtid_executed stays clean.
SET sql_log_bin = 0;
CREATE DATABASE IF NOT EXISTS chaos;
USE chaos;

DROP TABLE IF EXISTS logs;
CREATE TABLE logs (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  created_at DATETIME     NOT NULL,
  lvl        TINYINT      NOT NULL,
  message    VARCHAR(120) NOT NULL,
  KEY idx_created_at (created_at)
) ENGINE=InnoDB;

DROP TABLE IF EXISTS events;
CREATE TABLE events (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  created_at DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  payload    VARCHAR(100) NOT NULL
) ENGINE=InnoDB;
