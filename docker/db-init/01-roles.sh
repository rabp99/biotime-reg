#!/bin/sh
# Crea los roles de la aplicacion. Solo corre al crear el volumen por primera vez.
# Los permisos van despues de restaurar el respaldo: sql/002_app_user.sql y
# sql/005_fix_user.sql (como los roles ya existen, conservan estas claves).
set -eu
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
     -v p1="$BIOTIME_REG_PASSWORD" -v p2="$BIOTIME_REG_FIX_PASSWORD" <<'SQL'
CREATE ROLE biotime_reg LOGIN PASSWORD :'p1';
CREATE ROLE biotime_reg_fix LOGIN PASSWORD :'p2';
SQL
