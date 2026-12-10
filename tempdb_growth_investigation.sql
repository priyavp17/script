/*=====================================================================
  tempdb_growth_investigation.sql
  Purpose : Root-cause investigation for sudden tempdb growth / low disk
            space (Error 1105 on tempdb PRIMARY filegroup).
  Target  : SQL Server 2019+ (works on 2017 for most sections)
  Usage   : 1) Set @WindowStart / @WindowEnd below (server local time).
            2) Run in SSMS. Each section returns its own result set.
  Needs   : sysadmin, or VIEW SERVER STATE + ALTER TRACE + msdb read
            access + read access to the ReportServer database.
  Safety  : Read-only. Nothing in sections 1-11 changes the server.
            Section 12 (Extended Events) is commented out; review first.
=====================================================================*/
SET NOCOUNT ON;

DECLARE @WindowStart datetime = '2026-12-10 09:00';   -- <-- EDIT
DECLARE @WindowEnd   datetime = '2026-12-10 12:00';   -- <-- EDIT


/*---------------------------------------------------------------------
  1. Free space on the volume(s) holding tempdb files  (URGENT, run first)
---------------------------------------------------------------------*/
SELECT DISTINCT
       vs.volume_mount_point,
       vs.logical_volume_name,
       total_gb     = CAST(vs.total_bytes     / 1073741824.0 AS decimal(10,2)),
       available_gb = CAST(vs.available_bytes / 1073741824.0 AS decimal(10,2)),
       pct_free     = CAST(100.0 * vs.available_bytes / vs.total_bytes AS decimal(5,2))
FROM   sys.master_files AS mf
CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) AS vs
WHERE  mf.database_id = 2;


/*---------------------------------------------------------------------
  2. tempdb file layout: current size, growth setting, max size
     (equal sizes + equal growth expected; unlimited max on system
      drive is a risk)
---------------------------------------------------------------------*/
SELECT name,
       file_id,
       type_desc,
       physical_name,
       current_size_mb = CAST(size AS bigint) * 8 / 1024,
       growth_setting  = CASE WHEN is_percent_growth = 1
                              THEN CAST(growth AS varchar(10)) + ' %'
                              ELSE CAST(CAST(growth AS bigint) * 8 / 1024 AS varchar(20)) + ' MB' END,
       max_size_mb     = CASE WHEN max_size = -1 THEN NULL
                              ELSE CAST(max_size AS bigint) * 8 / 1024 END,   -- NULL = unlimited
       max_size_note   = CASE WHEN max_size = -1 THEN 'UNLIMITED' ELSE 'Capped' END
FROM   tempdb.sys.database_files
ORDER  BY type_desc, file_id;


/*---------------------------------------------------------------------
  3. What is inside tempdb right now?
     internal_mb      -> sorts, hash joins, spools, spills
     user_object_mb   -> #temp tables, table variables
     version_store_mb -> RCSI / snapshot isolation, long transactions
---------------------------------------------------------------------*/
SELECT total_mb         = SUM(total_page_count) * 8 / 1024,
       user_object_mb   = SUM(user_object_reserved_page_count) * 8 / 1024,
       internal_mb      = SUM(internal_object_reserved_page_count) * 8 / 1024,
       version_store_mb = SUM(version_store_reserved_page_count) * 8 / 1024,
       free_mb          = SUM(unallocated_extent_page_count) * 8 / 1024
FROM   tempdb.sys.dm_db_file_space_usage;


/*---------------------------------------------------------------------
  4. Sessions currently consuming tempdb (session + running tasks)
     Follow up on a big one with:  DBCC INPUTBUF(<session_id>);
---------------------------------------------------------------------*/
;WITH ss AS (
    SELECT session_id,
           user_pages     = CAST(SUM(user_objects_alloc_page_count     - user_objects_dealloc_page_count)     AS bigint),
           internal_pages = CAST(SUM(internal_objects_alloc_page_count - internal_objects_dealloc_page_count) AS bigint)
    FROM   sys.dm_db_session_space_usage
    GROUP  BY session_id
), tt AS (
    SELECT session_id,
           user_pages     = CAST(SUM(user_objects_alloc_page_count     - user_objects_dealloc_page_count)     AS bigint),
           internal_pages = CAST(SUM(internal_objects_alloc_page_count - internal_objects_dealloc_page_count) AS bigint)
    FROM   sys.dm_db_task_space_usage
    GROUP  BY session_id
)
SELECT TOP (25)
       s.session_id,
       s.login_name,
       s.host_name,
       s.program_name,
       s.status,
       user_mb     = (ISNULL(ss.user_pages, 0)     + ISNULL(tt.user_pages, 0))     * 8 / 1024,
       internal_mb = (ISNULL(ss.internal_pages, 0) + ISNULL(tt.internal_pages, 0)) * 8 / 1024,
       r.start_time,
       r.wait_type,
       running_sql = SUBSTRING(t.text, (r.statement_start_offset / 2) + 1,
                     ((CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(t.text)
                        ELSE r.statement_end_offset END - r.statement_start_offset) / 2) + 1)
FROM   sys.dm_exec_sessions AS s
LEFT   JOIN ss ON ss.session_id = s.session_id
LEFT   JOIN tt ON tt.session_id = s.session_id
LEFT   JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE  s.is_user_process = 1
ORDER  BY (ISNULL(ss.internal_pages, 0) + ISNULL(tt.internal_pages, 0)
         + ISNULL(ss.user_pages, 0)     + ISNULL(tt.user_pages, 0)) DESC;


/*---------------------------------------------------------------------
  5. Version store / long-running open transactions
---------------------------------------------------------------------*/
-- 5a. Oldest open transactions
SELECT TOP (20)
       st.session_id,
       s.login_name,
       s.host_name,
       s.program_name,
       s.status,
       at.transaction_id,
       at.transaction_begin_time,
       open_minutes = DATEDIFF(MINUTE, at.transaction_begin_time, GETDATE())
FROM   sys.dm_tran_active_transactions        AS at
JOIN   sys.dm_tran_session_transactions       AS st ON st.transaction_id = at.transaction_id
JOIN   sys.dm_exec_sessions                   AS s  ON s.session_id      = st.session_id
ORDER  BY at.transaction_begin_time;

-- 5b. Active snapshot transactions (these hold version store rows)
SELECT session_id, transaction_id, elapsed_time_seconds, is_snapshot
FROM   sys.dm_tran_active_snapshot_database_transactions
ORDER  BY elapsed_time_seconds DESC;

-- 5c. Version store size per database (SQL 2017+)
SELECT database_name = DB_NAME(database_id),
       reserved_mb   = reserved_space_kb / 1024
FROM   tempdb.sys.dm_tran_version_store_space_usage
ORDER  BY reserved_space_kb DESC;

-- 5d. Which databases use snapshot isolation / RCSI
SELECT name,
       snapshot_isolation_state_desc,
       is_read_committed_snapshot_on
FROM   sys.databases
WHERE  snapshot_isolation_state <> 0 OR is_read_committed_snapshot_on = 1;


/*---------------------------------------------------------------------
  6. WHEN did tempdb grow, and who caused it? (Default trace)
     Event 92 = Data File Auto Grow, 93 = Log File Auto Grow.
     Note: default trace rolls over (5 x 20 MB); old events may be gone.
---------------------------------------------------------------------*/
DECLARE @TracePath nvarchar(260) =
    (SELECT LEFT(path, LEN(path) - CHARINDEX('\', REVERSE(path)) + 1) + N'log.trc'
     FROM   sys.traces WHERE is_default = 1);

SELECT t.StartTime,
       event_name   = CASE t.EventClass WHEN 92 THEN 'Data file auto grow'
                                        WHEN 93 THEN 'Log file auto grow' END,
       t.DatabaseName,
       t.FileName,
       growth_mb    = CAST(t.IntegerData * 8 / 1024.0 AS decimal(12,1)),
       duration_ms  = t.Duration / 1000,
       t.SPID,
       t.LoginName,
       t.HostName,
       t.ApplicationName
FROM   sys.fn_trace_gettable(@TracePath, DEFAULT) AS t
WHERE  t.EventClass IN (92, 93)
  AND  t.DatabaseName = N'tempdb'
  AND  t.StartTime BETWEEN @WindowStart AND @WindowEnd
ORDER  BY t.StartTime;


/*---------------------------------------------------------------------
  7. SQL Agent jobs that overlapped the window
     (index rebuilds, stats updates, ETL, backups, report jobs)
---------------------------------------------------------------------*/
;WITH h AS (
    SELECT j.name AS job_name,
           jh.step_id,
           jh.step_name,
           jh.run_status,
           StartTime = msdb.dbo.agent_datetime(jh.run_date, jh.run_time),
           dur_sec   = (jh.run_duration / 10000) * 3600
                     + ((jh.run_duration / 100) % 100) * 60
                     + (jh.run_duration % 100)
    FROM   msdb.dbo.sysjobhistory AS jh
    JOIN   msdb.dbo.sysjobs       AS j ON j.job_id = jh.job_id
)
SELECT job_name,
       step_id,
       step_name,
       status  = CASE run_status WHEN 0 THEN 'Failed' WHEN 1 THEN 'Succeeded'
                                 WHEN 2 THEN 'Retry'  WHEN 3 THEN 'Canceled'
                                 WHEN 4 THEN 'In progress' END,
       StartTime,
       EndTime = DATEADD(SECOND, dur_sec, StartTime),
       dur_sec
FROM   h
WHERE  StartTime <= @WindowEnd
  AND  DATEADD(SECOND, dur_sec, StartTime) >= @WindowStart
ORDER  BY StartTime;


/*---------------------------------------------------------------------
  8. SSRS executions in the window (large RowCount / ByteCount / long
     TimeProcessing are the suspects). Skipped if ReportServer is absent.
---------------------------------------------------------------------*/
IF DB_ID(N'ReportServer') IS NOT NULL
BEGIN
    EXEC sys.sp_executesql
        N'SELECT TOP (100)
                 TimeStart, TimeEnd, ItemPath, UserName, RequestType, [Format], Status,
                 [RowCount], ByteCount,
                 TimeDataRetrieval_ms = TimeDataRetrieval,
                 TimeProcessing_ms    = TimeProcessing,
                 TimeRendering_ms     = TimeRendering
          FROM   ReportServer.dbo.ExecutionLog3
          WHERE  TimeStart BETWEEN @s AND @e
          ORDER  BY ByteCount DESC, [RowCount] DESC;',
        N'@s datetime, @e datetime', @s = @WindowStart, @e = @WindowEnd;
END
ELSE
    SELECT 'ReportServer database not found on this instance' AS info;


/*---------------------------------------------------------------------
  9. Cached statements that SPILLED to tempdb (works without Query Store)
     Spills are in 8 KB pages. Plan cache can be evicted, so a missing
     statement does not prove it did not run.
---------------------------------------------------------------------*/
SELECT TOP (25)
       qs.last_execution_time,
       qs.execution_count,
       max_spill_mb  = qs.max_spills * 8 / 1024,
       last_spill_mb = qs.last_spills * 8 / 1024,
       total_spill_mb= qs.total_spills * 8 / 1024,
       max_grant_mb  = qs.max_grant_kb / 1024,
       last_elapsed_ms = qs.last_elapsed_time / 1000,
       database_name = DB_NAME(st.dbid),
       statement_text = SUBSTRING(st.text, (qs.statement_start_offset / 2) + 1,
                        ((CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                           ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2) + 1)
FROM   sys.dm_exec_query_stats AS qs
CROSS  APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
WHERE  qs.total_spills > 0
  AND  qs.last_execution_time >= @WindowStart
ORDER  BY qs.max_spills DESC;


/*---------------------------------------------------------------------
  10. SQL Server error log: Error 1105 and tempdb messages in the window
---------------------------------------------------------------------*/
EXEC sys.sp_readerrorlog 0, 1, N'1105', NULL, @WindowStart, @WindowEnd, N'asc';
EXEC sys.sp_readerrorlog 0, 1, N'tempdb', NULL, @WindowStart, @WindowEnd, N'asc';


/*---------------------------------------------------------------------
  11. Currently running requests with the largest memory grants
      (big grants + low estimates are a common cause of spills)
---------------------------------------------------------------------*/
SELECT TOP (15)
       mg.session_id,
       s.login_name,
       s.host_name,
       s.program_name,
       requested_mb = mg.requested_memory_kb / 1024,
       granted_mb   = mg.granted_memory_kb   / 1024,
       used_mb      = mg.used_memory_kb      / 1024,
       mg.wait_time_ms,
       sql_text     = t.text
FROM   sys.dm_exec_query_memory_grants AS mg
JOIN   sys.dm_exec_sessions            AS s ON s.session_id = mg.session_id
OUTER  APPLY sys.dm_exec_sql_text(mg.sql_handle) AS t
ORDER  BY mg.granted_memory_kb DESC;


/*=====================================================================
  12. OPTIONAL (run once, review first): Extended Events session to
      capture the exact statement the NEXT time tempdb grows or spills.
      Uses ring_buffer so nothing is written to the C: drive.
      Remove the comment markers to deploy.
=====================================================================*/
/*
CREATE EVENT SESSION [tempdb_growth_watch] ON SERVER
ADD EVENT sqlserver.database_file_size_change
(
    ACTION (sqlserver.session_id, sqlserver.client_app_name, sqlserver.client_hostname,
            sqlserver.username, sqlserver.sql_text)
    WHERE ([database_id] = (2))
),
ADD EVENT sqlserver.sort_warning
(
    ACTION (sqlserver.session_id, sqlserver.client_app_name, sqlserver.client_hostname,
            sqlserver.username, sqlserver.database_name, sqlserver.sql_text)
),
ADD EVENT sqlserver.hash_warning
(
    ACTION (sqlserver.session_id, sqlserver.client_app_name, sqlserver.client_hostname,
            sqlserver.username, sqlserver.database_name, sqlserver.sql_text)
)
ADD TARGET package0.ring_buffer (SET max_memory = 4096)
WITH (MAX_DISPATCH_LATENCY = 5 SECONDS, STARTUP_STATE = ON);

ALTER EVENT SESSION [tempdb_growth_watch] ON SERVER STATE = START;

-- Read captured events later:
SELECT CAST(t.target_data AS xml) AS captured_events
FROM   sys.dm_xe_session_targets AS t
JOIN   sys.dm_xe_sessions        AS s ON s.address = t.event_session_address
WHERE  s.name = N'tempdb_growth_watch' AND t.target_name = N'ring_buffer';

-- Stop / remove when done:
-- ALTER EVENT SESSION [tempdb_growth_watch] ON SERVER STATE = STOP;
-- DROP EVENT SESSION  [tempdb_growth_watch] ON SERVER;
*/

powershell -NoProfile -ExecutionPolicy Bypass -File C:\Temp\Collect-MARSPROD-Evidence.ps1 -SqlServer localhost
