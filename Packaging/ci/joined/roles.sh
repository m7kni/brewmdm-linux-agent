#!/bin/sh
# The logins that the control plane expects in a new database.
set -eu
psql --set ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<'SQL'
\getenv password BREWMDM_LOGIN_PASSWORD
CREATE ROLE brewmdm_app LOGIN PASSWORD :'password';
CREATE ROLE brewmdm_delivery LOGIN PASSWORD :'password';
CREATE ROLE brewmdm_mdm_assets LOGIN NOINHERIT PASSWORD :'password';
CREATE ROLE brewmdm_receipt_maintenance LOGIN NOINHERIT PASSWORD :'password';
GRANT CONNECT ON DATABASE brewmdm TO brewmdm_app, brewmdm_delivery, brewmdm_mdm_assets, brewmdm_receipt_maintenance;
SQL
