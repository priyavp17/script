/* =====================================================================
   MARSPRODDB-MIR : MS-23 Log not truncating  threshold 4 h -> 10 h
   Prepared 20 Dec 2026. NOT RUN YET - run on MARSPRODDB-MIR only.

   What it changes (DBADB on this server only):
     - DBAMON.AlertConfig: MS-23 ThresholdValue 4 -> 10, ThresholdText '> 10 h'
     - DBAMON.Overrides:   MS-23 per-database rows (matrix) 4 -> 10 as well,
                           because fn_Threshold uses an override first.
   Nothing else is changed.

   Caveat: the generated config CredoPay\MARSPRODDB-MIR_Config.sql and the
   DB Alert Matrix still say 4 h. If that config is run again, 4 h comes
   back. The matrix row needs the same change too (not done yet).

   Safe to run more than once. Checks it is on MARSPRODDB-MIR first.
   Undo:
     UPDATE DBADB.DBAMON.AlertConfig SET ThresholdValue = 4, ThresholdText = N'> 4 h', ModifiedAt = SYSDATETIME() WHERE AlertID = 'MS-23';
     UPDATE DBADB.DBAMON.Overrides SET ThresholdValue = 4 WHERE AlertID = 'MS-23' AND Comment LIKE N'Matrix:%';
   ===================================================================== */
SET NOCOUNT ON;
GO
IF @@SERVERNAME <> N'MARSPRODDB-MIR'
BEGIN
    RAISERROR(N'Wrong server: this script is only for MARSPRODDB-MIR. Nothing changed.', 16, 1);
    SET NOEXEC ON;
END;
GO
USE DBADB;
GO

SELECT 'Before' AS [When], AlertID, ThresholdValue, ThresholdUnit, ThresholdText
FROM DBAMON.AlertConfig WHERE AlertID = 'MS-23';
SELECT 'Before' AS [When], AlertID, ObjectName, ThresholdValue, Comment
FROM DBAMON.Overrides WHERE AlertID = 'MS-23';

UPDATE DBAMON.AlertConfig
   SET ThresholdValue = 10, ThresholdText = N'> 10 h', ModifiedAt = SYSDATETIME()
 WHERE AlertID = 'MS-23' AND ThresholdUnit = 'hours';
PRINT CONCAT('AlertConfig MS-23 rows changed: ', @@ROWCOUNT);

UPDATE DBAMON.Overrides
   SET ThresholdValue = 10
 WHERE AlertID = 'MS-23' AND Comment LIKE N'Matrix:%';
PRINT CONCAT('Overrides MS-23 rows changed: ', @@ROWCOUNT);

SELECT 'After' AS [When], AlertID, ThresholdValue, ThresholdUnit, ThresholdText
FROM DBAMON.AlertConfig WHERE AlertID = 'MS-23';
SELECT 'After' AS [When], AlertID, ObjectName, ThresholdValue, Comment
FROM DBAMON.Overrides WHERE AlertID = 'MS-23';
GO
SET NOEXEC OFF;
GO
