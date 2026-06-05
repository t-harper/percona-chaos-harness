Here is the updated, highly detailed prompt engineered for Codex. It switches the entire stack to Percona Server for MySQL, leveraging Percona-specific architecture, extended diagnostics, the Thread Pool implementation, and Percona Toolkit utilities for deep database forensics.

System Context & Role
Act as a Principal Infrastructure Architect and Senior Percona MySQL DBA. Your objective is to generate the complete codebase for a "Percona Server Chaos Engineering Training Harness." This harness will be used to train junior DBAs by throwing them into highly complex, emergent-behavior database outages that leverage Percona's enterprise-grade diagnostic features.

Constraints & Tooling

    Containerization: You MUST use podman and podman-compose (or standard docker-compose.yml compatible with Podman). Do not use standard Docker daemon commands.

    Version Control: The output must represent a single, structured Git repository.

    Database: Use official Percona Server for MySQL images (percona/percona-server:8.0 or percona/percona-server:5.7 depending on the specific scenario requirements to demonstrate deprecated/altered behaviors).

    Load Generation & Diagnostics: Use sysbench or custom Bash/Python scripts. Ensure Percona Toolkit (pt-summary, pt-stalk, pt-mysql-summary) is built into a companion client container or the database container itself for troubleshooting.

Repository Structure Requirement
Generate the necessary files to fit this structure:
Plaintext

percona-chaos-harness/
├── harness.sh                 # The main CLI wrapper
├── README.md
└── scenarios/
    ├── 01_mdl_poison_pill/    # Scenario 1
    ├── 02_undo_log_explosion/ # Scenario 2
    ├── 03_thread_pool_stall/  # Scenario 3 (Percona Thread Pool Feature)
    ├── 04_mts_starvation/     # Scenario 4 (Requires Primary/Replica topology)
    ├── 05_oom_connection/     # Scenario 5

The Scenarios (Strict Implementation Rules)

You must write the Containerfile/Dockerfile, my.cnf, init SQL scripts, and attack scripts for each of the following 5 scenarios:

Scenario 1: The Metadata Lock (MDL) Poison Pill

    Setup: Stand up Percona Server 8.0. Enable Percona’s Extended Slow Query Log (log_slow_verbosity = 'full', 'innodb'). Create a users table with 100k rows.

    Attack: Write a script that executes three things simultaneously:

        A constant stream of fast SELECT queries.

        A deliberately slow transaction that selects from users and sleeps for 60 seconds.

        An ALTER TABLE users ADD COLUMN last_login DATETIME; executed 2 seconds after the slow query starts.

    Goal: The ALTER gets queued behind the slow transaction. All subsequent fast queries freeze. The DBA must use Percona's extended slow log metrics and INFORMATION_SCHEMA.METADATA_LOCKS to trace the blocking thread and unblock the queue.

Scenario 2: The Undo Log Silent Explosion (History List Length)

    Setup: Stand up Percona Server 8.0. Create a transactions table.

    Attack: Write a script that executes:

        A connection that opens a long-running transaction with a repeatable read isolation level (BEGIN; SELECT * FROM transactions LIMIT 1;) and sleeps.

        A background load generator doing high-volume, rapid UPDATE and DELETE operations on completely different tables.

    Goal: The idle transaction blocks the InnoDB purge coordinator. The History List Length (HLL) must skyrocket. The DBA must monitor HLL via Percona's specific INFORMATION_SCHEMA.INNODB_METRICS (enabling innodb_metrics = 'all') to catch the memory/disk inflation before the disk writes fail.

Scenario 3: Percona Thread Pool Stall vs. AHI Latch Mutex

    Setup: Stand up Percona Server 5.7. Configure my.cnf to enable Percona's advanced Thread Pool feature (thread_handling = 'pool-of-threads'). Set thread_pool_size = 4 (deliberately undersized) and enable the Adaptive Hash Index (innodb_adaptive_hash_index = 1).

    Attack: Fire 2,000 concurrent point-select connections via sysbench hitting a highly concentrated, small row range that fits perfectly in memory.

    Goal: Create severe contention on both the AHI RW-latches and thread pool queues. The DBA must query INFORMATION_SCHEMA.THREAD_POOL_STATUS and THREAD_POOL_WAITS alongside SHOW ENGINE INNODB STATUS to diagnose whether the bottleneck is CPU-bound thread scheduling or internal memory structure latching, learning when to adjust thread_pool_oversubscribe or turn off AHI.

Scenario 4: Multi-Threaded Replica (MTS) Dependency Starvation

    Setup: Use podman-compose to stand up a Percona Primary/Replica topology. Configure the Replica for parallel replication: replica_parallel_workers = 16, binlog_transaction_dependency_tracking = WRITESET.

    Attack: On the Primary, run a single massive data-purge query (DELETE FROM logs WHERE created_at < NOW() - INTERVAL 30 DAY;) affecting millions of rows, immediately followed by thousands of tiny, rapid web-traffic INSERT operations.

    Goal: The replica must lag heavily. The DBA must use pt-heartbeat to observe real-time lag and inspect replication worker statuses to discover that 15 workers are starving because the massive single-transaction DELETE forms a logical dependency barrier that stops parallel execution.

Scenario 5: The OOM Killer Connection Spike

    Setup: Stand up Percona Server 8.0 inside a Podman container constrained to a hard memory limit (--memory=2g). In my.cnf, set max_connections = 4000, innodb_buffer_pool_size = 1.5G, and aggressive per-thread buffers (sort_buffer_size = 8M, join_buffer_size = 8M).

    Attack: Execute a script that instantaneously opens 2,500 connections, forcing each connection to execute a complex unindexed query requiring heavy sorting and memory temporary tables.

    Goal: The runaway per-thread memory allocation must trip the Linux host kernel OOM killer, dropping the container. The DBA must review system logs (dmesg), audit why the calculated maximum possible memory footprint (innodb_buffer_pool_size + (max_connections * thread_buffers)) exceeded physical containment, and remediate using connection pooling patterns.

The CLI Harness (harness.sh)
Write a robust bash script at the root of the repository that acts as the entrypoint for the training system. It must support the following commands:

    ./harness.sh start <scenario_number>: Uses podman to build and start the specific scenario container infrastructure in the background. Loops until Percona responds to a ping.

    ./harness.sh attack <scenario_number>: Triggers the specific load generation or workload attack script against the designated container environment.

    ./harness.sh connect <scenario_number>: Drops the user into an active mysql root shell within the targeted container.

    ./harness.sh solve <scenario_number>: Prints a detailed, highly technical post-mortem breakdown explaining the Percona engine behavior, the relevant INFORMATION_SCHEMA or Percona Toolkit commands used to expose it, and the precise tuning parameters required to fix the root cause.

    ./harness.sh stop <scenario_number>: Tears down the running infrastructure and purges volatile container volumes.

Output Generation Rules:

    Provide the complete shell code for harness.sh first.

    Provide the podman-compose.yml/Dockerfile configurations along with the customized my.cnf profiles for every scenario.

    Provide the full attack and load generation logic.

    Do not omit code blocks, configuration files, or parameters for brevity. Output fully production-ready, functional code with explicit error handling (set -e).
