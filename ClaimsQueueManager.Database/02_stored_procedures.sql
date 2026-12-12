SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF COL_LENGTH('dbo.review_task', 'first_reviewed_at') IS NULL
BEGIN
    ALTER TABLE dbo.review_task ADD first_reviewed_at DATETIME2(0) NULL;
END
GO

IF OBJECT_ID('dbo.review_task_event', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.review_task_event (
        event_id       BIGINT        NOT NULL IDENTITY(1,1) PRIMARY KEY,
        task_id        INT           NOT NULL REFERENCES dbo.review_task(task_id),
        claim_id       INT           NOT NULL REFERENCES dbo.claim(claim_id),
        queue_id       INT           NOT NULL REFERENCES dbo.queue(queue_id),
        event_type     VARCHAR(30)   NOT NULL,
        actor_user_id  INT           NULL REFERENCES dbo.app_user(user_id),
        target_user_id INT           NULL REFERENCES dbo.app_user(user_id),
        outcome        VARCHAR(30)   NULL,
        note           NVARCHAR(500) NULL,
        occurred_at    DATETIME2(0)  NOT NULL DEFAULT SYSUTCDATETIME()
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'ix_review_task_open_selection' AND object_id = OBJECT_ID('dbo.review_task'))
BEGIN
    CREATE INDEX ix_review_task_open_selection
        ON dbo.review_task (queue_id, priority, due_date, assigned_to_user_id, claim_id)
        INCLUDE (task_id, locked_by_user_id, lock_expires_on, created_at)
        WHERE status = 'Open';
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'ix_review_task_event_occurred' AND object_id = OBJECT_ID('dbo.review_task_event'))
BEGIN
    CREATE INDEX ix_review_task_event_occurred
        ON dbo.review_task_event (occurred_at, event_type, queue_id, actor_user_id)
        INCLUDE (task_id, claim_id, outcome);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_GetNextTask
    @queue_code VARCHAR(20),
    @user_id    INT,
    @now        DATETIME2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET @now = COALESCE(@now, CAST(SYSUTCDATETIME() AS DATETIME2(0)));

    SELECT TOP (1)
        t.task_id,
        t.claim_id,
        c.claim_number,
        q.queue_code,
        q.queue_name,
        t.priority,
        t.due_date,
        t.assigned_to_user_id,
        au_to.username AS assigned_to,
        t.assigned_by_user_id,
        au_by.username AS assigned_by,
        t.status,
        t.locked_by_user_id,
        au_lk.username AS locked_by,
        t.locked_on,
        t.lock_expires_on,
        t.first_reviewed_at,
        t.note
    FROM dbo.review_task t
    INNER JOIN dbo.queue q    ON q.queue_id = t.queue_id
    INNER JOIN dbo.claim c    ON c.claim_id = t.claim_id
    LEFT JOIN dbo.app_user au_to ON au_to.user_id = t.assigned_to_user_id
    LEFT JOIN dbo.app_user au_by ON au_by.user_id = t.assigned_by_user_id
    LEFT JOIN dbo.app_user au_lk ON au_lk.user_id = t.locked_by_user_id
    WHERE q.queue_code = @queue_code
      AND t.status = 'Open'
      AND (
          t.locked_by_user_id IS NULL
          OR t.lock_expires_on IS NULL
          OR t.lock_expires_on <= @now
          OR t.locked_by_user_id = @user_id
      )
    ORDER BY
        CASE WHEN t.assigned_to_user_id = @user_id THEN 0 ELSE 1 END ASC,
        t.priority ASC,
        t.due_date ASC,
        c.claim_number ASC,
        t.task_id ASC;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_AcquireTaskLock
    @task_id      INT,
    @user_id      INT,
    @lock_minutes INT = 15,
    @now          DATETIME2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @now = COALESCE(@now, CAST(SYSUTCDATETIME() AS DATETIME2(0)));
    DECLARE @expires DATETIME2(0) = DATEADD(minute, @lock_minutes, @now);
    DECLARE @was_first_review BIT = 0;
    DECLARE @claim_id INT, @queue_id INT;

    BEGIN TRAN;

    SELECT @claim_id = claim_id, @queue_id = queue_id
    FROM dbo.review_task WITH (UPDLOCK, ROWLOCK)
    WHERE task_id = @task_id;

    IF @claim_id IS NULL
    BEGIN
        ROLLBACK TRAN;
        SELECT 'NotFound' AS result_status, CAST(NULL AS INT) AS locked_by_user_id, CAST(NULL AS DATETIME2(0)) AS lock_expires_on;
        RETURN;
    END

    IF EXISTS (SELECT 1 FROM dbo.review_task WHERE task_id = @task_id AND status <> 'Open')
    BEGIN
        ROLLBACK TRAN;
        SELECT 'Closed' AS result_status, CAST(NULL AS INT) AS locked_by_user_id, CAST(NULL AS DATETIME2(0)) AS lock_expires_on;
        RETURN;
    END

    IF EXISTS (
        SELECT 1 FROM dbo.review_task
        WHERE task_id = @task_id
          AND locked_by_user_id IS NOT NULL
          AND locked_by_user_id <> @user_id
          AND lock_expires_on > @now
    )
    BEGIN
        DECLARE @holder INT, @exp DATETIME2(0);
        SELECT @holder = locked_by_user_id, @exp = lock_expires_on
        FROM dbo.review_task WHERE task_id = @task_id;

        ROLLBACK TRAN;
        SELECT 'LockedByOther' AS result_status, @holder AS locked_by_user_id, @exp AS lock_expires_on;
        RETURN;
    END

    IF (SELECT first_reviewed_at FROM dbo.review_task WHERE task_id = @task_id) IS NULL
        SET @was_first_review = 1;

    UPDATE dbo.review_task
    SET locked_by_user_id = @user_id,
        locked_on         = @now,
        lock_expires_on   = @expires,
        first_reviewed_at = COALESCE(first_reviewed_at, @now)
    WHERE task_id = @task_id;

    IF @was_first_review = 1
    BEGIN
        INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, occurred_at)
        VALUES (@task_id, @claim_id, @queue_id, 'FirstReview', @user_id, @now);
    END

    INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, occurred_at)
    VALUES (@task_id, @claim_id, @queue_id, 'Locked', @user_id, @now);

    COMMIT TRAN;

    SELECT 'Acquired' AS result_status, @user_id AS locked_by_user_id, @expires AS lock_expires_on;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_ReleaseTaskLock
    @task_id INT,
    @user_id INT,
    @now     DATETIME2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @now = COALESCE(@now, CAST(SYSUTCDATETIME() AS DATETIME2(0)));
    DECLARE @claim_id INT, @queue_id INT, @holder INT, @exp DATETIME2(0);

    BEGIN TRAN;

    SELECT @claim_id = claim_id, @queue_id = queue_id, @holder = locked_by_user_id, @exp = lock_expires_on
    FROM dbo.review_task WITH (UPDLOCK, ROWLOCK)
    WHERE task_id = @task_id;

    IF @claim_id IS NULL
    BEGIN
        ROLLBACK TRAN;
        SELECT 'NotFound' AS result_status;
        RETURN;
    END

    IF @holder IS NOT NULL AND @holder <> @user_id AND @exp > @now
    BEGIN
        ROLLBACK TRAN;
        SELECT 'LockedByOther' AS result_status;
        RETURN;
    END

    UPDATE dbo.review_task
    SET locked_by_user_id = NULL,
        locked_on         = NULL,
        lock_expires_on   = NULL
    WHERE task_id = @task_id;

    INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, occurred_at)
    VALUES (@task_id, @claim_id, @queue_id, 'Released', @user_id, @now);

    COMMIT TRAN;

    SELECT 'Released' AS result_status;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_ForwardTask
    @task_id        INT,
    @actor_user_id  INT,
    @target_user_id INT,
    @note           NVARCHAR(500) = NULL,
    @now            DATETIME2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @now = COALESCE(@now, CAST(SYSUTCDATETIME() AS DATETIME2(0)));
    DECLARE @claim_id INT, @queue_id INT, @status VARCHAR(20);

    BEGIN TRAN;

    SELECT @claim_id = claim_id, @queue_id = queue_id, @status = status
    FROM dbo.review_task WITH (UPDLOCK, ROWLOCK)
    WHERE task_id = @task_id;

    IF @claim_id IS NULL
    BEGIN
        ROLLBACK TRAN;
        SELECT 'NotFound' AS result_status;
        RETURN;
    END

    IF @status <> 'Open'
    BEGIN
        ROLLBACK TRAN;
        SELECT 'Closed' AS result_status;
        RETURN;
    END

    UPDATE dbo.review_task
    SET assigned_to_user_id = @target_user_id,
        assigned_by_user_id = @actor_user_id,
        locked_by_user_id   = NULL,
        locked_on           = NULL,
        lock_expires_on     = NULL,
        note                = COALESCE(@note, note)
    WHERE task_id = @task_id;

    INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, target_user_id, note, occurred_at)
    VALUES (@task_id, @claim_id, @queue_id, 'Forwarded', @actor_user_id, @target_user_id, @note, @now);

    COMMIT TRAN;

    SELECT 'Forwarded' AS result_status;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_CompleteTask
    @task_id INT,
    @user_id INT,
    @outcome VARCHAR(30),
    @note    NVARCHAR(500) = NULL,
    @now     DATETIME2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @now = COALESCE(@now, CAST(SYSUTCDATETIME() AS DATETIME2(0)));
    DECLARE @claim_id INT, @queue_id INT, @priority TINYINT, @due_date DATETIME2(0), @status VARCHAR(20), @holder INT, @exp DATETIME2(0);

    IF @outcome NOT IN ('Approve', 'PartialDenial', 'Deny', 'Pend')
    BEGIN
        RAISERROR('Invalid outcome. Allowed values: Approve, PartialDenial, Deny, Pend.', 16, 1);
        RETURN;
    END

    BEGIN TRAN;

    SELECT @claim_id = claim_id,
           @queue_id = queue_id,
           @priority = priority,
           @due_date = due_date,
           @status = status,
           @holder = locked_by_user_id,
           @exp = lock_expires_on
    FROM dbo.review_task WITH (UPDLOCK, ROWLOCK)
    WHERE task_id = @task_id;

    IF @claim_id IS NULL
    BEGIN
        ROLLBACK TRAN;
        SELECT 'NotFound' AS result_status;
        RETURN;
    END

    IF @status <> 'Open'
    BEGIN
        ROLLBACK TRAN;
        SELECT 'Closed' AS result_status;
        RETURN;
    END

    IF @holder IS NOT NULL AND @holder <> @user_id AND @exp > @now
    BEGIN
        ROLLBACK TRAN;
        SELECT 'LockedByOther' AS result_status;
        RETURN;
    END

    UPDATE dbo.review_task
    SET status            = 'Closed',
        outcome           = @outcome,
        closed_at         = @now,
        closed_by_user_id = @user_id,
        locked_by_user_id = NULL,
        locked_on         = NULL,
        lock_expires_on   = NULL,
        note              = COALESCE(@note, note)
    WHERE task_id = @task_id;

    INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, outcome, note, occurred_at)
    VALUES (@task_id, @claim_id, @queue_id, CASE WHEN @outcome = 'Pend' THEN 'Pended' ELSE 'Completed' END, @user_id, @outcome, @note, @now);

    IF @outcome = 'Deny'
    BEGIN
        DECLARE @cascaded TABLE (sib_task_id INT, sib_queue_id INT);

        UPDATE sib
        SET status            = 'Closed',
            outcome           = 'SystemClosed',
            closed_at         = @now,
            closed_by_user_id = NULL,
            locked_by_user_id = NULL,
            locked_on         = NULL,
            lock_expires_on   = NULL,
            note              = COALESCE(sib.note + N' | ', N'') + CONCAT(N'SystemClosed due to Deny on task ', @task_id)
        OUTPUT INSERTED.task_id, INSERTED.queue_id INTO @cascaded(sib_task_id, sib_queue_id)
        FROM dbo.review_task sib WITH (UPDLOCK, ROWLOCK)
        WHERE sib.claim_id = @claim_id
          AND sib.task_id <> @task_id
          AND sib.status = 'Open';

        INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, outcome, note, occurred_at)
        SELECT sib_task_id, @claim_id, sib_queue_id, 'SystemClosed', @user_id, 'SystemClosed',
               CONCAT(N'Cascaded from task ', @task_id), @now
        FROM @cascaded;
    END
    ELSE IF @outcome = 'Pend'
    BEGIN
        DECLARE @pend_queue_id INT = (SELECT queue_id FROM dbo.queue WHERE queue_code = 'PEND');
        DECLARE @new_task_id INT;

        INSERT INTO dbo.review_task (
            claim_id, queue_id, priority, due_date,
            assigned_to_user_id, assigned_by_user_id,
            status, outcome, locked_by_user_id, locked_on, lock_expires_on,
            created_at, closed_at, closed_by_user_id, note
        )
        VALUES (
            @claim_id, @pend_queue_id, @priority, @due_date,
            @user_id, @user_id,
            'Open', NULL, NULL, NULL, NULL,
            @now, NULL, NULL, @note
        );

        SET @new_task_id = SCOPE_IDENTITY();

        INSERT INTO dbo.review_task_event (task_id, claim_id, queue_id, event_type, actor_user_id, note, occurred_at)
        VALUES (@new_task_id, @claim_id, @pend_queue_id, 'Pended', @user_id, @note, @now);
    END

    COMMIT TRAN;

    SELECT 'Completed' AS result_status;
END
GO
