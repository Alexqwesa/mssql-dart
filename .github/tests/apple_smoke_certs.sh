#!/usr/bin/env bash
# Create a short-lived CA for the disposable macOS runner or iOS simulator.
set -euo pipefail

app=${1:?expected smoke app directory}
config=docker/live/certs/openssl.cnf
keys=$(mktemp -d)
trap 'rm -rf "$keys"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 2 \
  -subj '/CN=mssql Apple smoke test CA' -config "$config" -extensions v3_ca \
  -keyout "$keys/ca.key" -out "$keys/ca.pem"
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=localhost' \
  -keyout "$app/assets/hostname.key" -out "$keys/server.csr"
openssl x509 -req -in "$keys/server.csr" -CA "$keys/ca.pem" -CAkey "$keys/ca.key" \
  -set_serial 1 -days 1 -sha256 -extfile "$config" -extensions server_cert \
  -out "$app/assets/hostname.pem"
openssl x509 -in "$keys/ca.pem" -outform DER -out "$app/hostname-ca.der"
