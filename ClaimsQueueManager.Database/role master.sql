USE ClaimsQueueDb;
GO

IF OBJECT_ID(N'dbo.role_master', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.role_master
    (
        role_id            INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_role_master PRIMARY KEY,
        role_name          VARCHAR(50)       NOT NULL CONSTRAINT UQ_role_master_role_name UNIQUE,
        description        VARCHAR(255)      NOT NULL CONSTRAINT DF_role_master_description DEFAULT (''),
        is_active          BIT               NOT NULL CONSTRAINT DF_role_master_is_active DEFAULT (1),
        can_view_supervisor BIT              NOT NULL CONSTRAINT DF_role_master_can_view_supervisor DEFAULT (0),
        can_manage_roles   BIT               NOT NULL CONSTRAINT DF_role_master_can_manage_roles DEFAULT (0),
        can_view_reports   BIT               NOT NULL CONSTRAINT DF_role_master_can_view_reports DEFAULT (0),
        can_export_reports BIT               NOT NULL CONSTRAINT DF_role_master_can_export_reports DEFAULT (0),
        can_forward_tasks  BIT               NOT NULL CONSTRAINT DF_role_master_can_forward_tasks DEFAULT (1),
        updated_at         DATETIME2(3)      NOT NULL CONSTRAINT DF_role_master_updated_at DEFAULT (SYSUTCDATETIME())
    );
END;
GO

MERGE dbo.role_master AS target
USING (VALUES
    ('Reviewer',   'Standard claims adjudicator for queue workbenches',   1, 0, 0, 0, 0, 1),
    ('Supervisor', 'Monitors open queues, reassigns tasks, views reports', 1, 1, 0, 1, 1, 1),
    ('Manager',    'Full operational oversight and role administration',   1, 1, 1, 1, 1, 1),
    ('Admin',      'System administrator with full access',                1, 1, 1, 1, 1, 1)
) AS src (role_name, description, is_active, can_view_supervisor, can_manage_roles, can_view_reports, can_export_reports, can_forward_tasks)
ON target.role_name = src.role_name
WHEN MATCHED THEN
    UPDATE SET
        target.description         = src.description,
        target.is_active           = src.is_active,
        target.can_view_supervisor = src.can_view_supervisor,
        target.can_manage_roles    = src.can_manage_roles,
        target.can_view_reports    = src.can_view_reports,
        target.can_export_reports  = src.can_export_reports,
        target.can_forward_tasks   = src.can_forward_tasks,
        target.updated_at          = SYSUTCDATETIME()
WHEN NOT MATCHED BY TARGET THEN
    INSERT (
        role_name, description, is_active,
        can_view_supervisor, can_manage_roles, can_view_reports, can_export_reports, can_forward_tasks,
        updated_at
    )
    VALUES (
        src.role_name, src.description, src.is_active,
        src.can_view_supervisor, src.can_manage_roles, src.can_view_reports, src.can_export_reports, src.can_forward_tasks,
        SYSUTCDATETIME()
    );
GO