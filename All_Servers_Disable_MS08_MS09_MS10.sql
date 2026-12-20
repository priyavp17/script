/* =====================================================================
   Disable MS-08 Full backup missing, MS-09 Differential backup missing
   and MS-10 Log backup missing  -  all servers, all clients
   Requested by Naresh 20 Dec 2026.

   Why: msdb backup history is per node, so on cluster / AG nodes the
   check reports databases that were backed up on another node. A
   cluster-wide check would need cross-node reads (Agent step or linked
   servers), which is not wanted, so the three alerts are turned off.

   What still covers backups:
     - MS-11 Backup failed (real time, on the node that ran the backup)
     - MS-33 Job failed (backup jobs)
     - MS-23 Log not truncating (log waiting on LOG_BACKUP; on an AG it
       runs on the primary and sees log backups taken on any replica)
     - MS-12 Restore test overdue is NOT changed.

   What it does: sets DBAMON.AlertConfig.Enabled = 0 for MS-08, MS-09,
   MS-10. usp_RunChecks runs only enabled checks, so every other check
   keeps running. No job, procedure, table or other alert is changed.
   If no other enabled check is Daily, the DBAMON - Daily job simply runs
   with nothing to do.

   Safe to run more than once. Run on each server (it switches to DBADB).

   NOTE: the matrix has MS-08/09/10 = N/A for every server since 20 Dec,
   so configs generated after that keep them off. <Server>_Config.sql
   files generated before 20 Dec still turn them ON: if you re-run one of
   those, regenerate it first or run this script again after it.

   Undo:
     UPDATE DBADB.DBAMON.AlertConfig SET Enabled = 1, ModifiedAt = SYSDATETIME()
     WHERE AlertID IN ('MS-08', 'MS-09', 'MS-10');
   ===================================================================== */
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
IF DB_ID(N'DBADB') IS NULL OR OBJECT_ID(N'DBADB.DBAMON.AlertConfig') IS NULL
BEGIN
    RAISERROR('DBADB.DBAMON.AlertConfig not found on %s - nothing to do.', 16, 1, @@SERVERNAME);
    SET NOEXEC ON;
END;
GO
USE DBADB;
GO

SELECT 'Before' AS [When], @@SERVERNAME AS ServerName, AlertID, AlertName, Enabled, CheckEvery, LastRunAt, LastRunStatus
FROM DBAMON.AlertConfig WHERE AlertID IN ('MS-08', 'MS-09', 'MS-10') ORDER BY AlertID;

UPDATE DBAMON.AlertConfig
   SET Enabled = 0, ModifiedAt = SYSDATETIME()
 WHERE AlertID IN ('MS-08', 'MS-09', 'MS-10') AND Enabled = 1;

PRINT CONCAT('MS-08/MS-09/MS-10 disabled on ', @@SERVERNAME, ' (rows changed: ', @@ROWCOUNT, ').');

SELECT 'After' AS [When], @@SERVERNAME AS ServerName, AlertID, AlertName, Enabled, ModifiedAt
FROM DBAMON.AlertConfig WHERE AlertID IN ('MS-08', 'MS-09', 'MS-10') ORDER BY AlertID;
GO
SET NOEXEC OFF;
GO
