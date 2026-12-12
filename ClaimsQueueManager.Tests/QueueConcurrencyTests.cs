using System.Data;
using Microsoft.Data.SqlClient;
using Xunit;

public class QueueConcurrencyTests
{
    private const string ConnStr = "Server=localhost;Database=ClaimsQueueDb;Trusted_Connection=True;TrustServerCertificate=True;";

    [Fact]
    public async Task Selection_Ordering_Respects_Assignment_And_Expired_Locks()
    {
        var now = DateTime.UtcNow;

        async Task<(int TaskId, string ClaimNumber)> GetNextAsync(string queueCode, int userId)
        {
            await using var conn = new SqlConnection(ConnStr);
            await conn.OpenAsync();
            await using var cmd = new SqlCommand("dbo.usp_GetNextTask", conn)
            {
                CommandType = CommandType.StoredProcedure
            };
            cmd.Parameters.Add(new SqlParameter("@queue_code", SqlDbType.VarChar, 20) { Value = queueCode });
            cmd.Parameters.Add(new SqlParameter("@user_id", SqlDbType.Int) { Value = userId });
            cmd.Parameters.Add(new SqlParameter("@now", SqlDbType.DateTime2) { Value = now });

            await using var r = await cmd.ExecuteReaderAsync();
            Assert.True(await r.ReadAsync());
            return (r.GetInt32(r.GetOrdinal("task_id")), r.GetString(r.GetOrdinal("claim_number")));
        }

        // Scenario B: AUTH queue assignment outranks priority
        var ereyesNext = await GetNextAsync("AUTH", 2); // ereyes -> task 10
        var jchenNext  = await GetNextAsync("AUTH", 3); // jchen  -> task 16
        var otherNext  = await GetNextAsync("AUTH", 4); // mkowalski -> task 11 (priority 1 unassigned)

        Assert.Equal(10, ereyesNext.TaskId);
        Assert.Equal(16, jchenNext.TaskId);
        Assert.Equal(11, otherNext.TaskId);

        // Scenario C & D: CASE queue expired lock (task 20) selectable ahead of active lock (task 21)
        var caseNext = await GetNextAsync("CASE", 2);
        Assert.Equal(20, caseNext.TaskId);
    }

    [Fact]
    public async Task Concurrent_Review_Locks_Exactly_One_Reviewer()
    {
        var now = DateTime.UtcNow;

        async Task<string> TryAcquireAsync(int taskId, int userId)
        {
            await using var conn = new SqlConnection(ConnStr);
            await conn.OpenAsync();

            await using var cmd = new SqlCommand("dbo.usp_AcquireTaskLock", conn)
            {
                CommandType = CommandType.StoredProcedure
            };
            cmd.Parameters.Add(new SqlParameter("@task_id", SqlDbType.Int) { Value = taskId });
            cmd.Parameters.Add(new SqlParameter("@user_id", SqlDbType.Int) { Value = userId });
            cmd.Parameters.Add(new SqlParameter("@lock_minutes", SqlDbType.Int) { Value = 15 });
            cmd.Parameters.Add(new SqlParameter("@now", SqlDbType.DateTime2) { Value = now });

            await using var r = await cmd.ExecuteReaderAsync();
            return await r.ReadAsync() ? r.GetString(0) : "None";
        }

        var results = await Task.WhenAll(
            TryAcquireAsync(taskId: 1, userId: 2), // ereyes
            TryAcquireAsync(taskId: 1, userId: 3)  // jchen
        );

        Assert.Equal(1, results.Count(x => x == "Acquired"));
        Assert.Equal(1, results.Count(x => x == "LockedByOther"));
    }
}
