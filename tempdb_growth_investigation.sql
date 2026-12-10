#requires -Version 5.1
<#
  MARSPROD mirroring RCA - evidence collector (READ-ONLY, normal user is enough)
  Run on EACH server: MARSPRODDB-01 (principal) and vm-cp-dr-marsdb (mirror).
  Changes nothing. Uses your Windows login (no passwords).
  Output: C:\Temp\MARSPROD_RCA\<SERVER>_<timestamp>.zip  -> send this zip.
#>
param(
    [string]$SqlServer = 'localhost',
    [string]$OutRoot   = 'C:\Temp\MARSPROD_RCA'
)

$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$dir   = Join-Path $OutRoot ('{0}_{1}' -f $env:COMPUTERNAME, $stamp)
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$readme = Join-Path $dir '00_README.txt'

function Write-Note([string]$msg) {
    Add-Content -Path $readme -Value ('{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg)
}

Write-Note "Computer: $env:COMPUTERNAME | SQL: $SqlServer | Run by: $env:USERNAME | PowerShell: $($PSVersionTable.PSVersion)"
Write-Note 'Running as a normal user. Errors in 04_disk_and_storage.txt about access may be expected.'

# Incident windows (server local time, IST). About +/- 1 hour around each event.
$windows = @(
    [pscustomobject]@{ N='01_2026-10-20_suspend'; S='2026-10-20 15:30'; E='2026-10-20 17:30' },
    [pscustomobject]@{ N='02_2026-11-01_io15s';   S='2026-11-01 08:30'; E='2026-11-01 09:30' },
    [pscustomobject]@{ N='03_2026-11-16_suspend'; S='2026-11-16 13:30'; E='2026-11-16 15:30' },
    [pscustomobject]@{ N='04_2026-11-19_suspend'; S='2026-11-19 12:30'; E='2026-11-19 14:30' },
    [pscustomobject]@{ N='05_2026-12-09_suspend'; S='2026-12-09 15:15'; E='2026-12-09 17:15' },
    [pscustomobject]@{ N='06_2026-12-10_suspend'; S='2026-12-10 10:00'; E='2026-12-10 11:30' }
)

# ---------- 1. SQL Server evidence (01_sql_evidence.txt) ----------
$sql = @'
SET NOCOUNT ON;
PRINT '=== 1. Server and start time ===';
SELECT @@SERVERNAME AS server_name, @@VERSION AS version_text,
       (SELECT sqlserver_start_time FROM sys.dm_os_sys_info) AS sql_started, GETDATE() AS sql_now;

PRINT '=== 2. Mirroring state, endpoint, connections ===';
SELECT DB_NAME(m.database_id) AS db, m.mirroring_role_desc, m.mirroring_state_desc,
       m.mirroring_safety_level_desc, m.mirroring_partner_name, m.mirroring_partner_instance,
       m.mirroring_connection_timeout, m.mirroring_redo_queue
FROM sys.database_mirroring m WHERE m.mirroring_guid IS NOT NULL;
SELECT e.name, e.state_desc, e.role_desc, e.connection_auth_desc, t.port
FROM sys.database_mirroring_endpoints e JOIN sys.tcp_endpoints t ON e.endpoint_id = t.endpoint_id;
SELECT * FROM sys.dm_db_mirroring_connections;

PRINT '=== 3. SQL error log search (current log + archives 0-6) ===';
CREATE TABLE #hits (kw NVARCHAR(50) NULL, LogDate DATETIME, ProcessInfo NVARCHAR(100), Text NVARCHAR(MAX));
DECLARE @kws TABLE (kw NVARCHAR(50));
INSERT INTO @kws (kw) VALUES (N'15 seconds'), (N'845'), (N'1453'), (N'suspend'), (N'resum'), (N'mirror');
DECLARE @kw NVARCHAR(50), @i INT;
DECLARE kw_cur CURSOR LOCAL FAST_FORWARD FOR SELECT kw FROM @kws;
OPEN kw_cur;
FETCH NEXT FROM kw_cur INTO @kw;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @i = 0;
    WHILE @i <= 6
    BEGIN
        INSERT INTO #hits (LogDate, ProcessInfo, Text) EXEC master.dbo.xp_readerrorlog @i, 1, @kw;
        UPDATE #hits SET kw = @kw WHERE kw IS NULL;
        SET @i = @i + 1;
    END
    FETCH NEXT FROM kw_cur INTO @kw;
END
CLOSE kw_cur; DEALLOCATE kw_cur;
SELECT kw, LogDate, ProcessInfo, Text FROM #hits ORDER BY LogDate, kw;

PRINT '=== 4. I/O latency since SQL Server started (cumulative) ===';
SELECT DB_NAME(vfs.database_id) AS db, mf.type_desc, mf.physical_name,
       vfs.num_of_reads, vfs.io_stall_read_ms,
       CAST(vfs.io_stall_read_ms * 1.0 / NULLIF(vfs.num_of_reads, 0) AS DECIMAL(12,2)) AS avg_read_ms,
       vfs.num_of_writes, vfs.io_stall_write_ms,
       CAST(vfs.io_stall_write_ms * 1.0 / NULLIF(vfs.num_of_writes, 0) AS DECIMAL(12,2)) AS avg_write_ms
FROM sys.dm_io_virtual_file_stats(NULL, NULL) vfs
JOIN sys.master_files mf ON vfs.database_id = mf.database_id AND vfs.file_id = mf.file_id
ORDER BY avg_write_ms DESC;

PRINT '=== 5. MARSPROD log state ===';
SELECT name, state_desc, recovery_model_desc, log_reuse_wait_desc FROM sys.databases WHERE name = 'MARSPROD';
DBCC SQLPERF (LOGSPACE);

PRINT '=== 6. MARSPROD backups, last 60 days ===';
SELECT bs.database_name, bs.type, bs.backup_start_date, bs.backup_finish_date, bmf.physical_device_name
FROM msdb.dbo.backupset bs
LEFT JOIN msdb.dbo.backupmediafamily bmf ON bmf.media_set_id = bs.media_set_id
WHERE bs.database_name = 'MARSPROD' AND bs.backup_start_date >= DATEADD(DAY, -60, GETDATE())
ORDER BY bs.backup_start_date;

PRINT '=== 7. SQL Agent jobs run in the incident windows ===';
SELECT j.name, h.step_name, h.run_date, h.run_time, h.run_duration, h.run_status, LEFT(h.message, 300) AS message
FROM msdb.dbo.sysjobhistory h JOIN msdb.dbo.sysjobs j ON h.job_id = j.job_id
WHERE (h.run_date = 20261020 AND h.run_time BETWEEN 153000 AND 173000)
   OR (h.run_date = 20261101 AND h.run_time BETWEEN 83000 AND 93000)
   OR (h.run_date = 20261116 AND h.run_time BETWEEN 133000 AND 153000)
   OR (h.run_date = 20261119 AND h.run_time BETWEEN 123000 AND 143000)
   OR (h.run_date = 20261209 AND h.run_time BETWEEN 151500 AND 171500)
   OR (h.run_date = 20261210 AND h.run_time BETWEEN 100000 AND 113000)
ORDER BY h.run_date, h.run_time;

PRINT '=== 8. Default trace: mirroring and ALTER DATABASE events ===';
DECLARE @tp NVARCHAR(260) = (SELECT path FROM sys.traces WHERE is_default = 1);
SELECT StartTime, LoginName, HostName, ApplicationName, EventClass,
       LEFT(CAST(TextData AS NVARCHAR(MAX)), 400) AS TextData
FROM sys.fn_trace_gettable(@tp, DEFAULT)
WHERE CAST(TextData AS NVARCHAR(MAX)) LIKE N'%PARTNER%'
   OR CAST(TextData AS NVARCHAR(MAX)) LIKE N'%MIRROR%'
   OR CAST(TextData AS NVARCHAR(MAX)) LIKE N'%SUSPEND%'
   OR CAST(TextData AS NVARCHAR(MAX)) LIKE N'%RESUME%'
   OR CAST(TextData AS NVARCHAR(MAX)) LIKE N'%ALTER DATABASE%'
ORDER BY StartTime;

PRINT '=== DONE ===';
'@
$sqlFile = Join-Path $dir 'marsprod_evidence.sql'
Set-Content -Path $sqlFile -Value $sql -Encoding UTF8
$sqlOut  = Join-Path $dir '01_sql_evidence.txt'
$sqlcmd  = Get-Command sqlcmd.exe -ErrorAction SilentlyContinue
if (-not $sqlcmd) {
    Write-Note 'sqlcmd.exe NOT FOUND. Open marsprod_evidence.sql in SSMS (Windows auth), Query > Results To > Results to File, run it, and save the output as 01_sql_evidence.txt in this folder.'
} else {
    & sqlcmd.exe -S $SqlServer -E -i $sqlFile -o $sqlOut -s '|' -W -w 400 -y 0 -Y 0
    if ($LASTEXITCODE -ne 0) { Write-Note "sqlcmd exit code $LASTEXITCODE (connection problem?). Check 01_sql_evidence.txt." }
    $msgCount = @(Select-String -Path $sqlOut -Pattern '^Msg \d+' -ErrorAction SilentlyContinue).Count
    Write-Note "SQL evidence written to 01_sql_evidence.txt. SQL error lines inside it: $msgCount (section 3 needs sysadmin for xp_readerrorlog)."
}

# ---------- 2. Windows events in each window (02_windows_events.csv) ----------
$events = New-Object System.Collections.Generic.List[object]
$hvLogs = @()
try { $hvLogs = @((Get-WinEvent -ListLog 'Microsoft-Windows-Hyper-V*' -ErrorAction Stop | Where-Object { $_.IsEnabled -and $_.RecordCount -gt 0 }).LogName) } catch { }
$logsToCheck = @('System', 'Application') + $hvLogs
foreach ($w in $windows) {
    foreach ($ln in $logsToCheck) {
        try {
            $hits = Get-WinEvent -FilterHashtable @{ LogName = $ln; StartTime = [datetime]$w.S; EndTime = [datetime]$w.E } -ErrorAction Stop |
                    Where-Object { $_.LevelDisplayName -in 'Critical', 'Error', 'Warning' }
            foreach ($x in $hits) {
                $events.Add([pscustomobject]@{ Window = $w.N; Log = $ln; TimeCreated = $x.TimeCreated; Id = $x.Id;
                    Provider = $x.ProviderName; Level = $x.LevelDisplayName; Message = (($x.Message -split "`n")[0]) })
            }
        } catch { Write-Note "No events in $ln for $($w.N)" }
    }
}
$events | Export-Csv -Path (Join-Path $dir '02_windows_events.csv') -NoTypeInformation -Encoding UTF8

# ---------- 3. Scheduled tasks that ran in each window (03_scheduled_tasks.csv) ----------
$taskInfo = Get-ScheduledTask -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
$taskRows = foreach ($w in $windows) {
    $taskInfo | Where-Object { $_.LastRunTime -ge [datetime]$w.S -and $_.LastRunTime -le [datetime]$w.E } |
        Select-Object @{ n = 'Window'; e = { $w.N } }, TaskName, TaskPath, LastRunTime, LastTaskResult
}
if ($taskRows) { $taskRows | Export-Csv -Path (Join-Path $dir '03_scheduled_tasks.csv') -NoTypeInformation -Encoding UTF8 }

# ---------- 4. Disk and storage snapshot, no admin needed (04_disk_and_storage.txt) ----------
$diskFile = Join-Path $dir '04_disk_and_storage.txt'
function Add-Section([string]$title, [scriptblock]$code) {
    Add-Content -Path $diskFile -Value "`n== $title =="
    try { & $code | Out-String -Width 300 | Add-Content -Path $diskFile }
    catch { Add-Content -Path $diskFile -Value "ERROR: $($_.Exception.Message)" }
}
Add-Section 'Logical disks: size and free space' {
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' |
        Select-Object DeviceID, VolumeName, FileSystem,
            @{ n = 'SizeGB'; e = { [math]::Round($_.Size / 1GB, 1) } },
            @{ n = 'FreeGB'; e = { [math]::Round($_.FreeSpace / 1GB, 1) } } | Format-Table -AutoSize
}
Add-Section 'Physical disks: model and status' {
    Get-CimInstance Win32_DiskDrive |
        Select-Object Index, Model, InterfaceType, Status, @{ n = 'SizeGB'; e = { [math]::Round($_.Size / 1GB, 1) } } | Format-Table -AutoSize
}
Add-Section 'Live disk latency, D: and F: (3 samples x 5 s; needs Performance Monitor Users, else ERROR is expected)' {
    (Get-Counter -Counter '\LogicalDisk(*)\Avg. Disk sec/Read', '\LogicalDisk(*)\Avg. Disk sec/Write' -SampleInterval 5 -MaxSamples 3 -ErrorAction Stop).CounterSamples |
        Where-Object { $_.InstanceName -match '^[DdFf]:$' } |
        Select-Object Path, @{ n = 'Value'; e = { [math]::Round($_.CookedValue, 4) } } | Format-Table -AutoSize
}

# ---------- 5. Pack the folder into one zip to send ----------
Write-Note 'Run finished.'
$zip = "$dir.zip"
Compress-Archive -Path $dir -DestinationPath $zip -Force
Write-Host ''
Write-Host "DONE. Send this file: $zip"



powershell -NoProfile -ExecutionPolicy Bypass -File C:\Temp\Collect-MARSPROD-Evidence.ps1 -SqlServer localhost
