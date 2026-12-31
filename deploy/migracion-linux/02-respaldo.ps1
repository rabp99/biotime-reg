<#
.SYNOPSIS
    Paso 2 de la migracion a Linux: respaldo de la base en el servidor Windows.

.DESCRIPTION
    -Modo Ensayo    Saca el respaldo SIN detener nada. Sirve para probar la
                    restauracion con datos reales. Se puede repetir.
    -Modo Corte     Detiene y deshabilita biotime-reg-ingest y biotime-reg-api, y
                    saca el respaldo definitivo. PostgreSQL sigue encendido. Si
                    el respaldo falla, vuelve a levantar los servicios.
    -Modo Revertir  Deshace el corte: habilita y arranca los dos servicios.

    Nunca escribe en la base ni borra nada. Omite los DATOS (no la estructura) de
    dos tablas de log de BioTime que biotime-reg no usa y pesan ~12,8 GB.

    Deja tres archivos con el mismo nombre: .dump, .sha256 y .ref (totales para
    comparar al restaurar). El .dump contiene datos personales: no publicarlo.

    Archivo en ASCII a proposito: PowerShell 5.1 lee mal los acentos sin BOM.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\02-respaldo.ps1 -Modo Ensayo
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Ensayo', 'Corte', 'Revertir')]
    [string]$Modo,
    [string]$Destino = 'C:\respaldos\biotime-migracion',
    [string]$PgBin = 'C:\ZKBioTime\pgsql\bin',
    [string]$PgHost = '127.0.0.1',
    [int]$PgPort = 7496,
    [string]$PgDatabase = 'biotime',
    [string]$PgUser = 'postgres'
)

# 'Continue' y no 'Stop': en PowerShell 5.1 cualquier aviso por stderr de un .exe
# se volveria una excepcion. Los fallos se comprueban uno a uno.
$ErrorActionPreference = 'Continue'
$servicios = 'biotime-reg-ingest', 'biotime-reg-api'
$tablasSinDatos = 'iclock_terminalcommandlog', 'rest_framework_tracking_apirequestlog'

function Write-Paso([string]$Texto) { Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Texto" -ForegroundColor Cyan }

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Ejecutar esta consola como Administrador.'
    }
}

function Start-Servicios {
    foreach ($s in $servicios) {
        Set-Service -Name $s -StartupType Automatic -ErrorAction Stop
        Start-Service -Name $s -ErrorAction Stop
        Write-Host "  $s : $((Get-Service -Name $s).Status)"
    }
}

function Stop-Servicios {
    foreach ($s in $servicios) {
        # Deshabilitar primero: si Windows reinicia, no deben revivir.
        Set-Service -Name $s -StartupType Disabled -ErrorAction Stop
        Stop-Service -Name $s -Force -ErrorAction Stop
        $estado = (Get-Service -Name $s).Status
        if ("$estado" -ne 'Stopped') { throw "$s no se detuvo (estado: $estado)." }
        Write-Host "  $s : detenido y deshabilitado"
    }
}

function Invoke-Sql([string]$Sql) {
    # El SQL no debe llevar comillas dobles: PowerShell 5.1 las pierde al pasarlas.
    $salida = & (Join-Path $PgBin 'psql.exe') -X -w -A -t -v ON_ERROR_STOP=1 -h $PgHost -p $PgPort -U $PgUser -d $PgDatabase -c $Sql 2>&1
    if ($LASTEXITCODE -ne 0) { throw "psql fallo: $($salida -join ' ')" }
    return (@($salida) | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join "`n"
}

function New-Respaldo {
    $base = Join-Path $Destino ("biotime-{0}-{1}" -f $Modo.ToLower(), (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $dump = "$base.dump"

    Write-Paso 'Tomando totales de referencia'
    # Con tope de id: en Ensayo siguen entrando marcaciones mientras se respalda.
    # Las mismas consultas estan en 03-restaurar.sh; si cambian, cambiar ambas.
    $maxTx = [int64](Invoke-Sql 'select coalesce(max(id), 0) from iclock_transaction')
    $ref = @(
        "max_tx=$maxTx"
        "marcaciones=$(Invoke-Sql "select count(*) from iclock_transaction where id <= $maxTx")"
        "huella=$(Invoke-Sql "select md5(string_agg(id || ':' || emp_code || ':' || to_char(punch_time at time zone 'UTC', 'YYYYMMDDHH24MISSUS'), ',' order by id)) from iclock_transaction where id <= $maxTx")"
        "ultima_subida=$(Invoke-Sql "select to_char(max(upload_time) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') from iclock_transaction where id <= $maxTx")"
        "empleados=$(Invoke-Sql 'select count(*) from personnel_employee')"
        "equipos=$(Invoke-Sql 'select count(*) from iclock_terminal')"
        "usuarios=$(Invoke-Sql 'select count(*) from auth_user')"
        "correcciones=$(Invoke-Sql 'select count(*) from zk_emp_code_correction')"
    )

    Write-Paso 'Generando respaldo (pg_dump)'
    $argumentos = @('-w', '-h', $PgHost, '-p', $PgPort, '-U', $PgUser, '-Fc', '-f', $dump)
    $argumentos += $tablasSinDatos | ForEach-Object { "--exclude-table-data=$_" }
    $argumentos += $PgDatabase
    & (Join-Path $PgBin 'pg_dump.exe') @argumentos 2>&1 | ForEach-Object { Write-Host "  $_" }
    if ($LASTEXITCODE -ne 0) { throw "pg_dump termino con codigo $LASTEXITCODE." }

    Write-Paso 'Comprobando el archivo'
    $indice = & (Join-Path $PgBin 'pg_restore.exe') --list $dump 2>&1
    if ($LASTEXITCODE -ne 0 -or -not ($indice -match 'TABLE DATA public iclock_transaction ')) {
        throw 'El respaldo no se puede leer o no contiene las marcaciones.'
    }
    $utf8 = New-Object Text.UTF8Encoding $false
    # .NET y no Get-FileHash: ese cmdlet falta si PSModulePath viene de PowerShell 7.
    $flujo = [IO.File]::OpenRead($dump)
    try { $bytes = [Security.Cryptography.SHA256]::Create().ComputeHash($flujo) } finally { $flujo.Dispose() }
    $sha = [BitConverter]::ToString($bytes).Replace('-', '').ToLower()
    # LF y sin BOM: los lee bash.
    [IO.File]::WriteAllText("$base.sha256", "$sha  $(Split-Path $dump -Leaf)`n", $utf8)
    [IO.File]::WriteAllText("$base.ref", (($ref -join "`n") + "`n"), $utf8)

    $ref | ForEach-Object { Write-Host "  $_" }
    return $base
}

# ---------------------------------------------------------------------------
if ($Modo -ne 'Ensayo') { Assert-Admin }

if ($Modo -eq 'Revertir') {
    Write-Paso 'Reactivando servicios'
    Start-Servicios
    Write-Host 'Listo. Si algun equipo ya apunta a Linux, devolverlo a este servidor.' -ForegroundColor Yellow
    return
}

# Comprobaciones previas: todo lo que pueda fallar, antes de detener nada.
foreach ($exe in 'psql.exe', 'pg_dump.exe', 'pg_restore.exe') {
    if (-not (Test-Path (Join-Path $PgBin $exe))) { throw "No existe $exe en $PgBin. Indicar -PgBin." }
}
New-Item -ItemType Directory -Force -Path $Destino -ErrorAction Stop | Out-Null
$libreGB = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot((Resolve-Path $Destino).Path))).AvailableFreeSpace / 1GB
if ($libreGB -lt 5) { throw ("Solo hay {0:N1} GB libres; se piden 5." -f $libreGB) }
if ($Modo -eq 'Corte') { foreach ($s in $servicios) { Get-Service -Name $s -ErrorAction Stop | Out-Null } }

$clavePrevia = $env:PGPASSWORD
$opcionesPrevias = $env:PGOPTIONS
try {
    $env:PGOPTIONS = '-c default_transaction_read_only=on'
    try { Invoke-Sql 'select 1' | Out-Null }
    catch {
        $segura = Read-Host "Contrasena de PostgreSQL para '$PgUser'" -AsSecureString
        $env:PGPASSWORD = (New-Object Net.NetworkCredential '', $segura).Password
        Invoke-Sql 'select 1' | Out-Null
    }

    if ($Modo -eq 'Corte') {
        Write-Host ''
        Write-Host 'CORTE: se detendran y deshabilitaran la ingesta y el API.' -ForegroundColor Yellow
        Write-Host 'Los equipos guardaran las marcaciones hasta apuntarlos a Linux.' -ForegroundColor Yellow
        if ((Read-Host 'Escribir CORTAR para continuar') -cne 'CORTAR') { Write-Host 'Cancelado. No se cambio nada.'; return }
        try {
            Write-Paso 'Deteniendo servicios'
            Stop-Servicios
            $base = New-Respaldo
        } catch {
            Write-Host "FALLO: $($_.Exception.Message)" -ForegroundColor Red
            Write-Paso 'Reactivando servicios'
            Start-Servicios
            throw 'Corte cancelado: los servicios de Windows vuelven a estar activos.'
        }
    } else {
        $base = New-Respaldo
    }
} finally {
    $env:PGPASSWORD = $clavePrevia
    $env:PGOPTIONS = $opcionesPrevias
}

Write-Host ''
Write-Host ("Respaldo listo ({0:N0} MB):" -f ((Get-Item "$base.dump").Length / 1MB)) -ForegroundColor Green
foreach ($ext in 'dump', 'sha256', 'ref') { Write-Host "  $base.$ext" }
Write-Host 'Copiar los TRES archivos a Linux, en ~/apps/biotime-reg/respaldo/, y ejecutar 03-restaurar.sh.'
if ($Modo -eq 'Corte') {
    Write-Host 'No reiniciar este servidor hasta apuntar los equipos a Linux: BioTime podria tomar el puerto 83.' -ForegroundColor Yellow
    Write-Host 'Para deshacer el corte: .\02-respaldo.ps1 -Modo Revertir' -ForegroundColor Yellow
}
