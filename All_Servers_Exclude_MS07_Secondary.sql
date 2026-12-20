/* =====================================================================
   Exclude MS-07 CHECKDB overdue on SECONDARY servers  -  per server
   Prepared 20 Dec 2026, to be run after Naresh's review. NOT RUN YET.

   Why: CHECKDB runs on the primary replica only. A secondary server
   should not raise MS-07 for its own copies.

   How it works: inserts one row into DBAMON.Exclusions for MS-07 with
   ObjectPattern '%' (matches every database name on this server). The
   check keeps running and keeps its history; it just never mails for
   this server. Undo: see the last line of this header.

   Safety switch: @IsSecondary is 0 by default, so the script does
   nothing until you set it to 1 for a server you have confirmed is a
   secondary. It prints the role it detects so you can check.

   Safe to run more than once (adds the row only if it is missing).
   Undo:
     DELETE DBADB.DBAMON.Exclusions
     WHERE AlertID = 'MS-07' AND ObjectPattern = N'%'
       AND Comment LIKE N'Secondary 20 Dec: %';
   ===================================================================== */
SET NOCOUNT ON;
GO
USE DBADB;
GO

DECLARE @IsSecondary bit = 0;   -- set to 1 on confirmed secondary servers only

DECLARE @role nvarchar(100) = DBAMON.fn_ServerRole();
SELECT @@SERVERNAME AS ServerName, @role AS DetectedRole, @IsSecondary AS IsSecondarySwitch;

IF @IsSecondary = 1
BEGIN
    IF NOT EXISTS (SELECT 1 FROM DBAMON.Exclusions
                   WHERE AlertID = 'MS-07' AND ObjectPattern = N'%')
    BEGIN
        INSERT DBAMON.Exclusions (AlertID, ObjectPattern, Comment)
        VALUES ('MS-07', N'%', N'Secondary 20 Dec: CHECKDB overdue not alerted on secondary server (' + @role + N')');
        PRINT CONCAT('MS-07 excluded on ', @@SERVERNAME, ' (role ', @role, ').');
    END
    ELSE
        PRINT CONCAT('MS-07 already excluded on ', @@SERVERNAME, '. Nothing changed.');
END
ELSE
    PRINT CONCAT('IsSecondary is 0 on ', @@SERVERNAME, '. Nothing changed.');

/* System databases: master, model and msdb are covered by the '%' row
   above. This check shows IsExcluded = 1 for each on a secondary, and
   for a user database as well. */
SELECT d.DatabaseName, DBAMON.fn_IsExcluded('MS-07', d.DatabaseName) AS IsExcluded
FROM (VALUES (N'master'), (N'model'), (N'msdb'), (N'SampleUserDB')) d(DatabaseName);

SELECT ExclusionID, AlertID, ObjectPattern, Comment, CreatedAt
FROM DBAMON.Exclusions
WHERE AlertID = 'MS-07';
GO
