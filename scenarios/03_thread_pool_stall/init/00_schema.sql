-- Scenario 3 — sysbench prepares its own hot table; we just ensure the database
-- exists so the prepare step has somewhere to land.
CREATE DATABASE IF NOT EXISTS bench;
