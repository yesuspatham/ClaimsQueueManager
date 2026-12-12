/* ============================================================================
   metrics.sql — Claims Queue Manager Reporting & Analytics Queries
   Day boundary convention: UTC calendar day (CAST(ts AT TIME ZONE 'UTC' AS DATE))
   ============================================================================ */

-- REQUIRED 1: Tasks completed per user per day
SELECT
    CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE) AS completion_date_utc,
    u.username,
    u.display_name,
    COUNT(*) AS tasks_completed
FROM dbo.review_task t
INNER JOIN dbo.app_user u ON u.user_id = t.closed_by_user_id
WHERE t.status = 'Closed'
  AND t.closed_at IS NOT NULL
  AND t.closed_by_user_id IS NOT NULL
GROUP BY
    CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE),
    u.username,
    u.display_name
ORDER BY
    completion_date_utc DESC,
    tasks_completed DESC,
    u.username ASC;

-- REQUIRED 2: SLA compliance: percentage of tasks completed before due date
SELECT
    COUNT(*) AS total_closed_tasks,
    SUM(CASE WHEN t.closed_at <= t.due_date THEN 1 ELSE 0 END) AS completed_on_time,
    CAST(
        100.0 * SUM(CASE WHEN t.closed_at <= t.due_date THEN 1 ELSE 0 END)
        / NULLIF(COUNT(*), 0)
        AS DECIMAL(5,2)
    ) AS sla_compliance_pct
FROM dbo.review_task t
WHERE t.status = 'Closed'
  AND t.closed_at IS NOT NULL;

-- REQUIRED 3: Time from queue entry to first review (median & 90th percentile)
WITH FirstReviewDurations AS (
    SELECT
        DATEDIFF(second, t.created_at, t.first_reviewed_at) AS seconds_to_first_review
    FROM dbo.review_task t
    WHERE t.first_reviewed_at IS NOT NULL
)
SELECT DISTINCT
    PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY seconds_to_first_review) OVER () AS median_seconds,
    PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY seconds_to_first_review) OVER () AS p90_seconds
FROM FirstReviewDurations;

-- [1] Tasks completed in the last hour by queue
SELECT
    q.queue_code,
    q.queue_name,
    COUNT(t.task_id) AS completed_last_hour
FROM dbo.queue q
LEFT JOIN dbo.review_task t
    ON t.queue_id = q.queue_id
   AND t.status = 'Closed'
   AND t.closed_at >= DATEADD(hour, -1, SYSUTCDATETIME())
   AND t.closed_at <= SYSUTCDATETIME()
GROUP BY q.queue_code, q.queue_name
ORDER BY q.queue_code;

-- [2] User ranking by completions per day
SELECT
    CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE) AS completion_date_utc,
    u.username,
    COUNT(*) AS completions,
    DENSE_RANK() OVER (
        PARTITION BY CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE)
        ORDER BY COUNT(*) DESC
    ) AS daily_rank
FROM dbo.review_task t
INNER JOIN dbo.app_user u ON u.user_id = t.closed_by_user_id
WHERE t.status = 'Closed'
  AND t.closed_at IS NOT NULL
  AND t.closed_by_user_id IS NOT NULL
GROUP BY CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE), u.username
ORDER BY completion_date_utc DESC, daily_rank ASC;

-- [3] Average review duration per user per day
SELECT
    CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE) AS completion_date_utc,
    u.username,
    AVG(CAST(DATEDIFF(second, t.first_reviewed_at, t.closed_at) AS BIGINT)) AS avg_review_seconds
FROM dbo.review_task t
INNER JOIN dbo.app_user u ON u.user_id = t.closed_by_user_id
WHERE t.status = 'Closed'
  AND t.closed_at IS NOT NULL
  AND t.first_reviewed_at IS NOT NULL
  AND t.closed_by_user_id IS NOT NULL
GROUP BY CAST(t.closed_at AT TIME ZONE 'UTC' AS DATE), u.username
ORDER BY completion_date_utc DESC, u.username;

-- [4 & 5] Arrivals per hour vs. Completions per hour on a rolling 2-hour window
WITH Hours AS (
    SELECT DATEADD(hour, -1, DATEADD(hour, DATEDIFF(hour, 0, SYSUTCDATETIME()), 0)) AS hour_bucket_utc
    UNION ALL
    SELECT DATEADD(hour,  0, DATEADD(hour, DATEDIFF(hour, 0, SYSUTCDATETIME()), 0))
),
Arrivals AS (
    SELECT
        DATEADD(hour, DATEDIFF(hour, 0, created_at), 0) AS hour_bucket_utc,
        COUNT(*) AS arrivals_count
    FROM dbo.review_task
    WHERE created_at >= DATEADD(hour, -2, SYSUTCDATETIME())
    GROUP BY DATEADD(hour, DATEDIFF(hour, 0, created_at), 0)
),
Completions AS (
    SELECT
        DATEADD(hour, DATEDIFF(hour, 0, closed_at), 0) AS hour_bucket_utc,
        COUNT(*) AS completions_count
    FROM dbo.review_task
    WHERE status = 'Closed'
      AND closed_at >= DATEADD(hour, -2, SYSUTCDATETIME())
    GROUP BY DATEADD(hour, DATEDIFF(hour, 0, closed_at), 0)
)
SELECT
    h.hour_bucket_utc,
    COALESCE(a.arrivals_count, 0) AS arrivals_per_hour,
    COALESCE(c.completions_count, 0) AS completions_per_hour
FROM Hours h
LEFT JOIN Arrivals a ON a.hour_bucket_utc = h.hour_bucket_utc
LEFT JOIN Completions c ON c.hour_bucket_utc = h.hour_bucket_utc
ORDER BY h.hour_bucket_utc;

-- [6] Top five reviewers
SELECT TOP (5)
    u.username,
    u.display_name,
    COUNT(*) AS total_completions
FROM dbo.review_task t
INNER JOIN dbo.app_user u ON u.user_id = t.closed_by_user_id
WHERE t.status = 'Closed'
  AND t.closed_by_user_id IS NOT NULL
GROUP BY u.username, u.display_name
ORDER BY total_completions DESC, u.username ASC;

-- [7] Open backlog per queue
SELECT
    q.queue_code,
    q.queue_name,
    COUNT(t.task_id) AS open_backlog
FROM dbo.queue q
LEFT JOIN dbo.review_task t
    ON t.queue_id = q.queue_id
   AND t.status = 'Open'
GROUP BY q.queue_code, q.queue_name
ORDER BY q.queue_code;

-- [8] Reviewer idle time (active time / logged-in time)
WITH SessionSeconds AS (
    SELECT
        s.user_id,
        SUM(DATEDIFF(second, s.started_at, COALESCE(s.ended_at, SYSUTCDATETIME()))) AS logged_in_seconds
    FROM dbo.user_session s
    GROUP BY s.user_id
),
ActiveSeconds AS (
    SELECT
        e.actor_user_id AS user_id,
        SUM(DATEDIFF(second, e.occurred_at, SYSUTCDATETIME())) AS active_seconds
    FROM dbo.review_task_event e
    WHERE e.event_type IN ('Locked', 'Completed', 'Pended', 'Released')
      AND e.actor_user_id IS NOT NULL
    GROUP BY e.actor_user_id
)
SELECT
    u.username,
    COALESCE(ss.logged_in_seconds, 0) AS logged_in_seconds,
    COALESCE(ac.active_seconds, 0) AS active_seconds,
    CASE
        WHEN COALESCE(ss.logged_in_seconds, 0) = 0 THEN NULL
        ELSE CAST(
            1.0 - (CAST(COALESCE(ac.active_seconds, 0) AS FLOAT) / NULLIF(ss.logged_in_seconds, 0))
            AS DECIMAL(5,4)
        )
    END AS idle_ratio
FROM dbo.app_user u
INNER JOIN SessionSeconds ss ON ss.user_id = u.user_id
LEFT JOIN ActiveSeconds ac ON ac.user_id = u.user_id
WHERE u.role = 'Reviewer'
ORDER BY u.username;
