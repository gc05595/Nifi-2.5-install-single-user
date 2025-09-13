#!/usr/bin/env bash
set -euo pipefail

# ==========================================================
# DÓNDE PONER EL ZIP:
# - Opción 1 (por defecto): coloca nifi-2.5.0-bin.zip en la MISMA carpeta que este script.
# - Opción 2: pásalo como 1er argumento:  ./instala_nifi_https.sh /ruta/nifi-2.5.0-bin.zip
# - Opción 3: exporta NIFI_ZIP=/ruta/nifi-2.5.0-bin.zip y luego ejecuta el script.
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==========================
# CONFIGURACIÓN EDITABLE
# ==========================
NIFI_ZIP="${1:-${NIFI_ZIP:-${SCRIPT_DIR}/nifi-2.5.0-bin.zip}}"
INSTALL_BASE="/data/opt"                        # Todo quedará en /data/opt/nifi

# IMPORTANTE: La UI debe bindear en la IP (no hostname)
BIND_IP="${BIND_IP:-172.19.78.107}"
NIFI_PORT="${NIFI_PORT:-8443}"

# (Opcional) nombre DNS si quieres incluirlo en el certificado además de la IP
HOSTNAME_NIFI="${HOSTNAME_NIFI:-}"

ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASS="${ADMIN_PASS:-TuPassSegura#2025}"

# Si no defines SENSITIVE_KEY, generamos una al vuelo
SENSITIVE_KEY="${SENSITIVE_KEY:-}"

# ==========================
# FUNCIONES AUXILIARES
# ==========================
pause() { read -r -p "PAUSA: pulsa Enter para continuar..." _; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }
pick_keytool() {
  if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/keytool" ]]; then echo "${JAVA_HOME}/bin/keytool";
  elif have_cmd keytool; then echo "keytool";
  else echo "ERROR: no se encontró keytool (JDK 21/JAVA_HOME)." >&2; exit 1; fi; }
pick_jar() {
  if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/jar" ]]; then echo "${JAVA_HOME}/bin/jar";
  elif have_cmd jar; then echo "jar";
  else echo "ERROR: no se encontró 'jar' (JDK). Exporta JAVA_HOME." >&2; exit 1; fi; }
timestamp() { date +%Y%m%d_%H%M%S; }
set_prop() {
  local file="$1" key="$2" val="$3"
  if grep -q -E "^[[:space:]]*${key}=" "$file"; then
    sed -i -E "s|^[[:space:]]*${key}=.*|${key}=${val}|" "$file"
  else
    echo "${key}=${val}" >> "$file"
  fi
}

# ==========================
# VARIABLES DERIVADAS
# ==========================
NIFI_DIR="${INSTALL_BASE}/nifi"
KEYS_DIR="${NIFI_DIR}/keystores"
DATA_DIR="${NIFI_DIR}/data"
LOGS_DIR="${NIFI_DIR}/logs"
CONF_DIR="${NIFI_DIR}/conf"
KEYTOOL_BIN="$(pick_keytool)"
JAR_BIN="$(pick_jar)"

# Validar ZIP
if [[ ! -f "${NIFI_ZIP}" ]]; then
  echo "ERROR: No se encontró el ZIP: ${NIFI_ZIP}" >&2
  echo "Ponlo junto al script (${SCRIPT_DIR}/nifi-2.5.0-bin.zip) o ejecuta así:" >&2
  echo "  bash $(basename "$0") /ruta/a/nifi-2.5.0-bin.zip" >&2
  exit 1
fi
NIFI_ZIP_ABS="$(realpath "${NIFI_ZIP}" 2>/dev/null || echo "${NIFI_ZIP}")"

# SAN: siempre IP, y opcionalmente DNS si lo defines
SAN_ITEMS=("IP:${BIND_IP}")
[[ -n "${HOSTNAME_NIFI}" && "${HOSTNAME_NIFI}" != "${BIND_IP}" ]] && SAN_ITEMS+=("DNS:${HOSTNAME_NIFI}")
SAN_EXT="SAN=$(IFS=,; echo "${SAN_ITEMS[*]}")"

# Sensitive key
if [[ -z "${SENSITIVE_KEY}" ]]; then
  if have_cmd openssl; then SENSITIVE_KEY="$(openssl rand -hex 24)"
  else SENSITIVE_KEY="$(date +%s%N | sha256sum | cut -c1-48)"; fi
fi

echo "=== Plan de instalación ==="
echo "ZIP:           ${NIFI_ZIP_ABS}"
echo "Destino base:  ${INSTALL_BASE}"
echo "NiFi dir:      ${NIFI_DIR}"
echo "Bind IP:       ${BIND_IP}"
[[ -n "${HOSTNAME_NIFI}" ]] && echo "DNS extra:     ${HOSTNAME_NIFI}"
echo "Puerto HTTPS:  ${NIFI_PORT}"
echo "Admin user:    ${ADMIN_USER}"
echo "Admin pass:    (oculto)"
echo "Sensitive key: (oculta)"
echo "SAN:           ${SAN_EXT}"
pause

# 1) Carpeta base
echo ">> Crear carpeta base ${INSTALL_BASE} (si no existe)"
mkdir -p "${INSTALL_BASE}"
pause

# Backup si existe
if [[ -d "${NIFI_DIR}" ]]; then
  BAK="${NIFI_DIR}_bak_$(timestamp)"
  echo ">> Ya existe ${NIFI_DIR}. Backup en ${BAK}"
  mv "${NIFI_DIR}" "${BAK}"
  pause
fi

# 2) Descomprimir
echo ">> Descomprimir ${NIFI_ZIP_ABS} en ${INSTALL_BASE}"
if have_cmd unzip; then
  unzip -q "${NIFI_ZIP_ABS}" -d "${INSTALL_BASE}"
else
  echo "   'unzip' no está; uso 'jar' del JDK"
  (cd "${INSTALL_BASE}" && "${JAR_BIN}" xf "${NIFI_ZIP_ABS}")
fi
pause

FOUND_DIR="$(find "${INSTALL_BASE}" -maxdepth 1 -type d -name 'nifi-2.5.0*' | head -1 || true)"
if [[ -z "${FOUND_DIR}" ]]; then
  echo "ERROR: no se encontró carpeta nifi-2.5.0* tras descomprimir." >&2
  exit 1
fi

echo ">> Mover ${FOUND_DIR} a ${NIFI_DIR}"
mv "${FOUND_DIR}" "${NIFI_DIR}"
pause

# 3) Subcarpetas
echo ">> Crear subcarpetas internas (keystores, data, repos)"
mkdir -p "${KEYS_DIR}"
mkdir -p "${DATA_DIR}"/{database,flowfile,content,provenance}
pause

# 4) Keystore/Truststore
echo ">> Generar keystore PKCS12 con SAN (${SAN_EXT})"
"${KEYTOOL_BIN}" -genkeypair -alias nifi -keyalg RSA -keysize 4096 -validity 3650 \
 -dname "CN=${BIND_IP}, OU=TI, O=Empresa, L=Lima, ST=Lima, C=PE" \
 -ext "${SAN_EXT}" \
 -storetype PKCS12 -keystore "${KEYS_DIR}/nifi-keystore.p12" \
 -storepass changeit -keypass changeit
pause

echo ">> Exportar certificado y crear truststore (self-signed)"
"${KEYTOOL_BIN}" -exportcert -alias nifi -keystore "${KEYS_DIR}/nifi-keystore.p12" \
 -storepass changeit -rfc > "${KEYS_DIR}/nifi-cert.pem"
pause

"${KEYTOOL_BIN}" -importcert -alias nifi-ca -file "${KEYS_DIR}/nifi-cert.pem" \
 -storetype PKCS12 -keystore "${KEYS_DIR}/nifi-truststore.p12" \
 -storepass changeit -noprompt
pause

# 5) nifi.properties (preservando defaults)
echo ">> Actualizar ${CONF_DIR}/nifi.properties (preservando defaults)"
cp -p "${CONF_DIR}/nifi.properties" "${CONF_DIR}/nifi.properties.bak_$(timestamp)" || true

# UI (bind en IP, sin HTTP )
set_prop "${CONF_DIR}/nifi.properties" "nifi.web.https.host" "${BIND_IP}"
set_prop "${CONF_DIR}/nifi.properties" "nifi.web.https.port" "${NIFI_PORT}"
set_prop "${CONF_DIR}/nifi.properties" "nifi.web.http.host" ""
set_prop "${CONF_DIR}/nifi.properties" "nifi.web.http.port" ""

# TLS
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.keystore" "${KEYS_DIR}/nifi-keystore.p12"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.keystoreType" "PKCS12"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.keystorePasswd" "changeit"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.keyPasswd" "changeit"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.truststore" "${KEYS_DIR}/nifi-truststore.p12"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.truststoreType" "PKCS12"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.truststorePasswd" "changeit"

# Repos
set_prop "${CONF_DIR}/nifi.properties" "nifi.flow.configuration.file" "${DATA_DIR}/flow.json.gz"
set_prop "${CONF_DIR}/nifi.properties" "nifi.database.directory" "${DATA_DIR}/database"
set_prop "${CONF_DIR}/nifi.properties" "nifi.flowfile.repository.directory" "${DATA_DIR}/flowfile"
set_prop "${CONF_DIR}/nifi.properties" "nifi.content.repository.directory.default" "${DATA_DIR}/content"
set_prop "${CONF_DIR}/nifi.properties" "nifi.provenance.repository.directory.default" "${DATA_DIR}/provenance"

# Seguridad SINGLE-USER (modo A)
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.user.authorizer" "single-user-authorizer"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.user.login.identity.provider" "single-user-provider"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.user.single.user.username" "${ADMIN_USER}"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.user.single.user.password" "${ADMIN_PASS}"
set_prop "${CONF_DIR}/nifi.properties" "nifi.security.allow.anonymous.authentication" "false"
pause

# 6) login-identity-providers.xml (single user)
echo ">> Escribir ${CONF_DIR}/login-identity-providers.xml (single user)"
cp -p "${CONF_DIR}/login-identity-providers.xml" "${CONF_DIR}/login-identity-providers.xml.bak_$(timestamp)" || true
cat > "${CONF_DIR}/login-identity-providers.xml" <<EOF
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<loginIdentityProviders>
  <provider>
    <identifier>single-user-provider</identifier>
    <class>org.apache.nifi.authentication.single.user.SingleUserLoginIdentityProvider</class>
    <property name="Username">${ADMIN_USER}</property>
    <property name="Password">${ADMIN_PASS}</property>
  </provider>
</loginIdentityProviders>
EOF
pause

# 7) authorizers.xml (SingleUserAuthorizer mínimo)
echo ">> Escribir ${CONF_DIR}/authorizers.xml (single-user-authorizer)"
cp -p "${CONF_DIR}/authorizers.xml" "${CONF_DIR}/authorizers.xml.bak_$(timestamp)" || true
cat > "${CONF_DIR}/authorizers.xml" <<EOF
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<authorizers>
  <authorizer>
    <identifier>single-user-authorizer</identifier>
    <class>org.apache.nifi.authorization.single.user.SingleUserAuthorizer</class>
  </authorizer>
</authorizers>
EOF
pause

# 8) bootstrap.conf: sensitive key (evita error de flow.json.gz)
echo ">> Establecer nifi.bootstrap.sensitive.key en bootstrap.conf"
BOOT="${CONF_DIR}/bootstrap.conf"
cp -p "${BOOT}" "${BOOT}.bak_$(timestamp)" || true
if grep -q '^nifi.bootstrap.sensitive.key=' "${BOOT}"; then
  sed -i "s|^nifi.bootstrap.sensitive.key=.*|nifi.bootstrap.sensitive.key=${SENSITIVE_KEY}|" "${BOOT}"
else
  echo "nifi.bootstrap.sensitive.key=${SENSITIVE_KEY}" >> "${BOOT}"
fi
pause

# 9) ulimit
echo ">> Ajustar ulimit (soft = hard) en esta sesión"
max="$(ulimit -Hn)"; ulimit -n "$max"
echo "   Hard: $(ulimit -Hn)  |  Soft (actual): $(ulimit -Sn)"
pause

# 10) Iniciar NiFi
echo ">> Iniciar NiFi"
/bin/bash -lc "${NIFI_DIR}/bin/nifi.sh start"
pause

echo ">> Últimas líneas de logs (nifi-app.log):"
tail -n 80 "${LOGS_DIR}/nifi-app.log" || true
pause

echo
echo "NiFi debería estar arriba en:"
echo "  https://${BIND_IP}:${NIFI_PORT}/nifi"
echo "  User: ${ADMIN_USER}"
echo "  Pass: ${ADMIN_PASS}"
echo
echo "El certificado incluye SAN con IP ${BIND_IP} $( [[ -n "${HOSTNAME_NIFI}" ]] && echo "y DNS ${HOSTNAME_NIFI}" )."
