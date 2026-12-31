<#
.SYNOPSIS
    Paso 1 de la migracion a Linux: inspeccion SOLO LECTURA del servidor Windows.

.DESCRIPTION
    Reune lo necesario para montar PostgreSQL, biotime-reg-ingest y
    biotime-reg-api en Docker: servicios, configuracion, base de datos, tamanos,
    roles, clientes conectados y espacio para el respaldo.

    No detiene servicios, no cambia configuracion y no escribe en la base: las
    consultas van con default_transaction_read_only=on. El unico archivo que deja
    es el informe, en esta misma carpeta.

    Claves y secretos salen enmascarados. El informe SI contiene IPs, nombres de
    roles y numeros de serie de los equipos: no publicarlo.

    Archivo en ASCII a proposito: PowerShell 5.1 lee mal los acentos sin BOM.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\01-inspeccion.ps1
#>

[CmdletBinding()]
param(
    [string]$ProjectRoot = '',
    [string]$PgBin = '',
    [string]$PgHost = '127.0.0.1',
    [int]$PgPort = 7496,
    [string]$PgDatabase = 'biotime',
    # Conviene el superusuario: el respaldo lo va a necesitar igual.
    [string]$PgUser = 'postgres'
)

$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$outFile = Join-Path $here ("inspeccion-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$lines = New-Object System.Collections.Generic.List[string]
$warnings = New-Object System.Collections.Generic.List[string]

function Out-Line([string]$Text = '') { $script:lines.Add($Text); Write-Host $Text }
function Out-Section([string]$Title) { Out-Line; Out-Line ('=' * 72); Out-Line "== $Title"; Out-Line ('=' * 72) }
function Add-Warning([string]$Text) { $script:warnings.Add($Text); Out-Line "  [AVISO] $Text" }
function Out-Obj($Obj) {
    if (-not $Obj) { Out-Line '  (sin resultados)'; return }
    ($Obj | Format-Table -AutoSize -Wrap | Out-String -Width 220).Trim("`r", "`n") -split "`r?`n" |
        ForEach-Object { Out-Line $_.TrimEnd() }
}
function Hide-Secret([string]$Key, [string]$Value) {
    if ($Value -match '^\s*[a-zA-Z0-9+]+://') {
        # Codicioso hasta la ultima @, por si la clave contiene una.
        return ($Value -replace '(://[^:/@]+):.*@', '$1:***@')
    }
    if ($Key -match 'PASS|PWD|SECRET|KEY|TOKEN|DSN') { return "***(largo $($Value.Length))" }
    return $Value
}

Out-Line "Inspeccion para migrar a Linux - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')"

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Add-Warning 'Sin permisos de Administrador: pueden faltar datos de servicios y procesos.' }

# ---------------------------------------------------------------------------
Out-Section '1. Sistema'
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
Out-Line "SO: $($os.Caption) $($os.Version) $($os.OSArchitecture)"
Out-Line "PowerShell: $($PSVersionTable.PSVersion)"
Out-Line "Encendido desde: $($os.LastBootUpTime)"
Out-Line "Zona horaria: $([TimeZoneInfo]::Local.Id)"
Out-Line ("RAM: {0:N1} GB total, {1:N1} GB libre" -f ($os.TotalVisibleMemorySize / 1MB), ($os.FreePhysicalMemory / 1MB))
Out-Line 'Discos (el respaldo necesita espacio):'
Out-Obj (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | Select-Object DeviceID,
    @{n = 'TotalGB'; e = { [math]::Round($_.Size / 1GB, 1) } }, @{n = 'LibreGB'; e = { [math]::Round($_.FreeSpace / 1GB, 1) } })
Out-Line 'Herramientas para transferir el respaldo:'
foreach ($tool in 'ssh', 'scp', 'git', 'nssm') {
    $cmd = Get-Command $tool -ErrorAction SilentlyContinue | Select-Object -First 1
    Out-Line ("  {0}: {1}" -f $tool, $(if ($cmd) { $cmd.Source } else { 'NO encontrado' }))
}

# ---------------------------------------------------------------------------
Out-Section '2. Servicios'
$services = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
    Where-Object { "$($_.Name) $($_.PathName)" -match 'biotime|bio-|postgres|pgsql|pg_ctl' })
Out-Obj ($services | Select-Object Name, State, StartMode, StartName, ProcessId, PathName)

foreach ($name in 'biotime-reg-ingest', 'biotime-reg-api') {
    $svc = $services | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if (-not $svc) { Add-Warning "No existe el servicio $name."; continue }
    if ($svc.State -ne 'Running') { Add-Warning "$name no esta corriendo ($($svc.State))." }
    $p = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$name\Parameters" -ErrorAction SilentlyContinue
    if ($p) {
        Out-Line "NSSM $name"
        Out-Line "  Application:   $($p.Application) $($p.AppParameters)"
        Out-Line "  AppDirectory:  $($p.AppDirectory)"
        Out-Line "  AppStdout:     $($p.AppStdout)"
        # Variables puestas en NSSM: tienen prioridad sobre el .env.
        foreach ($e in @($p.AppEnvironmentExtra) + @($p.AppEnvironment)) {
            if ($e) { $k, $v = $e -split '=', 2; Out-Line "  Variable:      $k=$(Hide-Secret $k $v)" }
        }
        if (-not $ProjectRoot -and $p.AppDirectory) { $ProjectRoot = $p.AppDirectory }
    }
}
if (-not $ProjectRoot) { $ProjectRoot = 'C:\apps\biotime-reg' }

Out-Line 'Memoria de los procesos:'
Out-Obj (Get-Process -Name python, postgres, nssm -ErrorAction SilentlyContinue | Group-Object ProcessName |
    Select-Object Name, Count, @{n = 'MB'; e = { [math]::Round(($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB) } })

# ---------------------------------------------------------------------------
Out-Section '3. Puertos y clientes conectados'
$ports = @(83, 8083, $PgPort) | Select-Object -Unique
$tcp = @(Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object { $ports -contains $_.LocalPort })
Out-Line 'En escucha:'
Out-Obj ($tcp | Where-Object State -eq 'Listen' | Select-Object LocalAddress, LocalPort,
    @{n = 'Proceso'; e = { (Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName } })
Out-Line 'Clientes en este instante:'
Out-Obj ($tcp | Where-Object { $_.State -ne 'Listen' -and $_.RemoteAddress -notin '0.0.0.0', '::' } |
    Group-Object LocalPort, RemoteAddress | Select-Object @{n = 'Puerto, IP'; e = { $_.Name } }, Count)

# ---------------------------------------------------------------------------
Out-Section '4. Aplicacion biotime-reg'
Out-Line "Carpeta: $ProjectRoot"
if (-not (Test-Path $ProjectRoot)) {
    Add-Warning 'No se encontro la carpeta. Repetir con -ProjectRoot RUTA.'
} else {
    if ((Test-Path (Join-Path $ProjectRoot '.git')) -and (Get-Command git -ErrorAction SilentlyContinue)) {
        # safe.directory solo para esta llamada; --no-optional-locks evita tocar el indice.
        $g = @('--no-optional-locks', '-c', "safe.directory=$($ProjectRoot -replace '\\', '/')", '-C', $ProjectRoot)
        Out-Line "Commit: $(& git @g log -1 --format='%h %ci %s' 2>&1)"
        $dirty = @(& git @g status --short 2>&1)
        if ($dirty) {
            Add-Warning 'Hay archivos distintos del repositorio:'
            $dirty | Select-Object -First 40 | ForEach-Object { Out-Line "    $_" }
        } else { Out-Line 'Cambios locales: ninguno' }
    } else { Out-Line 'Commit: no disponible (sin .git o sin git); comparar con los hashes siguientes.' }

    Out-Line 'Hashes del codigo (SHA256, fin de linea normalizado a LF):'
    $sha = [Security.Cryptography.SHA256]::Create()
    foreach ($f in (Get-ChildItem (Join-Path $ProjectRoot 'app') -Filter *.py -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $text = [IO.File]::ReadAllText($f.FullName).Replace("`r`n", "`n")
        $hash = [BitConverter]::ToString($sha.ComputeHash((New-Object Text.UTF8Encoding $false).GetBytes($text))).Replace('-', '').ToLower()
        Out-Line "  $($hash.Substring(0, 16))  $($f.Name)"
    }

    $python = Join-Path $ProjectRoot '.venv\Scripts\python.exe'
    if (Test-Path $python) {
        # -E: BioTime define PYTHONHOME en el sistema y rompe cualquier otro Python.
        Out-Line "Python: $(& $python -E --version 2>&1)"
        Out-Line 'Paquetes:'
        & $python -E -m pip --disable-pip-version-check freeze 2>&1 | ForEach-Object { Out-Line "  $_" }
    } else { Out-Line 'No hay .venv.' }

    Out-Line 'Variables del .env (secretos enmascarados):'
    $envFile = Join-Path $ProjectRoot '.env'
    if (Test-Path $envFile) {
        foreach ($raw in [IO.File]::ReadAllLines($envFile)) {
            if ($raw -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
                $k = $Matches[1]; $v = $Matches[2].Trim()
                Out-Line "  $k=$(Hide-Secret $k $v)"
                if ($k -eq 'JWT_SECRET' -and $v -match '^.?cambiar') { Add-Warning 'JWT_SECRET sigue con el valor de ejemplo: generar uno nuevo en Linux.' }
                if ($k -match 'ALLOWED' -and -not $v) { Add-Warning "$k esta vacio (sin restriccion)." }
            }
        }
    } else { Add-Warning "No existe $envFile." }

    Out-Line 'Logs: IPs vistas en las ultimas 20000 lineas (revela consumidores no previstos):'
    foreach ($log in (Get-ChildItem (Join-Path $ProjectRoot 'logs') -Filter 'biotime-reg-*.log' -ErrorAction SilentlyContinue)) {
        Out-Line "  $($log.Name) ($([math]::Round($log.Length / 1MB, 1)) MB, $($log.LastWriteTime))"
        Get-Content $log.FullName -Tail 20000 -ErrorAction SilentlyContinue |
            Select-String -Pattern '\b(?:\d{1,3}\.){3}\d{1,3}\b' | ForEach-Object { $_.Matches[0].Value } |
            Group-Object | Sort-Object Count -Descending | Select-Object -First 15 |
            ForEach-Object { Out-Line "    $($_.Name): $($_.Count)" }
    }
}
Out-Line 'Salud (http://127.0.0.1:8083/health):'
try { Out-Line "  $((Invoke-WebRequest 'http://127.0.0.1:8083/health' -UseBasicParsing -TimeoutSec 15).Content)" }
catch { Add-Warning "El API no respondio: $($_.Exception.Message)" }

# ---------------------------------------------------------------------------
Out-Section '5. Tareas programadas relacionadas'
Out-Obj (Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $_.TaskPath -notlike '\Microsoft\*' -and
        "$($_.TaskName) $(($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ')" -match 'biotime|postgres|pg_dump|psql|python|zk|backup|respaldo'
    } | Select-Object TaskPath, TaskName, State, @{n = 'Ejecuta'; e = { ($_.Actions | ForEach-Object { $_.Execute }) -join '; ' } })

# ---------------------------------------------------------------------------
Out-Section '6. Firewall'
Out-Obj (Get-NetFirewallProfile -ErrorAction SilentlyContinue | Select-Object Name, Enabled, DefaultInboundAction)
$fwRules = Get-NetFirewallPortFilter -ErrorAction SilentlyContinue |
    Where-Object { @($_.LocalPort) | Where-Object { $ports -contains $_ } }
Out-Obj ($fwRules | ForEach-Object {
        $pf = $_; $r = $pf | Get-NetFirewallRule -ErrorAction SilentlyContinue
        if ($r) {
            [pscustomobject]@{ Regla = $r.DisplayName; Activa = $r.Enabled; Sentido = $r.Direction; Accion = $r.Action
                Puerto = ($pf.LocalPort -join ','); Origen = (($r | Get-NetFirewallAddressFilter).RemoteAddress -join ', ') }
        }
    })

# ---------------------------------------------------------------------------
Out-Section '7. PostgreSQL'
if (-not $PgBin) {
    $dirs = @()
    foreach ($s in $services) { if ($s.PathName -match '"?([A-Za-z]:\\[^"]*?\.exe)') { $dirs += Split-Path $Matches[1] -Parent } }
    $dirs += 'C:\ZKBioTime\pgsql\bin'
    $dirs += Get-ChildItem "$env:ProgramFiles\PostgreSQL" -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'bin' }
    $PgBin = $dirs | Where-Object { Test-Path (Join-Path $_ 'psql.exe') } | Select-Object -First 1
}
$psql = if ($PgBin) { Join-Path $PgBin 'psql.exe' } else { '' }

if (-not $psql -or -not (Test-Path $psql)) {
    Add-Warning 'No se encontro psql.exe. Repetir con -PgBin RUTA.'
} else {
    foreach ($exe in 'psql.exe', 'pg_dump.exe', 'pg_dumpall.exe') {
        $path = Join-Path $PgBin $exe
        if (Test-Path $path) { Out-Line "$path  $(& $path --version 2>&1)" } else { Add-Warning "Falta $path (necesario para el respaldo)." }
    }
    Out-Line "Conexion: ${PgUser}@${PgHost}:${PgPort}/${PgDatabase}"

    $sql = @'
\pset pager off
\pset footer off
\echo '--- 7.1 Version, codificacion y tamano'
select version();
select datname, pg_get_userbyid(datdba) as dueno, pg_encoding_to_char(encoding) as codificacion,
       datcollate, datctype, pg_size_pretty(pg_database_size(datname)) as tamano
  from pg_database where not datistemplate order by 1;
\echo '--- 7.2 Usuario de esta conexion (superusuario = apto para el respaldo)'
select current_user, rolsuper from pg_roles where rolname = current_user;
\echo '--- 7.3 Roles (sin claves)'
select rolname, rolsuper, rolcanlogin, rolcreatedb, rolreplication from pg_roles where rolname !~ '^pg_' order by 1;
\echo '--- 7.4 Configuracion distinta del valor por defecto'
select name, setting, unit, source from pg_settings
 where source not in ('default', 'override', 'client', 'session') order by 1;
\echo '--- 7.5 Reglas de acceso (pg_hba, requiere superusuario)'
select type, database, user_name, address, netmask, auth_method, error from pg_hba_file_rules;
\echo '--- 7.6 Extensiones, esquemas, tablespaces y funciones propias'
select extname, extversion from pg_extension order by 1;
select n.nspname as esquema, count(c.oid) as tablas from pg_namespace n
  left join pg_class c on c.relnamespace = n.oid and c.relkind in ('r', 'p')
 where n.nspname !~ '^pg_' and n.nspname <> 'information_schema' group by 1 order by 1;
select spcname from pg_tablespace where spcname !~ '^pg_';
select n.nspname as esquema, p.proname as funcion, l.lanname as lenguaje
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace join pg_language l on l.oid = p.prolang
 where n.nspname !~ '^pg_' and n.nspname <> 'information_schema' order by 1, 2 limit 50;
select count(*) as objetos_grandes from pg_largeobject_metadata;
\echo '--- 7.7 Triggers propios e indices invalidos'
select tgrelid::regclass as tabla, tgname from pg_trigger where not tgisinternal order by 1, 2;
select indexrelid::regclass as indice_invalido from pg_index where not indisvalid;
\echo '--- 7.8 Las 30 tablas mas grandes (filas estimadas)'
select c.oid::regclass as tabla, c.reltuples::bigint as filas,
       pg_size_pretty(pg_relation_size(c.oid)) as datos, pg_size_pretty(pg_total_relation_size(c.oid)) as total
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
 where c.relkind = 'r' and n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
 order by pg_total_relation_size(c.oid) desc limit 30;
\echo '--- 7.9 FKs que apuntan a tablas de log (para saber si se pueden omitir sus datos)'
select conrelid::regclass as desde, confrelid::regclass as hacia, conname from pg_constraint
 where contype = 'f' and confrelid::regclass::text ~ '(log|command|payload)' order by 2, 1;
\echo '--- 7.10 Marcaciones (referencia para comparar tras restaurar)'
select count(*) as total, min(punch_time) as primera, max(punch_time) as ultima, max(id) as max_id,
       max(upload_time) as ultima_subida from iclock_transaction;
select count(*) as empleados from personnel_employee;
select count(*) as usuarios_api_activos from auth_user where is_active;
\echo '--- 7.11 Secuencias de las tablas que usa biotime-reg'
select schemaname, sequencename, last_value from pg_sequences
 where sequencename ~ '^(iclock_transaction|iclock_terminal|zk_)' order by 2;
\echo '--- 7.12 Equipos y punteros de sincronizacion'
select sn, alias, state, real_ip, terminal_tz, log_stamp, op_log_stamp, capture_stamp from iclock_terminal order by alias;
select terminal_sn, count(*) as ult_7_dias, max(punch_time) as ultima from iclock_transaction
 where punch_time > now() - interval '7 days' group by 1 order by 1;
\echo '--- 7.13 Marcaciones por hora de Lima, ultimos 14 dias (elegir la ventana de corte)'
select to_char(punch_time at time zone 'America/Lima', 'HH24') as hora, count(*) as marcaciones
  from iclock_transaction where punch_time > now() - interval '14 days' group by 1 order by 1;
\echo '--- 7.14 Tablas propias de biotime-reg'
select count(*) as crudos, min(received_at) as desde, pg_size_pretty(pg_total_relation_size('zk_raw_payload')) as tamano from zk_raw_payload;
select count(*) as correcciones, max(created_at) as ultima from zk_emp_code_correction;
\echo '--- 7.15 Permisos de los roles de la aplicacion'
select grantee, table_name, string_agg(privilege_type, ', ' order by privilege_type) as permisos
  from information_schema.role_table_grants where grantee like 'biotime\_reg%' group by 1, 2 order by 1, 2;
\echo '--- 7.16 Conexiones abiertas (otros sistemas que usen esta base)'
select datname, usename, client_addr, application_name, state, count(*)
  from pg_stat_activity where datname is not null and pid <> pg_backend_pid() group by 1, 2, 3, 4, 5 order by 6 desc;
\echo '--- FIN SQL'
'@
    $sqlFile = Join-Path $env:TEMP ("inspeccion-{0}.sql" -f [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($sqlFile, $sql, (New-Object Text.UTF8Encoding $false))

    $previous = @{}
    foreach ($v in 'PGPASSWORD', 'PGCLIENTENCODING', 'PGOPTIONS', 'PGCONNECT_TIMEOUT') { $previous[$v] = [Environment]::GetEnvironmentVariable($v) }
    $previousEncoding = [Console]::OutputEncoding
    try {
        if (-not $env:PGPASSWORD) {
            $sec = Read-Host "Contrasena de PostgreSQL para '$PgUser'" -AsSecureString
            $env:PGPASSWORD = (New-Object Net.NetworkCredential '', $sec).Password
        }
        $env:PGCLIENTENCODING = 'UTF8'
        $env:PGCONNECT_TIMEOUT = '10'
        $env:PGOPTIONS = '-c default_transaction_read_only=on -c statement_timeout=120000'
        try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }
        # -w: si la clave falla, termina en vez de quedarse preguntando.
        $errors = 0
        & $psql -X -w -h $PgHost -p $PgPort -U $PgUser -d $PgDatabase -v ON_ERROR_STOP=0 -f $sqlFile 2>&1 | ForEach-Object {
            $t = "$_"
            if ($t -match 'ERROR:|FATAL:|psql: ') { $errors++ }
            Out-Line $t.Replace($sqlFile, 'sql')
        }
        if ($LASTEXITCODE -ne 0) { Add-Warning "psql termino con codigo $LASTEXITCODE (revisar clave, puerto o servicio)." }
        elseif ($errors) { Add-Warning "$errors consulta(s) SQL con error; ver la seccion 7." }
    } finally {
        foreach ($v in $previous.Keys) { [Environment]::SetEnvironmentVariable($v, $previous[$v]) }
        try { [Console]::OutputEncoding = $previousEncoding } catch { }
        Remove-Item $sqlFile -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
Out-Section 'Resumen de avisos'
if ($warnings.Count) { @($warnings) | ForEach-Object { Out-Line "  - $_" } } else { Out-Line '  Ninguno.' }

[IO.File]::WriteAllLines($outFile, $lines, (New-Object Text.UTF8Encoding $false))
Write-Host ''
Write-Host "Informe: $outFile" -ForegroundColor Green
Write-Host 'Revisarlo antes de compartirlo. No subirlo al repositorio.' -ForegroundColor Yellow
