-- Scenario 1 — schema: a users table that the poison pill will freeze.
CREATE DATABASE IF NOT EXISTS chaos;
USE chaos;

DROP TABLE IF EXISTS users;
CREATE TABLE users (
  id         INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  username   VARCHAR(64)  NOT NULL,
  email      VARCHAR(128) NOT NULL,
  status     TINYINT      NOT NULL DEFAULT 1,
  created_at DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_username (username)
) ENGINE=InnoDB;
