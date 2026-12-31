#!/usr/bin/env bash
# Paso 3 de la migracion a Linux: carga en Docker el respaldo de 02-respaldo.ps1.
#
#   ./deploy/migracion-linux/03-restaurar.sh respaldo/biotime-ensayo-FECHA.dump
#
# REEMPLAZA la base 'biotime' de Docker. Se niega si esa base ya recibio
# marcaciones que no estan en el respaldo (equipos ya apuntando aqui).
# Si falla a medias, la ingesta y el API quedan detenidos; se puede repetir.
set -euo pipefail

dump=${1:?Uso: $0 ARCHIVO.dump}
base=${dump%.dump}
for f in "$dump" "$base.sha256" "$base.ref"; do
    [[ -f $f ]] || { echo "Falta $f (se necesitan .dump, .sha256 y .ref)" >&2; exit 1; }
done
dump=$(realpath "$dump"); base=${dump%.dump}
cd "$(dirname "$(realpath "$0")")/../.."

paso() { echo "[$(date +%H:%M:%S)] $*"; }
sql() { docker exec -i biotime-reg-db psql -X -A -t -v ON_ERROR_STOP=1 -U postgres -d biotime "$@"; }
ref() { sed -n "s/^$1=//p" "$base.ref"; }

paso 'Comprobando integridad del archivo'
(cd "$(dirname "$dump")" && sha256sum -c "$(basename "$base").sha256")
max_tx=$(ref max_tx); ultima=$(ref ultima_subida)
[[ $max_tx =~ ^[0-9]+$ && $ultima =~ ^[0-9:.\ -]+$ ]] || { echo 'Archivo .ref invalido' >&2; exit 1; }

# Se detiene antes de comprobar para que no entre nada entre medias.
paso 'Deteniendo ingesta y API de Docker'
docker compose stop biotime-reg-ingest biotime-reg-api
if [[ $(sql -c "select to_regclass('public.iclock_transaction') is not null") == t ]]; then
    nuevas=$(sql -c "select count(*) from iclock_transaction where upload_time > timestamp '$ultima' at time zone 'UTC'")
    if [[ $nuevas != 0 ]]; then
        docker compose start biotime-reg-ingest biotime-reg-api
        echo "ABORTADO: la base de Docker tiene $nuevas marcaciones posteriores al respaldo; se perderian." >&2
        exit 1
    fi
fi

trap 'echo "FALLO: ingesta y API de Docker siguen detenidos. Corregir y repetir." >&2' ERR
paso 'Restaurando'
sql -q -c 'set client_min_messages = warning' -c 'drop schema if exists public cascade'
# Sin duenos ni permisos: en Windows hay roles que aqui no existen. Los permisos
# de la aplicacion los ponen los dos .sql siguientes.
docker exec -i biotime-reg-db pg_restore -U postgres -d biotime --no-owner --no-privileges --exit-on-error < "$dump"
sql -q < sql/002_app_user.sql > /dev/null
sql -q < sql/005_fix_user.sql > /dev/null
sql -q -c 'analyze'

paso 'Comparando con Windows'
ok=1
comparar() {
    local esperado obtenido
    esperado=$(ref "$1"); obtenido=$(sql -c "$2")
    if [[ -n $esperado && $esperado == "$obtenido" ]]; then echo "  OK    $1 = $obtenido"
    else echo "  DIFIERE $1: Windows=$esperado Docker=$obtenido"; ok=0; fi
}
comparar marcaciones "select count(*) from iclock_transaction where id <= $max_tx"
comparar huella "select md5(string_agg(id || ':' || emp_code || ':' || to_char(punch_time at time zone 'UTC', 'YYYYMMDDHH24MISSUS'), ',' order by id)) from iclock_transaction where id <= $max_tx"
comparar ultima_subida "select to_char(max(upload_time) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') from iclock_transaction where id <= $max_tx"
comparar empleados 'select count(*) from personnel_employee'
comparar equipos 'select count(*) from iclock_terminal'
comparar usuarios 'select count(*) from auth_user'
comparar correcciones 'select count(*) from zk_emp_code_correction'
[[ $ok == 1 ]] || { echo 'Los datos NO coinciden: ingesta y API quedan detenidos.' >&2; exit 1; }

paso 'Arrancando ingesta y API'
docker compose up -d biotime-reg-ingest biotime-reg-api
for _ in $(seq 30); do
    if docker exec biotime-reg-api python -c "import urllib.request as r; print(r.urlopen('http://127.0.0.1:8083/health', timeout=5).read().decode())" 2>/dev/null; then
        paso 'Listo: datos verificados y API respondiendo.'
        exit 0
    fi
    sleep 1
done
echo 'El API no responde; ver: docker logs biotime-reg-api' >&2
exit 1
