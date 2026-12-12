# Healthcare Claims Queue Manager

## How to Run (Visual Studio 2026)
1. Create an empty SQL Server database named `ClaimsQueueDb` (or update `ConnectionStrings:DefaultConnection` in `ClaimsQueueManager.Api/appsettings.json`).
2. Run `ClaimsQueueManager.Database/01_seed_and_schema.sql`, then run `ClaimsQueueManager.Database/02_stored_procedures.sql`.
3. Open `ClaimsQueueManager.slnx` (or `ClaimsQueueManager.sln`) in Visual Studio 2026 and press **F5** on `ClaimsQueueManager.Api`.
4. The browser opens `http://localhost:5080/index.html` with both the **Queue Page** and **Supervisor List View**.
5. Run `metrics.sql` in SSMS / Visual Studio SQL Object Explorer, and run tests via **Test Explorer** (`ClaimsQueueManager.Tests`).

## Architecture & Assumptions
- Built with ASP.NET Core Minimal APIs + static HTML/fetch UI and pure ADO.NET (`Microsoft.Data.SqlClient`) calling SQL Server stored procedures so lock acquisition (`UPDLOCK, ROWLOCK`), cascade updates, and transaction boundaries stay explicit at ~2M open tasks and ~50 reviewers.
- Authentication/login/sessions/tokens are omitted; `X-User-Id` is trusted directly, and Supervisor role is enforced on the Supervisor List View endpoint.
- Reference tables (`queue`, `claim`, `app_user`, `user_session`) are untouched; historical metrics are not backfilled.

## Design Decisions & Rationale
- **Deny cascade attribution & duration:** Denying a task closes sibling open tasks as `SystemClosed` without crediting sibling completions or sibling review durations to the denier so cross-queue cascades do not inflate completion counts or distort per-queue average review time.
- **Work in progress on lock expiry:** Expiring a lock clears lock ownership/expiration while preserving any saved task `note` so another reviewer can safely pick up the task without losing context.
- **Forward lock release & queue rule:** Forwarding sets `assigned_to_user_id` and `assigned_by_user_id` and clears any active lock so the target reviewer can immediately claim and work the item; forwarding stays within the task's current queue.
- **Pend status, due date & SLA:** Pending closes the current task with outcome `Pend` and creates a new `Open` task in the `PEND` queue preserving the original `due_date` so SLA tracking remains consistent.
- **Get Next on `Pend`:** `Get Next` is supported on `PEND` using the same deterministic priority/due-date/claim-number ordering so pended tasks remain actionable.
- **Day boundaries & time zones:** All timestamps are stored and evaluated in UTC, with daily boundaries grouped on UTC calendar dates (`CAST(ts AT TIME ZONE 'UTC' AS DATE)`).
- **Active time definition (Metric 8):** Active time is measured from task lock acquisition/first review to task release or completion so idle gaps between tasks are captured accurately.

## Deliberately Not Built & Next Steps
- **Not built:** Production authentication/RBAC, SPA front-end/CSS styling, background lock-reaper workers, and cloud deployment manifests.
- **With more time:** Add keyset/cursor pagination on the Supervisor List View for 2M-row paging, expand integration test coverage for all seed scenarios (A–H), and add an automated lock-expiry sweep job.
