-- Scenario 4 — PRIMARY schema.
-- sql_log_bin=0: the schema/seed are loaded identically and independently on BOTH
-- nodes, so they must NOT be binlogged/replicated (replication carries only the attack).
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

-- Generates N tiny, independent INSERT transactions (the "web traffic" that queues
-- behind the giant DELETE). Primary-only; ROW events are what replicate.
DROP PROCEDURE IF EXISTS gen_events;
DELIMITER //
CREATE PROCEDURE gen_events(IN n INT)
BEGIN
  DECLARE i INT DEFAULT 0;
  WHILE i < n DO
    INSERT INTO events (payload) VALUES (CONCAT('evt-', i));
    SET i = i + 1;
  END WHILE;
END//
DELIMITER ;
