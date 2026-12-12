using System.Data;
using Microsoft.Data.SqlClient;

var builder = WebApplication.CreateBuilder(args);

var connectionString = builder.Configuration.GetConnectionString("DefaultConnection")
    ?? "Server=localhost;Database=ClaimsQueueDb;Trusted_Connection=True;TrustServerCertificate=True;";
var lockMinutes = builder.Configuration.GetValue<int?>("QueueSettings:LockMinutes") ?? 15;

builder.Services.AddSingleton(new AdoDbConfig(connectionString, lockMinutes));

var app = builder.Build();
app.UseDefaultFiles();
app.UseStaticFiles();

// Caller identity from X-User-Id header (trusted, no login/session/token)
app.Use(async (context, next) =>
{
    try
    {
        if (context.Request.Path.StartsWithSegments("/api"))
        {
            var username = context.Request.Headers["X-User-Id"].FirstOrDefault()?.Trim();
            if (string.IsNullOrWhiteSpace(username))
            {
                context.Response.StatusCode = StatusCodes.Status400BadRequest;
                await context.Response.WriteAsJsonAsync(new { error = "Missing X-User-Id header." });
                return;
            }

            var cfg = context.RequestServices.GetRequiredService<AdoDbConfig>();
            AppUserDto? user = null;

            await using var conn = new SqlConnection(cfg.ConnectionString);
            await conn.OpenAsync(context.RequestAborted);

            await using var cmd = new SqlCommand(
                "SELECT user_id, username, display_name, role FROM dbo.app_user WHERE username = @username",
                conn);
            cmd.Parameters.Add(new SqlParameter("@username", SqlDbType.VarChar, 50) { Value = username });

            await using var reader = await cmd.ExecuteReaderAsync(context.RequestAborted);
            if (await reader.ReadAsync(context.RequestAborted))
            {
                user = new AppUserDto(
                    reader.GetInt32(0),
                    reader.GetString(1),
                    reader.GetString(2),
                    reader.GetString(3));
            }

            if (user is null)
            {
                context.Response.StatusCode = StatusCodes.Status401Unauthorized;
                await context.Response.WriteAsJsonAsync(new { error = $"Unknown user '{username}'." });
                return;
            }

            context.Items["CurrentUser"] = user;
        }

        await next();
    }
    catch (Exception ex)
    {

       // throw;
    }
});

static AppUserDto CurrentUser(HttpContext ctx) => (AppUserDto)ctx.Items["CurrentUser"]!;

static SqlParameter InParam(string name, SqlDbType type, object? value, int? size = null)
{
    var p = size.HasValue ? new SqlParameter(name, type, size.Value) : new SqlParameter(name, type);
    p.Value = value ?? DBNull.Value;
    return p;
}

// Done
// 1. Supervisor List View API
app.MapGet("/api/queues/{queueCode}/tasks", async (string queueCode, HttpContext ctx, AdoDbConfig cfg, CancellationToken ct) =>
{
    var user = CurrentUser(ctx);
    if (!string.Equals(user.Role, "Supervisor", StringComparison.OrdinalIgnoreCase))
        // return Results.Forbid();
        Results.StatusCode(StatusCodes.Status403Forbidden);

    const string sql = """
        SELECT TOP (500)
            t.task_id,
            c.claim_number,
            q.queue_name,
            t.priority,
            t.due_date,
            au_to.username AS assigned_to,
            au_by.username AS assigned_by,
            au_lk.username AS locked_by,
            t.locked_on,
            t.lock_expires_on
        FROM dbo.review_task t
        INNER JOIN dbo.queue q       ON q.queue_id = t.queue_id
        INNER JOIN dbo.claim c       ON c.claim_id = t.claim_id
        LEFT JOIN dbo.app_user au_to ON au_to.user_id = t.assigned_to_user_id
        LEFT JOIN dbo.app_user au_by ON au_by.user_id = t.assigned_by_user_id
        LEFT JOIN dbo.app_user au_lk ON au_lk.user_id = t.locked_by_user_id
        WHERE q.queue_code = @queueCode AND t.status = 'Open'
        ORDER BY t.priority ASC, t.due_date ASC, c.claim_number ASC;
        """;

    var rows = new List<SupervisorTaskRowDto>();

    await using var conn = new SqlConnection(cfg.ConnectionString);
    await conn.OpenAsync(ct);

    await using var cmd = new SqlCommand(sql, conn);
    cmd.Parameters.Add(InParam("@queueCode", SqlDbType.VarChar, queueCode, 20));

    await using var r = await cmd.ExecuteReaderAsync(ct);
    while (await r.ReadAsync(ct))
    {
        rows.Add(new SupervisorTaskRowDto(
            TaskId: r.GetInt32(0),
            ClaimNumber: r.GetString(1),
            Queue: r.GetString(2),
            Priority: r.GetByte(3),
            DueDate: r.GetDateTime(4),
            AssignedTo: r.IsDBNull(5) ? null : r.GetString(5),
            AssignedBy: r.IsDBNull(6) ? null : r.GetString(6),
            LockedBy: r.IsDBNull(7) ? null : r.GetString(7),
            LockedOn: r.IsDBNull(8) ? null : r.GetDateTime(8),
            LockExpiresOn: r.IsDBNull(9) ? null : r.GetDateTime(9)));
    }

    return Results.Ok(rows);
});

//Done
// 2. Get Next Claim API (Read-only preview, NO lock acquired)
app.MapGet("/api/queues/{queueCode}/next", async (string queueCode, HttpContext ctx, AdoDbConfig cfg, CancellationToken ct) =>
{
    var user = CurrentUser(ctx);

    await using var conn = new SqlConnection(cfg.ConnectionString);
    await conn.OpenAsync(ct);

    await using var cmd = new SqlCommand("dbo.usp_GetNextTask", conn)
    {
        CommandType = CommandType.StoredProcedure
    };
    cmd.Parameters.Add(InParam("@queue_code", SqlDbType.VarChar, queueCode, 20));
    cmd.Parameters.Add(InParam("@user_id", SqlDbType.Int, user.UserId));
    cmd.Parameters.Add(InParam("@now", SqlDbType.DateTime2, DateTime.UtcNow));

    await using var r = await cmd.ExecuteReaderAsync(ct);
    if (!await r.ReadAsync(ct))
        return Results.NotFound(new { message = "No available open tasks." });

    var task = new TaskDto(
        TaskId: r.GetInt32(r.GetOrdinal("task_id")),
        ClaimId: r.GetInt32(r.GetOrdinal("claim_id")),
        ClaimNumber: r.GetString(r.GetOrdinal("claim_number")),
        QueueCode: r.GetString(r.GetOrdinal("queue_code")),
        QueueName: r.GetString(r.GetOrdinal("queue_name")),
        Priority: r.GetByte(r.GetOrdinal("priority")),
        DueDate: r.GetDateTime(r.GetOrdinal("due_date")),
        AssignedToUserId: r.IsDBNull(r.GetOrdinal("assigned_to_user_id")) ? null : r.GetInt32(r.GetOrdinal("assigned_to_user_id")),
        AssignedTo: r.IsDBNull(r.GetOrdinal("assigned_to")) ? null : r.GetString(r.GetOrdinal("assigned_to")),
        AssignedByUserId: r.IsDBNull(r.GetOrdinal("assigned_by_user_id")) ? null : r.GetInt32(r.GetOrdinal("assigned_by_user_id")),
        AssignedBy: r.IsDBNull(r.GetOrdinal("assigned_by")) ? null : r.GetString(r.GetOrdinal("assigned_by")),
        Status: r.GetString(r.GetOrdinal("status")),
        LockedByUserId: r.IsDBNull(r.GetOrdinal("locked_by_user_id")) ? null : r.GetInt32(r.GetOrdinal("locked_by_user_id")),
        LockedBy: r.IsDBNull(r.GetOrdinal("locked_by")) ? null : r.GetString(r.GetOrdinal("locked_by")),
        LockedOn: r.IsDBNull(r.GetOrdinal("locked_on")) ? null : r.GetDateTime(r.GetOrdinal("locked_on")),
        LockExpiresOn: r.IsDBNull(r.GetOrdinal("lock_expires_on")) ? null : r.GetDateTime(r.GetOrdinal("lock_expires_on")),
        FirstReviewedAt: r.IsDBNull(r.GetOrdinal("first_reviewed_at")) ? null : r.GetDateTime(r.GetOrdinal("first_reviewed_at")),
        Note: r.IsDBNull(r.GetOrdinal("note")) ? null : r.GetString(r.GetOrdinal("note")));

    return Results.Ok(task);
});

//Done
// 3. Review Claim API (Atomic lock; 409 Conflict if locked by another active user)
app.MapPost("/api/tasks/{taskId:int}/review", async (int taskId, HttpContext ctx, AdoDbConfig cfg, CancellationToken ct) =>
{
    var user = CurrentUser(ctx);

    await using var conn = new SqlConnection(cfg.ConnectionString);
    await conn.OpenAsync(ct);

    await using var cmd = new SqlCommand("dbo.usp_AcquireTaskLock", conn)
    {
        CommandType = CommandType.StoredProcedure
    };
    cmd.Parameters.Add(InParam("@task_id", SqlDbType.Int, taskId));
    cmd.Parameters.Add(InParam("@user_id", SqlDbType.Int, user.UserId));
    cmd.Parameters.Add(InParam("@lock_minutes", SqlDbType.Int, cfg.LockMinutes));
    cmd.Parameters.Add(InParam("@now", SqlDbType.DateTime2, DateTime.UtcNow));

    LockResultDto? res = null;
    await using var r = await cmd.ExecuteReaderAsync(ct);
    if (await r.ReadAsync(ct))
    {
        res = new LockResultDto(
            ResultStatus: r.GetString(0),
            LockedByUserId: r.IsDBNull(1) ? null : r.GetInt32(1),
            LockExpiresOn: r.IsDBNull(2) ? null : r.GetDateTime(2));
    }

    return res?.ResultStatus switch
    {
        "Acquired" => Results.Ok(res),
        "LockedByOther" => Results.Conflict(new { error = "Task is currently locked by another reviewer.", res.LockedByUserId, res.LockExpiresOn }),
        "Closed" => Results.Conflict(new { error = "Task is already closed." }),
        _ => Results.NotFound()
    };
});

//Done
// 4. Release Claim API
app.MapPost("/api/tasks/{taskId:int}/release", async (int taskId, HttpContext ctx, AdoDbConfig cfg, CancellationToken ct) =>
{
    var user = CurrentUser(ctx);

    await using var conn = new SqlConnection(cfg.ConnectionString);
    await conn.OpenAsync(ct);

    await using var cmd = new SqlCommand("dbo.usp_ReleaseTaskLock", conn)
    {
        CommandType = CommandType.StoredProcedure
    };
    cmd.Parameters.Add(InParam("@task_id", SqlDbType.Int, taskId));
    cmd.Parameters.Add(InParam("@user_id", SqlDbType.Int, user.UserId));
    cmd.Parameters.Add(InParam("@now", SqlDbType.DateTime2, DateTime.UtcNow));

    string? status = null;
    await using var r = await cmd.ExecuteReaderAsync(ct);
    if (await r.ReadAsync(ct))
        status = r.GetString(0);

    return status switch
    {
        "Released" => Results.Ok(new StatusResultDto(status)),
        "LockedByOther" => Results.Conflict(new { error = "Cannot release a live lock owned by another user." }),
        _ => Results.NotFound()
    };
});

//Done
// 5. Forward Claim API
app.MapPost("/api/tasks/{taskId:int}/forward", async (int taskId, ForwardRequest req, HttpContext ctx, AdoDbConfig cfg, CancellationToken ct) =>
{
    var actor = CurrentUser(ctx);

    await using var conn = new SqlConnection(cfg.ConnectionString);
    await conn.OpenAsync(ct);

    int? targetId = null;
    await using (var lookupCmd = new SqlCommand("SELECT user_id FROM dbo.app_user WHERE username = @username", conn))
    {
        lookupCmd.Parameters.Add(InParam("@username", SqlDbType.VarChar, req.TargetUsername, 50));
        var scalar = await lookupCmd.ExecuteScalarAsync(ct);
        if (scalar is not null && scalar != DBNull.Value)
            targetId = Convert.ToInt32(scalar);
    }

    if (targetId is null)
        return Results.BadRequest(new { error = $"Unknown target user '{req.TargetUsername}'." });

    await using var cmd = new SqlCommand("dbo.usp_ForwardTask", conn)
    {
        CommandType = CommandType.StoredProcedure
    };
    cmd.Parameters.Add(InParam("@task_id", SqlDbType.Int, taskId));
    cmd.Parameters.Add(InParam("@actor_user_id", SqlDbType.Int, actor.UserId));
    cmd.Parameters.Add(InParam("@target_user_id", SqlDbType.Int, targetId.Value));
    cmd.Parameters.Add(InParam("@note", SqlDbType.NVarChar, req.Note, 500));
    cmd.Parameters.Add(InParam("@now", SqlDbType.DateTime2, DateTime.UtcNow));

    string? status = null;
    await using var r = await cmd.ExecuteReaderAsync(ct);
    if (await r.ReadAsync(ct))
        status = r.GetString(0);

    return status switch
    {
        "Forwarded" => Results.Ok(new StatusResultDto(status)),
        "Closed" => Results.Conflict(new { error = "Task is already closed." }),
        _ => Results.NotFound()
    };
});

//Done
// 6. Complete Review API
app.MapPost("/api/tasks/{taskId:int}/complete", async (int taskId, CompleteRequest req, HttpContext ctx, AdoDbConfig cfg, CancellationToken ct) =>
{
    var user = CurrentUser(ctx);

    await using var conn = new SqlConnection(cfg.ConnectionString);
    await conn.OpenAsync(ct);

    await using var cmd = new SqlCommand("dbo.usp_CompleteTask", conn)
    {
        CommandType = CommandType.StoredProcedure
    };
    cmd.Parameters.Add(InParam("@task_id", SqlDbType.Int, taskId));
    cmd.Parameters.Add(InParam("@user_id", SqlDbType.Int, user.UserId));
    cmd.Parameters.Add(InParam("@outcome", SqlDbType.VarChar, req.Outcome, 30));
    cmd.Parameters.Add(InParam("@note", SqlDbType.NVarChar, req.Note, 500));
    cmd.Parameters.Add(InParam("@now", SqlDbType.DateTime2, DateTime.UtcNow));

    string? status = null;
    await using var r = await cmd.ExecuteReaderAsync(ct);
    if (await r.ReadAsync(ct))
        status = r.GetString(0);

    return status switch
    {
        "Completed" => Results.Ok(new StatusResultDto(status)),
        "LockedByOther" => Results.Conflict(new { error = "Task is locked by another reviewer." }),
        "Closed" => Results.Conflict(new { error = "Task is already closed." }),
        _ => Results.NotFound()
    };
});

app.Run();

public partial class Program { }

record AdoDbConfig(string ConnectionString, int LockMinutes);
record AppUserDto(int UserId, string Username, string DisplayName, string Role);
record SupervisorTaskRowDto(
    int TaskId, string ClaimNumber, string Queue, byte Priority, DateTime DueDate,
    string? AssignedTo, string? AssignedBy, string? LockedBy, DateTime? LockedOn, DateTime? LockExpiresOn);
record TaskDto(
    int TaskId, int ClaimId, string ClaimNumber, string QueueCode, string QueueName, byte Priority, DateTime DueDate,
    int? AssignedToUserId, string? AssignedTo, int? AssignedByUserId, string? AssignedBy, string Status,
    int? LockedByUserId, string? LockedBy, DateTime? LockedOn, DateTime? LockExpiresOn, DateTime? FirstReviewedAt, string? Note);
record LockResultDto(string ResultStatus, int? LockedByUserId, DateTime? LockExpiresOn);
record StatusResultDto(string ResultStatus);
record ForwardRequest(string TargetUsername, string? Note);
record CompleteRequest(string Outcome, string? Note);
