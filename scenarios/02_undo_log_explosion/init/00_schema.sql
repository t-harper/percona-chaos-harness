-- Scenario 2 — schema.
-- `transactions` is what the idle reader SELECTs from (to pin its read view).
-- `churn` is a separate database whose tables sysbench will hammer with
-- UPDATE/DELETE/INSERT — proving that purge is GLOBAL: churn on different tables
-- still inflates the History List Length while the idle reader holds its view.
CREATE DATABASE IF NOT EXISTS chaos;
USE chaos;

DROP TABLE IF EXISTS transactions;
CREATE TABLE transactions (
  id         BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  account_id INT          NOT NULL,
  amount     DECIMAL(12,2) NOT NULL,
  note       VARCHAR(100) NOT NULL DEFAULT '',
  created_at DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

INSERT INTO transactions (account_id, amount, note) VALUES
  (1, 100.00, 'seed'), (2, 200.00, 'seed'), (3, 300.00, 'seed');

-- Separate database for the sysbench write churn.
CREATE DATABASE IF NOT EXISTS churn;
