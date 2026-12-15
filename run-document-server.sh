#!/bin/bash
set -o pipefail
umask 0022 # Ensure created files get 644 and dirs 755 regardless of container defaults.

# Resolve <NAME>_FILE (Docker/Kubernetes secrets) into <NAME>; an explicit <NAME> wins.
load_secret_files(){
  local name file_var file_path secret_value
  for name in DB_PWD JWT_SECRET SECURE_LINK_SECRET AMQP_URI REDIS_SERVER_PASS; do
    file_var="${name}_FILE"; file_path="${!file_var}"
    [ -n "${file_path}" ] || continue
    if [ -n "${!name}" ]; then
      echo "WARNING: ${name} is set, ${file_var} is ignored." >&2
      continue
    fi
    [ -r "${file_path}" ] || { echo "ERROR: ${file_var} '${file_path}' is not readable" >&2; exit 1; }
    secret_value=$(< "${file_path}")
    [[ -n "${secret_value//[[:space:]]/}" ]] || { echo "ERROR: ${file_var} '${file_path}' is empty" >&2; exit 1; }
    printf -v "${name}" '%s' "${secret_value}"
  done
}

# Exit when a path that root reads or writes in a directory owned by another user is a symbolic link.
refuse_symlinks(){
  local path
  for path in "$@"; do
    [ ! -L "${path}" ] || { echo "ERROR: ${path} is a symbolic link; remove it, the entrypoint does not follow links there" >&2; exit 1; }
  done
}

# Exit unless the named variable matches the pattern, because its value goes into a configuration file as is.
require_match(){ [[ "${!1}" =~ $2 ]] || { echo "ERROR: invalid $1 '${!1}'" >&2; exit 1; }; }

# Quote a value for redis.conf, which reads double-quoted strings with backslash escapes.
quote_redis_value(){
  local value=${1//\\/\\\\}
  value=${value//\"/\\\"}; value=${value//$'\n'/\\n}; value=${value//$'\r'/\\r}
  printf '"%s"' "${value}"
}

# Print true or false for a boolean setting, ignoring case and surrounding spaces; exit on any other value.
parse_bool(){
  local value=${2,,}
  value=${value#"${value%%[![:space:]]*}"}; value=${value%"${value##*[![:space:]]}"}
  case "${value}" in
    true|1|yes|on) echo true ;;
    false|0|no|off) echo false ;;
    *) echo "ERROR: $1 must be true or false, got '$2'" >&2; return 1 ;;
  esac
}

# Print a random alphanumeric string of the given length.
random_secret(){ tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "$1"; }

# Print a secret that is generated once and kept in the private data directory; the first writer wins.
persistent_secret(){
  local secret_file="${PRIVATE_DATA_DIR}/$1" temp_file="" secret
  if [ -s "${secret_file}" ]; then
    cat "${secret_file}"
    return
  fi
  secret=$(random_secret "$2")
  [ ! -e "${secret_file}" ] || [ -s "${secret_file}" ] || rm -f "${secret_file}"
  # Only the root entrypoint reads the secret, so keep it private before writing the value.
  if mkdir -p "${PRIVATE_DATA_DIR}" 2>/dev/null && temp_file=$(mktemp "${PRIVATE_DATA_DIR}/.$1.XXXXXX" 2>/dev/null) &&
     chmod 600 "${temp_file}" && printf '%s' "${secret}" > "${temp_file}"; then
    # Link atomically so a concurrent starter keeps the value that was published first.
    ln "${temp_file}" "${secret_file}" 2>/dev/null || [ -e "${secret_file}" ] || mv -n "${temp_file}" "${secret_file}"
    rm -f "${temp_file}"
    [ -s "${secret_file}" ] && { cat "${secret_file}"; return; }
  fi
  [ -z "${temp_file}" ] || rm -f "${temp_file}"
  echo "WARNING: cannot persist '$1' in ${PRIVATE_DATA_DIR}, it changes on the next start." >&2
  printf '%s' "${secret}"
}

# Succeed when the release marker can be stored, otherwise an upgrade would repeat on every start.
release_marker_writable(){
  local probe_file
  mkdir -p "${PRIVATE_DATA_DIR}" 2>/dev/null && probe_file=$(mktemp "${PRIVATE_DATA_DIR}/.marker.XXXXXX" 2>/dev/null) && rm -f "${probe_file}"
}

# Initialize all configuration variables from environment and computed defaults.
init_config(){
  load_secret_files

  # Directory structure: app, data, logs, config, services.
  APP_DIR="/var/www/${COMPANY_NAME}/documentserver"
  DATA_DIR="/var/www/${COMPANY_NAME}/Data"
  PRIVATE_DATA_DIR="${DATA_DIR}/.private"
  DS_RELEASE_DATE="${PRIVATE_DATA_DIR}/ds_release_date"
  # ds owns the Data directory, so it could plant links that the root-only secrets and release marker would follow.
  refuse_symlinks "${PRIVATE_DATA_DIR}" "${PRIVATE_DATA_DIR}/jwt_secret" "${PRIVATE_DATA_DIR}/secure_link_secret" "${DS_RELEASE_DATE}"
  LOG_DIR="/var/log/${COMPANY_NAME}"
  DS_LOG_DIR="${LOG_DIR}/documentserver"
  LIB_DIR="/var/lib/${COMPANY_NAME}"
  DS_LIB_DIR="${LIB_DIR}/documentserver"
  CONF_DIR="/etc/${COMPANY_NAME}/documentserver"
  SUPERVISOR_CONF_DIR="/etc/supervisor/conf.d"
  IS_UPGRADE="false"
  IS_FIRST_START="false"
  PLUGINS_ENABLED=${PLUGINS_ENABLED:-true}

  # Seconds to wait for each dependency before giving up; 0 waits forever.
  WAIT_TIMEOUT=${WAIT_TIMEOUT:-600}
  [[ "${WAIT_TIMEOUT}" =~ ^[0-9]+$ ]] || { echo "ERROR: WAIT_TIMEOUT must be a number of seconds" >&2; exit 1; }
  WAIT_TIMEOUT=$((10#${WAIT_TIMEOUT}))

  # Docker/data container mode.
  ONLYOFFICE_DATA_CONTAINER=${ONLYOFFICE_DATA_CONTAINER:-false}
  ONLYOFFICE_DATA_CONTAINER_HOST=${ONLYOFFICE_DATA_CONTAINER_HOST:-localhost}
  ONLYOFFICE_DATA_CONTAINER_PORT=80

  # SSL/TLS and HTTPS configuration.
  SSL_VERIFY_CLIENT=${SSL_VERIFY_CLIENT:-off}
  USE_UNAUTHORIZED_STORAGE=${USE_UNAUTHORIZED_STORAGE:-false}
  ONLYOFFICE_HTTPS_HSTS_ENABLED=${ONLYOFFICE_HTTPS_HSTS_ENABLED:-true}
  ONLYOFFICE_HTTPS_HSTS_MAXAGE=${ONLYOFFICE_HTTPS_HSTS_MAXAGE:-31536000}

  # Nginx configuration: paths and worker tuning.
  NGINX_ONLYOFFICE_PATH="${CONF_DIR}/nginx"
  NGINX_ONLYOFFICE_CONF="${NGINX_ONLYOFFICE_PATH}/ds.conf"

  NGINX_CONFIG_PATH="/etc/nginx/nginx.conf"
  NGINX_WORKER_PROCESSES=${NGINX_WORKER_PROCESSES:-1}
  NGINX_ACCESS_LOG=${NGINX_ACCESS_LOG:-true}
  local limit
  limit=$(ulimit -n); [ "$limit" = "unlimited" ] || [ "$limit" -gt 1048576 ] && limit=1048576
  NGINX_WORKER_CONNECTIONS=${NGINX_WORKER_CONNECTIONS:-$limit}
  RABBIT_CONNECTIONS=${RABBIT_CONNECTIONS:-$limit}
  require_match NGINX_WORKER_PROCESSES '^([1-9][0-9]*|auto)$'
  require_match NGINX_WORKER_CONNECTIONS '^[1-9][0-9]*$'
  require_match RABBIT_CONNECTIONS '^[1-9][0-9]*$'
  require_match ONLYOFFICE_HTTPS_HSTS_MAXAGE '^[0-9]+$'
  require_match SSL_VERIFY_CLIENT '^(on|off|optional|optional_no_ca)$'

  # JWT and WOPI/security settings.
  JWT_ENABLED=$(parse_bool JWT_ENABLED "${JWT_ENABLED:-true}") || exit 1
  [ "${JWT_ENABLED}" = "true" ] || echo 'WARNING: JWT is disabled (JWT_ENABLED=false), so anyone who can reach Document Server can open and convert documents; enable JWT and set JWT_SECRET for production use.' >&2
  [[ "${JWT_ENABLED}" == "true" && -z "${JWT_SECRET}" ]] && JWT_MESSAGE='JWT is enabled by default. A random secret is generated once and kept in the Data volume. Run the command "docker exec $(sudo docker ps -q) sudo documentserver-jwt-status" to get information about JWT.'

  if [[ "${JWT_ENABLED}" == "true" && "${JWT_SECRET}" == "secret" ]]; then
    echo 'WARNING: JWT_SECRET is set to the insecure example value "secret". Change JWT_SECRET to a strong, unique value.' >&2
  fi

  # A disabled JWT needs no persisted secret; keep a throwaway value for the config keys.
  if [[ "${JWT_ENABLED}" == "true" ]]; then
    JWT_SECRET=${JWT_SECRET:-$(persistent_secret jwt_secret 32)}
  else
    JWT_SECRET=${JWT_SECRET:-$(random_secret 32)}
  fi
  SECURE_LINK_SECRET=${SECURE_LINK_SECRET:-$(persistent_secret secure_link_secret 20)}
  JWT_HEADER=${JWT_HEADER:-Authorization}
  JWT_IN_BODY=$(parse_bool JWT_IN_BODY "${JWT_IN_BODY:-false}") || exit 1

  WOPI_ENABLED=${WOPI_ENABLED:-false}
  IP_FILTER_RULES=${IP_FILTER_RULES:-}
  ALLOW_META_IP_ADDRESS=${ALLOW_META_IP_ADDRESS:-false}
  ALLOW_PRIVATE_IP_ADDRESS=${ALLOW_PRIVATE_IP_ADDRESS:-false}

  # Feature flags and feature availability.
  WELCOME_PAGE_ENABLED=${WELCOME_PAGE_ENABLED:-true}
  GENERATE_FONTS=${GENERATE_FONTS:-true}

  local _is_commercial
  [ -n "${PRODUCT_EDITION}" ] && _is_commercial=true || _is_commercial=false
  REDIS_AVAILABLE=${_is_commercial} RABBITMQ_AVAILABLE=${_is_commercial} DB_AVAILABLE=${_is_commercial} ADMINPANEL_AVAILABLE=${_is_commercial}

  # JSON config files and CLI tool paths.
  ONLYOFFICE_DEFAULT_CONFIG=${CONF_DIR}/local.json
  ONLYOFFICE_LOG4JS_CONFIG=${CONF_DIR}/log4js/production.json
  ONLYOFFICE_EXAMPLE_CONFIG=${CONF_DIR}-example/local.json

  JSON_BIN=${APP_DIR}/npm/json
  JSON="${JSON_BIN} -q -f ${ONLYOFFICE_DEFAULT_CONFIG}"
  JSON_LOG="${JSON_BIN} -q -f ${ONLYOFFICE_LOG4JS_CONFIG}"
  JSON_EXAMPLE="${JSON_BIN} -q -f ${ONLYOFFICE_EXAMPLE_CONFIG}"

  LOCAL_SERVICES=()
  STARTED_SERVICES=()

  # Data paths for bundled services: PostgreSQL, RabbitMQ, Redis.
  PG_ROOT=/var/lib/postgresql
  PG_NAME=main
  PGDATA=${PG_ROOT}/${PG_VERSION}/${PG_NAME}
  PG_NEW_CLUSTER=false
  RABBITMQ_DATA=/var/lib/rabbitmq
  REDIS_DATA=/var/lib/redis

  # An upgrade needs a marker that differs; without a marker tables are dropped only when DS_DB_UPGRADE=true.
  DS_DB_UPGRADE=${DS_DB_UPGRADE:-false}
  RELEASE_DATE="$(stat -c="%y" "${APP_DIR}"/server/DocService/docservice | sed -r 's/=([0-9]+)-([0-9]+)-([0-9]+) ([0-9:.+ ]+)/\1-\2-\3/')"
  if [[ "${ONLYOFFICE_DATA_CONTAINER}" != "true" ]]; then
    if [[ -f ${DS_RELEASE_DATE} ]]; then
      [[ "${RELEASE_DATE}" != "$(head -n 1 "${DS_RELEASE_DATE}")" ]] && IS_UPGRADE="true"
    else
      IS_FIRST_START="true"
      [[ "${DS_DB_UPGRADE}" == "true" ]] && IS_UPGRADE="true"
    fi
    if [[ "${IS_UPGRADE}" == "true" ]] && ! release_marker_writable; then
      echo "WARNING: the release marker cannot be written to ${PRIVATE_DATA_DIR}, so the database tables are not recreated; fix the permissions of the Data volume." >&2
      IS_UPGRADE="false"
    fi
  fi
}

# Resolve SSL/TLS paths: user-supplied > company-specific > Let's Encrypt > default.
# If self-signed (subject == issuer), inject into Node.js as extra CA certificate.
init_ssl(){
  SSL_CERTIFICATES_DIR="/usr/share/ca-certificates/ds"; mkdir -p "${SSL_CERTIFICATES_DIR}"
  find "${DATA_DIR}/certs" -type f \( -iname '*.crt' -o -iname '*.pem' -o -iname '*.key' \) -exec cp -f -t "${SSL_CERTIFICATES_DIR}"/ {} + 2>/dev/null
  if find "${SSL_CERTIFICATES_DIR}" -maxdepth 1 -type f | read _; then
    find "${SSL_CERTIFICATES_DIR}" -type f \( -iname '*.crt' -o -iname '*.pem' \) -exec chmod 644 {} +
    find "${SSL_CERTIFICATES_DIR}" -type f -iname '*.key' -exec chmod 400 {} +
  fi

  CA_CERTIFICATES_PATH=${CA_CERTIFICATES_PATH:-${SSL_CERTIFICATES_DIR}/ca-certificates.pem}
  SSL_DHPARAM_PATH=${SSL_DHPARAM_PATH:-${SSL_CERTIFICATES_DIR}/dhparam.pem}

  [[ -z "$SSL_CERTIFICATE_PATH" && -f "${SSL_CERTIFICATES_DIR}/${COMPANY_NAME}.crt" ]] &&
    SSL_CERTIFICATE_PATH="${SSL_CERTIFICATES_DIR}/${COMPANY_NAME}.crt"
  SSL_CERTIFICATE_PATH="${SSL_CERTIFICATE_PATH:-${SSL_CERTIFICATES_DIR}/tls.crt}"

  [[ -z "$SSL_KEY_PATH" && -f "${SSL_CERTIFICATES_DIR}/${COMPANY_NAME}.key" ]] &&
    SSL_KEY_PATH="${SSL_CERTIFICATES_DIR}/${COMPANY_NAME}.key"
  SSL_KEY_PATH="${SSL_KEY_PATH:-${SSL_CERTIFICATES_DIR}/tls.key}"

  NODE_EXTRA_CA_CERTS=${NODE_EXTRA_CA_CERTS:-${SSL_CERTIFICATES_DIR}/extra-ca-certs.pem}
  # The paths go into the nginx and supervisor configs, where spaces, separators and quotes would change the syntax.
  local path_var
  for path_var in SSL_CERTIFICATE_PATH SSL_KEY_PATH SSL_DHPARAM_PATH CA_CERTIFICATES_PATH NODE_EXTRA_CA_CERTS; do
    require_match "${path_var}" '^[A-Za-z0-9._/@+:~-]+$'
  done
  if [[ -f ${NODE_EXTRA_CA_CERTS} ]]; then
    NODE_EXTRA_ENVIRONMENT="${NODE_EXTRA_CA_CERTS}"
  elif [[ -f ${SSL_CERTIFICATE_PATH} ]]; then
    local subj issuer
    subj=$(openssl x509 -subject -noout -in "${SSL_CERTIFICATE_PATH}" | sed 's/subject=//')
    issuer=$(openssl x509 -issuer -noout -in "${SSL_CERTIFICATE_PATH}" | sed 's/issuer=//')
    [[ "$subj" == "$issuer" ]] && NODE_EXTRA_ENVIRONMENT="${SSL_CERTIFICATE_PATH}"
  fi
  # Drop the entry added by a previous start so the line does not grow on every restart.
  sed -i "/^environment=/s|,NODE_EXTRA_CA_CERTS=[^,]*||g" "${SUPERVISOR_CONF_DIR}"/*.conf
  [[ -n "$NODE_EXTRA_ENVIRONMENT" ]] && sed -i "s|^environment=.*$|&,NODE_EXTRA_CA_CERTS=${NODE_EXTRA_ENVIRONMENT}|" "${SUPERVISOR_CONF_DIR}"/*.conf

  if [[ -n "${LETS_ENCRYPT_DOMAIN}" && -n "${LETS_ENCRYPT_MAIL}" ]]; then
    local letsencrypt_root="/etc/letsencrypt/live"
    require_match LETS_ENCRYPT_DOMAIN '^[A-Za-z0-9.-]+$'
    SSL_CERTIFICATE_PATH=${letsencrypt_root}/${LETS_ENCRYPT_DOMAIN}/fullchain.pem
    SSL_KEY_PATH=${letsencrypt_root}/${LETS_ENCRYPT_DOMAIN}/privkey.pem
  fi
}

# Create log/lib directories, set ownership and permissions for runtime files.
init_folders(){
  # Root owns the log root, where nginx (root) opens its logs; ds owns only the service directories, as the package sets them.
  mkdir -p "${DS_LOG_DIR}" "${DS_LOG_DIR}-example"
  chown root:root "${DS_LOG_DIR}"
  find "${DS_LOG_DIR}" -mindepth 1 -maxdepth 1 -type l -delete
  find "${DS_LOG_DIR}" -mindepth 1 -maxdepth 1 -name 'nginx.*' -type f -exec chown root:root {} +
  local -a service_logs=("${DS_LOG_DIR}-example/out.log")
  for f in "${SUPERVISOR_CONF_DIR}"/ds-*.conf; do
    local d="${DS_LOG_DIR}/${f##*/ds-}"; d="${d%.conf}"
    mkdir -p "$d" && service_logs+=("$d/out.log")
  done
  # Change only entries that are not owned by ds yet; find does not follow the links it meets.
  find "${DS_LOG_DIR}" -mindepth 1 ! -path "${DS_LOG_DIR}/nginx.*" \( ! -user ds -o ! -group ds \) -exec chown -h ds:ds {} +
  find "${DS_LOG_DIR}-example" \( ! -user ds -o ! -group ds \) -exec chown -h ds:ds {} +
  runuser -u ds -- touch "${service_logs[@]}"
  # Root owns the lib root as on a package install, so ds cannot swap the directories below it for links that root would follow.
  mkdir -p "${DS_LIB_DIR}" "${DS_LIB_DIR}-example"
  chown root:root "${LIB_DIR}"
  # Change only entries that are not owned by ds yet instead of rewriting the whole document cache.
  find "${LIB_DIR}" -mindepth 1 \( ! -user ds -o ! -group ds \) -exec chown -h ds:ds {} +
  runuser -u ds -- mkdir -p "${DS_LIB_DIR}/App_Data/cache/files" "${DS_LIB_DIR}/App_Data/docbuilder" "${DS_LIB_DIR}-example/files"

  # Normalize only directories whose mode is not 755 yet (setgid kept); files keep their modes.
  find "${DS_LOG_DIR}" "${DS_LOG_DIR}-example" "${LIB_DIR}" -type d ! -perm 755 ! -perm 2755 -exec chmod 755 {} +

  # Bug 75324: runtime.json may be owned by root after volume mount; find skips planted links, and only ds reads the admin password hash in it.
  local ai_config="${DATA_DIR}/runtime.json"
  [ -e "${ai_config}" ] && find "${ai_config}" -maxdepth 0 -type f -links 1 -exec chown ds:ds {} + -exec chmod 600 {} +
}

# Run a process in the background, tracking its PID for clean_exit.
start_process() {
  "$@" &
  CHILD=$!; wait "$CHILD"; CHILD="";
}

# A container restart keeps /var/run, and a stale pid of a reused number makes the init scripts skip starting the service.
remove_stale_pid_files() {
  rm -f /var/run/supervisord.pid /var/run/crond.pid /var/run/nginx.pid
}

# Graceful shutdown: terminate tracked child, run prepare4shutdown if needed.
clean_exit() {
  GRACEFUL_EXIT=true
  [[ -z "$CHILD" ]] || kill -s SIGTERM "$CHILD" 2>/dev/null
  if [ "${ONLYOFFICE_DATA_CONTAINER}" == "false" ] && [ "${ONLYOFFICE_DATA_CONTAINER_HOST}" == "localhost" ]; then
    # Docker kills the container when its stop timeout ends, and the saves still running are lost.
    echo "Stop requested; saving the open documents needs a stop timeout of at least 60 seconds (docker stop -t, stop_grace_period)"
    /usr/bin/documentserver-prepare4shutdown
  fi
  exit
}

# Stop the background jobs and the local services that this script has already started.
stop_started_services(){
  local index
  local -a started=("${LOCAL_SERVICES[@]}" "${STARTED_SERVICES[@]}")
  [[ -z "$CHILD" ]] || kill -s SIGTERM "$CHILD" 2>/dev/null
  jobs -p | xargs -r kill 2>/dev/null
  for (( index=${#started[@]}-1; index>=0; index-- )); do service "${started[index]}" stop; done
}

# On an abnormal exit stop what is already running; the graceful signal path and the exit status stay unchanged.
cleanup_on_exit(){
  local status=$?
  trap - EXIT
  [ "${status}" -eq 0 ] || [ "${GRACEFUL_EXIT}" = "true" ] || stop_started_services
}

# Parse an AMQP URL of the form: scheme://[user[:pass]@]host[:port][/vhost]
# Sets AMQP_SERVER_{PROTO,HOST,USER,PASS,PORT} as side-effects.
parse_rabbitmq_url(){
  local amqp=$1
  # Groups: 1=proto  3=user  5=pass  6=host  8=port
  local re='^([a-z+]+)://(([^:@]+)(:([^@]*))?@)?([^/:]+)(:([0-9]+))?'
  [[ -z "$amqp" ]] && { echo "ERROR: empty AMQP URL" >&2; return 1; }
  # The URL may hold a password, so the error shows only the expected form.
  [[ $amqp =~ $re ]] || { echo "ERROR: invalid AMQP_URI, expected scheme://[user[:password]@]host[:port][/vhost]" >&2; return 1; }

  AMQP_SERVER_PROTO="${BASH_REMATCH[1]}"
  AMQP_SERVER_USER="${BASH_REMATCH[3]}"
  AMQP_SERVER_PASS="${BASH_REMATCH[5]}"
  AMQP_SERVER_HOST="${BASH_REMATCH[6]}"
  AMQP_SERVER_PORT="${BASH_REMATCH[8]:-5672}"
}

# Warn if a deprecated environment variable is still set by the user.
deprecated_var() { [[ -n ${!1} ]] && echo "Variable $1 is deprecated. Use $2 instead."; }

# Resolve all service connection settings from env or local.json defaults.
read_setting(){
  METRICS_ENABLED="${METRICS_ENABLED:-false}"
  METRICS_HOST="${METRICS_HOST:-localhost}"
  METRICS_PORT="${METRICS_PORT:-8125}"
  METRICS_PREFIX="${METRICS_PREFIX:-ds.}"
  MSSQL_TLS_ARGS=(-C)
  case "${DB_TLS_MODE,,}" in
    ""|"disable"|"require")    DB_TLS_REJECT_UNAUTHORIZED=false ;;
    "verify-ca"|"verify-full") DB_TLS_REJECT_UNAUTHORIZED=true ;;
    *) echo "ERROR: unsupported DB_TLS_MODE '${DB_TLS_MODE}'"; exit 1 ;;
  esac
  case "${REDIS_TLS_MODE,,}" in
    ""|"disable"|"require") REDIS_TLS_REJECT_UNAUTHORIZED=false ;;
    "verify-full")          REDIS_TLS_REJECT_UNAUTHORIZED=true ;;
    *) echo "ERROR: unsupported REDIS_TLS_MODE '${REDIS_TLS_MODE}'"; exit 1 ;;
  esac
  case "${AMQP_TLS_MODE,,}" in
    ""|"disable"|"require") AMQP_TLS_REJECT_UNAUTHORIZED=false ;;
    "verify-full")          AMQP_TLS_REJECT_UNAUTHORIZED=true ;;
    *) echo "ERROR: unsupported AMQP_TLS_MODE '${AMQP_TLS_MODE}'"; exit 1 ;;
  esac

  if [ "${DB_AVAILABLE}" = "true" ]; then
    deprecated_var POSTGRESQL_SERVER_HOST DB_HOST
    deprecated_var POSTGRESQL_SERVER_PORT DB_PORT
    deprecated_var POSTGRESQL_SERVER_DB_NAME DB_NAME
    deprecated_var POSTGRESQL_SERVER_USER DB_USER
    deprecated_var POSTGRESQL_SERVER_PASS DB_PWD
    DB_HOST=${DB_HOST:-${POSTGRESQL_SERVER_HOST:-$(${JSON} services.CoAuthoring.sql.dbHost)}}
    DB_TYPE=${DB_TYPE:-$(${JSON} services.CoAuthoring.sql.type)}
    declare -A _db_ports=([postgres]=5432 [mariadb]=3306 [mysql]=3306 [dameng]=5236 [mssql]=1433 [oracle]=1521)
    if [[ -n "$DB_TYPE" && -n "${_db_ports[$DB_TYPE]+x}" ]]; then
      DB_PORT=${DB_PORT:-${_db_ports[$DB_TYPE]}}
    elif [[ -z "$DB_TYPE" ]]; then
      DB_PORT=${DB_PORT:-${POSTGRESQL_SERVER_PORT:-$(${JSON} services.CoAuthoring.sql.dbPort)}}
    else
      echo "ERROR: unknown database type"; exit 1
    fi
    DB_NAME=${DB_NAME:-${POSTGRESQL_SERVER_DB_NAME:-$(${JSON} services.CoAuthoring.sql.dbName)}}
    DB_USER=${DB_USER:-${POSTGRESQL_SERVER_USER:-$(${JSON} services.CoAuthoring.sql.dbUser)}}
    DB_PWD=${DB_PWD:-${DB_PASSWORD:-${POSTGRESQL_SERVER_PASS:-$(${JSON} services.CoAuthoring.sql.dbPass)}}}
    if [ "${DB_TYPE}" = "postgres" ] && [ "${DB_HOST}" != "localhost" ] && [ -n "${DB_TLS_MODE}" ]; then
      export PGSSLMODE="${DB_TLS_MODE}"
      [ -n "${TLS_CA_CERT}" ] && export PGSSLROOTCERT="${TLS_CA_CERT}"
      [ -n "${TLS_CERT}" ] && export PGSSLCERT="${TLS_CERT}"
      [ -n "${TLS_KEY}" ] && export PGSSLKEY="${TLS_KEY}"
    fi
    if [ "${DB_TYPE}" = "mariadb" ] || [ "${DB_TYPE}" = "mysql" ]; then
      declare -A _mysql_ssl_modes=([disable]=DISABLED [require]=REQUIRED [verify-ca]=VERIFY_CA [verify-full]=VERIFY_IDENTITY)
      MYSQL_TLS_ARGS=()
      if [ -n "${DB_TLS_MODE}" ]; then
        [ -n "${_mysql_ssl_modes[${DB_TLS_MODE,,}]}" ] && MYSQL_TLS_ARGS+=("--ssl-mode=${_mysql_ssl_modes[${DB_TLS_MODE,,}]}")
        [ -n "${TLS_CA_CERT}" ] && MYSQL_TLS_ARGS+=("--ssl-ca=${TLS_CA_CERT}")
        [ -n "${TLS_CERT}" ] && MYSQL_TLS_ARGS+=("--ssl-cert=${TLS_CERT}")
        [ -n "${TLS_KEY}" ] && MYSQL_TLS_ARGS+=("--ssl-key=${TLS_KEY}")
      fi
    fi
    if [ "${DB_TYPE}" = "mssql" ]; then
      case "${DB_TLS_MODE,,}" in
        "verify-ca"|"verify-full")
          MSSQL_TLS_ARGS=()
          ;;
      esac
    fi
  fi

  if [ "${RABBITMQ_AVAILABLE}" = "true" ]; then
    deprecated_var RABBITMQ_SERVER_URL AMQP_URI
    deprecated_var AMQP_SERVER_URL AMQP_URI
    deprecated_var AMQP_SERVER_TYPE AMQP_TYPE
    RABBITMQ_SERVER_URL=${RABBITMQ_SERVER_URL:-$(${JSON} rabbitmq.url)}
    AMQP_URI=${AMQP_URI:-${AMQP_SERVER_URL:-${RABBITMQ_SERVER_URL}}}
    AMQP_TYPE=${AMQP_TYPE:-${AMQP_SERVER_TYPE:-rabbitmq}}
    parse_rabbitmq_url "${AMQP_URI}" || exit 1
  fi

  if [ "${REDIS_AVAILABLE}" = "true" ]; then
    REDIS_SERVER_HOST=${REDIS_SERVER_HOST:-$(${JSON} services.CoAuthoring.redis.host)}
    REDIS_SERVER_PORT=${REDIS_SERVER_PORT:-6379}
  fi
}

set_json_tls_file(){
  if [ -n "$1" ]; then
    if [ ! -r "$1" ]; then
      echo "ERROR: $2 '$1' is not readable"
      exit 1
    fi
    TLS_FILE_VALUE="$(cat "$1")" ${JSON} -I -e "$3"
  fi
}

set_json_tls_files(){
  set_json_tls_file "${TLS_CA_CERT}" "$1 TLS CA certificate file" "$2"
  set_json_tls_file "${TLS_CERT}" "$1 TLS client certificate file" "$3"
  set_json_tls_file "${TLS_KEY}" "$1 TLS client private key file" "$4"
}

set_json_tls_options(){
  local reject_unauthorized=$1 service=$2 options=$3 ca_value=$4
  ${JSON} -I -e "${options} ||= {}; ${options}.rejectUnauthorized = ${reject_unauthorized}"
  set_json_tls_files "${service}" \
    "${options}.ca = ${ca_value}" \
    "${options}.cert = process.env.TLS_FILE_VALUE" \
    "${options}.key = process.env.TLS_FILE_VALUE"
}


# Block until a TCP connection to host:port succeeds; exit with an error after WAIT_TIMEOUT seconds.
waiting_for_connection(){
  local deadline=$(( SECONDS + 10#${WAIT_TIMEOUT} ))
  until nc -z -w 3 "$1" "$2"; do
    if (( 10#${WAIT_TIMEOUT} > 0 && SECONDS >= deadline )); then
      >&2 echo "ERROR: $1:$2 is not reachable after ${WAIT_TIMEOUT} seconds"
      exit 1
    fi
    >&2 echo "Waiting for $1:$2..."; sleep 1
  done
}

# Run sqlcmd against the MSSQL server with the connection settings of the script.
mssql_sqlcmd(){
  [ -n "${DB_PWD}" ] && local -x SQLCMDPASSWORD="${DB_PWD}"
  /opt/mssql-tools18/bin/sqlcmd -S "${DB_HOST},${DB_PORT}" -U "${DB_USER}" "${MSSQL_TLS_ARGS[@]}" "$@"
}

# Run a command every second until it succeeds; at the deadline (0 waits forever) print its last output to stderr and return 1.
retry_until(){
  local deadline=$1 progress=$2 last_output
  shift 2
  until last_output=$("$@" 2>&1); do
    if (( deadline > 0 && SECONDS >= deadline )); then
      [ -z "${last_output}" ] || >&2 echo "${last_output}"
      return 1
    fi
    [ -z "${progress}" ] || >&2 echo "${progress}"
    sleep 1
  done
}

# Block until the given login probe succeeds, because MSSQL and Oracle open the port before they accept logins; exit after WAIT_TIMEOUT seconds.
waiting_for_db_login(){
  local deadline=0
  (( 10#${WAIT_TIMEOUT} > 0 )) && deadline=$(( SECONDS + 10#${WAIT_TIMEOUT} ))
  retry_until "${deadline}" "Waiting for a login to ${DB_HOST}:${DB_PORT}..." "$@" && return
  >&2 echo "ERROR: cannot log in to ${DB_HOST}:${DB_PORT} as ${DB_USER} after ${WAIT_TIMEOUT} seconds"
  exit 1
}

# Retry a command every second for a fixed 120 seconds, independent of WAIT_TIMEOUT, and print its last output when it gives up.
retry_for_two_minutes(){ retry_until $(( SECONDS + 120 )) "" "$@"; }

# Pass the credentials to sqlplus on stdin to keep them out of the process list; SET DEFINE OFF keeps an & in the password literal.
oracle_sqlplus(){
  { echo "SET DEFINE OFF"; printf 'CONNECT %s/"%s"@//%s:%s/%s\n' "${DB_USER}" "${DB_PWD//\"/\"\"}" "${DB_HOST}" "${DB_PORT}" "${DB_NAME}"; cat; } | sqlplus -s /nolog
}

# Succeed when Oracle answers a query; print the sqlplus output otherwise.
oracle_ready(){
  local output
  output=$(printf '%s\n' "SET HEADING OFF FEEDBACK OFF PAGESIZE 0" "SELECT 1 FROM dual;" "exit" | oracle_sqlplus 2>&1)
  [[ "$(tr -d '[:space:]' <<< "${output}")" == "1" ]] || { echo "${output}"; return 1; }
}

# Wait for the database TCP port, then for a working login on MSSQL and Oracle.
waiting_for_db(){
  waiting_for_connection "$DB_HOST" "$DB_PORT"
  case "$DB_TYPE" in
    mssql) waiting_for_db_login mssql_sqlcmd -b -Q "SELECT 1" ;;
    oracle) waiting_for_db_login oracle_ready ;;
  esac
}

# Write StatsD metrics config to local.json and toggle supervisor autostart.
update_statsd_settings(){
  METRICS_ENABLED="${METRICS_ENABLED}" METRICS_HOST="${METRICS_HOST}" \
  METRICS_PORT="${METRICS_PORT}" METRICS_PREFIX="${METRICS_PREFIX}" \
  ${JSON} -I -e "this.statsd = this.statsd || {}; \
    this.statsd.useMetrics = process.env.METRICS_ENABLED; \
    this.statsd.host = process.env.METRICS_HOST; \
    this.statsd.port = process.env.METRICS_PORT; \
    this.statsd.prefix = process.env.METRICS_PREFIX"
  sed -i -E "s/(autostart|autorestart)=.*$/\1=${METRICS_ENABLED}/g" "${SUPERVISOR_CONF_DIR}"/ds-metrics.conf
}

# Write database connection parameters to local.json.
update_db_settings(){
  DB_TYPE="${DB_TYPE}" DB_HOST="${DB_HOST}" DB_PORT="${DB_PORT}" \
  DB_NAME="${DB_NAME}" DB_USER="${DB_USER}" DB_PWD="${DB_PWD}" \
  ${JSON} -I -e "this.services.CoAuthoring.sql.type = process.env.DB_TYPE; \
    this.services.CoAuthoring.sql.dbHost = process.env.DB_HOST; \
    this.services.CoAuthoring.sql.dbPort = process.env.DB_PORT; \
    this.services.CoAuthoring.sql.dbName = process.env.DB_NAME; \
    this.services.CoAuthoring.sql.dbUser = process.env.DB_USER; \
    this.services.CoAuthoring.sql.dbPass = process.env.DB_PWD"

  if [ -n "${DB_TLS_MODE}" ]; then
    case "${DB_TYPE}" in
      "postgres")
        SQL_TLS_OPTIONS="this.services.CoAuthoring.sql.pgPoolExtraOptions"
        ;;
      "mariadb"|"mysql")
        SQL_TLS_OPTIONS="this.services.CoAuthoring.sql.mysqlExtraOptions"
        ;;
      "mssql")
        ;;
      *)
        echo "ERROR: database TLS settings are not supported for '${DB_TYPE}'"
        exit 1
        ;;
    esac

    if [ "${DB_TLS_MODE,,}" = "disable" ]; then
      if [ "${DB_TYPE}" = "mssql" ]; then
        ${JSON} -I -e "this.services.CoAuthoring.sql.msSqlExtraOptions ||= {}; this.services.CoAuthoring.sql.msSqlExtraOptions.options ||= {}; this.services.CoAuthoring.sql.msSqlExtraOptions.options.encrypt = false; this.services.CoAuthoring.sql.msSqlExtraOptions.options.trustServerCertificate = true; delete this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails"
      else
        ${JSON} -I -e "if (${SQL_TLS_OPTIONS}) delete ${SQL_TLS_OPTIONS}.ssl"
      fi
    else
      if [ "${DB_TYPE}" = "mssql" ]; then
        ${JSON} -I -e "this.services.CoAuthoring.sql.msSqlExtraOptions ||= {}; \
          this.services.CoAuthoring.sql.msSqlExtraOptions.options ||= {}; \
          this.services.CoAuthoring.sql.msSqlExtraOptions.options.encrypt = true; \
          this.services.CoAuthoring.sql.msSqlExtraOptions.options.trustServerCertificate = $([ "${DB_TLS_REJECT_UNAUTHORIZED}" = "true" ] && echo false || echo true)"
        set_json_tls_files "database" \
          "this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails ||= {}; this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails.ca = process.env.TLS_FILE_VALUE" \
          "this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails ||= {}; this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails.cert = process.env.TLS_FILE_VALUE" \
          "this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails ||= {}; this.services.CoAuthoring.sql.msSqlExtraOptions.options.cryptoCredentialsDetails.key = process.env.TLS_FILE_VALUE"
      else
        ${JSON} -I -e "${SQL_TLS_OPTIONS} ||= {}"
        set_json_tls_options "${DB_TLS_REJECT_UNAUTHORIZED}" "database" "${SQL_TLS_OPTIONS}.ssl" "process.env.TLS_FILE_VALUE"
      fi
    fi
  fi
}

# Write AMQP/RabbitMQ or ActiveMQ connection config to local.json.
update_rabbitmq_setting(){
  if [ "${AMQP_TYPE}" == "rabbitmq" ]; then
    ${JSON} -I -e "this.queue = this.queue || {}; \
      this.queue.type = 'rabbitmq'"

    if [ -n "${AMQP_TLS_MODE}" ]; then
      if [ "${AMQP_TLS_MODE,,}" = "disable" ]; then
        AMQP_URI=${AMQP_URI/amqps:\/\//amqp://}
        ${JSON} -I -e "this.rabbitmq.socketOptions = {}"
      else
        AMQP_URI=${AMQP_URI/amqp:\/\//amqps://}
        set_json_tls_options "${AMQP_TLS_REJECT_UNAUTHORIZED}" "AMQP" "this.rabbitmq.socketOptions" "[process.env.TLS_FILE_VALUE]"
      fi
    fi

    AMQP_URI="${AMQP_URI}" ${JSON} -I -e "this.rabbitmq.url = process.env.AMQP_URI"
  fi

  if [ "${AMQP_TYPE}" == "activemq" ]; then
    local transport_expr="delete this.activemq.connectOptions.transport"
    [[ "${AMQP_SERVER_PROTO}" == amqp+ssl || "${AMQP_SERVER_PROTO}" == amqps ]] &&
      transport_expr="this.activemq.connectOptions.transport = 'tls'"

    # Empty optional values resolve to a delete, non-empty values are assigned.
    AMQP_SERVER_HOST="${AMQP_SERVER_HOST}" AMQP_SERVER_PORT="${AMQP_SERVER_PORT}" \
    AMQP_SERVER_USER="${AMQP_SERVER_USER}" AMQP_SERVER_PASS="${AMQP_SERVER_PASS}" \
    ${JSON} -I -e "this.queue = this.queue || {}; \
      this.queue.type = 'activemq'; \
      this.activemq = this.activemq || {}; \
      this.activemq.connectOptions = this.activemq.connectOptions || {}; \
      var co = this.activemq.connectOptions; \
      co.host = process.env.AMQP_SERVER_HOST; \
      process.env.AMQP_SERVER_PORT ? (co.port = process.env.AMQP_SERVER_PORT) : (delete co.port); \
      process.env.AMQP_SERVER_USER ? (co.username = process.env.AMQP_SERVER_USER) : (delete co.username); \
      process.env.AMQP_SERVER_PASS ? (co.password = process.env.AMQP_SERVER_PASS) : (delete co.password); \
      ${transport_expr}"

    if [ -n "${AMQP_TLS_MODE}" ]; then
      if [ "${AMQP_TLS_MODE,,}" = "disable" ]; then
        ${JSON} -I -e "delete this.activemq.connectOptions.transport; \
          delete this.activemq.connectOptions.rejectUnauthorized; \
          delete this.activemq.connectOptions.ca; \
          delete this.activemq.connectOptions.cert; \
          delete this.activemq.connectOptions.key"
      else
        ${JSON} -I -e "this.activemq.connectOptions.transport = 'tls'"
        set_json_tls_options "${AMQP_TLS_REJECT_UNAUTHORIZED}" "AMQP" "this.activemq.connectOptions" "process.env.TLS_FILE_VALUE"
      fi
    fi
  fi
}

# Write Redis host, port, and auth options to local.json.
update_redis_settings(){
  REDIS_SERVER_HOST="${REDIS_SERVER_HOST}" REDIS_SERVER_PORT="${REDIS_SERVER_PORT}" \
  REDIS_SERVER_USER="${REDIS_SERVER_USER}" REDIS_SERVER_PASS="${REDIS_SERVER_PASS}" \
  REDIS_SERVER_DB="${REDIS_SERVER_DB}" \
  ${JSON} -I -e "this.services.CoAuthoring.redis = this.services.CoAuthoring.redis || {}; \
    this.services.CoAuthoring.redis.host = process.env.REDIS_SERVER_HOST; \
    this.services.CoAuthoring.redis.port = process.env.REDIS_SERVER_PORT; \
    var options = this.services.CoAuthoring.redis.options = {}; \
    if (process.env.REDIS_SERVER_USER) options.username = process.env.REDIS_SERVER_USER; \
    if (process.env.REDIS_SERVER_PASS) options.password = process.env.REDIS_SERVER_PASS; \
    if (process.env.REDIS_SERVER_DB) options.database = process.env.REDIS_SERVER_DB"

  if [ -n "${REDIS_TLS_MODE}" ]; then
    if [ "${REDIS_SERVER_HOST}" = "localhost" ] || [ "${REDIS_TLS_MODE,,}" = "disable" ]; then
      ${JSON} -I -e "if(this.services.CoAuthoring.redis.options) delete this.services.CoAuthoring.redis.options.socket; \
        if(this.services.CoAuthoring.redis.iooptions) delete this.services.CoAuthoring.redis.iooptions.tls; \
        if(this.services.CoAuthoring.redis.iooptionsClusterOptions) delete this.services.CoAuthoring.redis.iooptionsClusterOptions.tls"
    else
      ${JSON} -I -e "this.services.CoAuthoring.redis.options ||= {}; \
        this.services.CoAuthoring.redis.options.socket ||= {}; \
        this.services.CoAuthoring.redis.options.socket.tls = true; \
        this.services.CoAuthoring.redis.options.socket.rejectUnauthorized = ${REDIS_TLS_REJECT_UNAUTHORIZED}; \
        this.services.CoAuthoring.redis.iooptions ||= {}; \
        this.services.CoAuthoring.redis.iooptions.tls ||= {}; \
        this.services.CoAuthoring.redis.iooptions.tls.rejectUnauthorized = ${REDIS_TLS_REJECT_UNAUTHORIZED}; \
        this.services.CoAuthoring.redis.iooptionsClusterOptions ||= {}; \
        this.services.CoAuthoring.redis.iooptionsClusterOptions.tls ||= {}; \
        this.services.CoAuthoring.redis.iooptionsClusterOptions.tls.rejectUnauthorized = ${REDIS_TLS_REJECT_UNAUTHORIZED}"
      set_json_tls_files "Redis" \
        "this.services.CoAuthoring.redis.options.socket.ca = process.env.TLS_FILE_VALUE; this.services.CoAuthoring.redis.iooptions.tls.ca = process.env.TLS_FILE_VALUE; this.services.CoAuthoring.redis.iooptionsClusterOptions.tls.ca = process.env.TLS_FILE_VALUE" \
        "this.services.CoAuthoring.redis.options.socket.cert = process.env.TLS_FILE_VALUE; this.services.CoAuthoring.redis.iooptions.tls.cert = process.env.TLS_FILE_VALUE; this.services.CoAuthoring.redis.iooptionsClusterOptions.tls.cert = process.env.TLS_FILE_VALUE" \
        "this.services.CoAuthoring.redis.options.socket.key = process.env.TLS_FILE_VALUE; this.services.CoAuthoring.redis.iooptions.tls.key = process.env.TLS_FILE_VALUE; this.services.CoAuthoring.redis.iooptionsClusterOptions.tls.key = process.env.TLS_FILE_VALUE"
    fi
  fi
}

update_ipfilter_rules(){
  [ -z "${IP_FILTER_RULES}" ] && return

  local -a rules
  local rule action address extra
  IFS=';' read -ra rules <<< "${IP_FILTER_RULES}"

  for rule in "${rules[@]}"; do
    read -r action address extra <<< "${rule}"

    case "${action,,}" in
      allow|deny) ;;
      *) action= ;;
    esac

    if [ -z "${action}" ] || [ -z "${address}" ] || [ -n "${extra}" ] || [[ "${address}" == */* ]]; then
      echo 'ERROR: invalid IP_FILTER_RULES. Expected format: allow <address>; deny <address>' >&2
      exit 1
    fi
  done

  ${JSON} -I -e "this.services.CoAuthoring.ipfilter ||= {}; this.services.CoAuthoring.ipfilter.rules = []" || exit 1

  for rule in "${rules[@]}"; do
    read -r action address <<< "${rule}"
    [ "${address,,}" = "all" ] && address='*'
    [ "${action,,}" = "allow" ] && action=true || action=false

    IP_FILTER_ADDRESS="${address}" IP_FILTER_ALLOWED="${action}" \
      ${JSON} -I -e "this.services.CoAuthoring.ipfilter.rules.push({ address: process.env.IP_FILTER_ADDRESS, allowed: process.env.IP_FILTER_ALLOWED === 'true' })" || exit 1
  done
}

# Write JWT tokens, WOPI keys, and request-filtering-agent settings to local.json.
update_ds_settings(){
  JWT_ENABLED="${JWT_ENABLED}" JWT_SECRET="${JWT_SECRET}" \
  JWT_HEADER="${JWT_HEADER}" JWT_IN_BODY="${JWT_IN_BODY}" \
  ${JSON} -I -e "this.services ||= {}; this.services.CoAuthoring ||= {}; \
    this.services.CoAuthoring.token ||= {}; this.services.CoAuthoring.token.enable ||= {}; this.services.CoAuthoring.token.enable.request ||= {}; \
    this.services.CoAuthoring.token.inbox ||= {}; this.services.CoAuthoring.token.outbox ||= {}; this.services.CoAuthoring.secret ||= {}; \
    ['inbox', 'outbox', 'session'].forEach(name => { this.services.CoAuthoring.secret[name] ||= {}; }); \
    this.services.CoAuthoring.token.enable.browser = JSON.parse(process.env.JWT_ENABLED); \
    this.services.CoAuthoring.token.enable.request.inbox = JSON.parse(process.env.JWT_ENABLED); \
    this.services.CoAuthoring.token.enable.request.outbox = JSON.parse(process.env.JWT_ENABLED); \
    this.services.CoAuthoring.secret.inbox.string = process.env.JWT_SECRET; \
    this.services.CoAuthoring.secret.outbox.string = process.env.JWT_SECRET; \
    this.services.CoAuthoring.secret.session.string = process.env.JWT_SECRET; \
    delete this.services.CoAuthoring.secret.browser; \
    this.services.CoAuthoring.token.inbox.header = process.env.JWT_HEADER; \
    this.services.CoAuthoring.token.outbox.header = process.env.JWT_HEADER; \
    this.services.CoAuthoring.token.inbox.inBody = JSON.parse(process.env.JWT_IN_BODY); \
    this.services.CoAuthoring.token.outbox.inBody = JSON.parse(process.env.JWT_IN_BODY)" ||
    { echo "ERROR: cannot write the JWT settings to ${ONLYOFFICE_DEFAULT_CONFIG}" >&2; exit 1; }

  if [ -f "${ONLYOFFICE_EXAMPLE_CONFIG}" ]; then
    JWT_ENABLED="${JWT_ENABLED}" JWT_SECRET="${JWT_SECRET}" JWT_HEADER="${JWT_HEADER}" \
    ${JSON_EXAMPLE} -I -e "this.server ||= {}; this.server.token ||= {}; \
      this.server.token.enable = JSON.parse(process.env.JWT_ENABLED); \
      this.server.token.secret = process.env.JWT_SECRET; \
      this.server.token.authorizationHeader = process.env.JWT_HEADER" ||
      { echo "ERROR: cannot write the JWT settings to ${ONLYOFFICE_EXAMPLE_CONFIG}" >&2; exit 1; }
  fi

  if [ "${USE_UNAUTHORIZED_STORAGE}" == "true" ]; then
    ${JSON} -I -e "this.services.CoAuthoring.requestDefaults = this.services.CoAuthoring.requestDefaults || {}; \
      if(this.services.CoAuthoring.requestDefaults.rejectUnauthorized===undefined)this.services.CoAuthoring.requestDefaults.rejectUnauthorized=false"
  fi

  WOPI_PRIVATE_KEY="${DATA_DIR}/wopi_private.key"
  WOPI_PUBLIC_KEY="${DATA_DIR}/wopi_public.key"
  refuse_symlinks "${WOPI_PRIVATE_KEY}" "${WOPI_PUBLIC_KEY}"

  [ ! -f "${WOPI_PRIVATE_KEY}" ] && echo -n "Generating WOPI private key..." && openssl genpkey -algorithm RSA -outform PEM -out "${WOPI_PRIVATE_KEY}" >/dev/null 2>&1 && echo "Done"
  [ ! -f "${WOPI_PUBLIC_KEY}" ] && echo -n "Generating WOPI public key..." && openssl rsa -RSAPublicKey_out -in "${WOPI_PRIVATE_KEY}" -outform "MS PUBLICKEYBLOB" -out "${WOPI_PUBLIC_KEY}" >/dev/null 2>&1 && echo "Done"
  WOPI_MODULUS=$(openssl rsa -pubin -inform "MS PUBLICKEYBLOB" -modulus -noout -in "${WOPI_PUBLIC_KEY}" | sed 's/Modulus=//' | xxd -r -p | openssl base64 -A)
  WOPI_EXPONENT=$(openssl rsa -pubin -inform "MS PUBLICKEYBLOB" -text -noout -in "${WOPI_PUBLIC_KEY}" | grep -oP '(?<=Exponent: )\d+')
  local wopi_private_key wopi_public_key
  # Preserve PEM line breaks verbatim; json handles string escaping.
  IFS= read -r -d '' wopi_private_key < "${WOPI_PRIVATE_KEY}" || true
  wopi_public_key=$(openssl base64 -in "${WOPI_PUBLIC_KEY}" -A)

  WOPI_ENABLED="${WOPI_ENABLED}" WOPI_PRIVATE_KEY_VALUE="${wopi_private_key}" \
  WOPI_PUBLIC_KEY_VALUE="${wopi_public_key}" WOPI_MODULUS="${WOPI_MODULUS}" WOPI_EXPONENT="${WOPI_EXPONENT}" \
  ${JSON} -I -e "this.wopi = this.wopi || {}; \
    this.wopi.enable = JSON.parse(process.env.WOPI_ENABLED); \
    this.wopi.privateKey = process.env.WOPI_PRIVATE_KEY_VALUE; \
    this.wopi.privateKeyOld = process.env.WOPI_PRIVATE_KEY_VALUE; \
    this.wopi.publicKey = process.env.WOPI_PUBLIC_KEY_VALUE; \
    this.wopi.publicKeyOld = process.env.WOPI_PUBLIC_KEY_VALUE; \
    this.wopi.modulus = process.env.WOPI_MODULUS; \
    this.wopi.modulusOld = process.env.WOPI_MODULUS; \
    this.wopi.exponent = JSON.parse(process.env.WOPI_EXPONENT); \
    this.wopi.exponentOld = JSON.parse(process.env.WOPI_EXPONENT)"

  if [ "${ALLOW_META_IP_ADDRESS}" = "true" ] || [ "${ALLOW_PRIVATE_IP_ADDRESS}" = "true" ]; then
    local rfa_expr="this.services.CoAuthoring['request-filtering-agent'] = this.services.CoAuthoring['request-filtering-agent'] || {};"
    [ "${ALLOW_META_IP_ADDRESS}" = "true" ] && rfa_expr+=" this.services.CoAuthoring['request-filtering-agent'].allowMetaIPAddress = true;"
    [ "${ALLOW_PRIVATE_IP_ADDRESS}" = "true" ] && rfa_expr+=" this.services.CoAuthoring['request-filtering-agent'].allowPrivateIPAddress = true;"
    ${JSON} -I -e "${rfa_expr}"
  fi

  DS_LOG_LEVEL="${DS_LOG_LEVEL:-$(${JSON_LOG} categories.default.level)}" \
  ${JSON_LOG} -I -e "this.categories.default.level = process.env.DS_LOG_LEVEL"
}

# In a standalone container nginx is the only client of docservice and the admin panel, so they listen on loopback only.
bind_services_to_loopback(){
  local upstreams="${NGINX_ONLYOFFICE_PATH}/includes/http-common.conf"
  # Older packages point the upstreams at localhost, which can also resolve to ::1.
  [ -f "${upstreams}" ] && sed -i -E 's/^([[:space:]]*server[[:space:]]+)localhost:/\1127.0.0.1:/' "${upstreams}"
  if ! grep -Eq '^[[:space:]]*server[[:space:]]+127\.0\.0\.1:8000[[:space:];]' "${upstreams}" 2>/dev/null; then
    echo "WARNING: the docservice upstream in ${upstreams} is not 127.0.0.1:8000, so docservice keeps listening on all interfaces." >&2
    return 0
  fi
  ${JSON} -I -e "this.services ||= {}; this.services.CoAuthoring ||= {}; this.services.CoAuthoring.server ||= {}; this.services.CoAuthoring.server.host = '127.0.0.1'" || exit 1
  if ${ADMINPANEL_AVAILABLE}; then
    ${JSON} -I -e "this.adminPanel ||= {}; this.adminPanel.host = '127.0.0.1'" || exit 1
  fi
}

# The image ships no JWT secret, so a container that only uses the configuration of the data container needs its /etc volume.
check_shared_jwt_secret(){
  [ "$(${JSON} services.CoAuthoring.token.enable.request.inbox)" != "false" ] || return 0
  [ -n "$(${JSON} services.CoAuthoring.secret.inbox.string)" ] && return 0
  echo "ERROR: JWT is enabled, but ${ONLYOFFICE_DEFAULT_CONFIG} has no JWT secret; mount /etc/${COMPANY_NAME} of the data container (volumes_from) into this container." >&2
  exit 1
}

# Make the ssl-cert snakeoil pair of the bundled PostgreSQL once per container; the marker, written only after success, never comes from an image.
ensure_snakeoil_cert(){
  local marker=/etc/ssl/private/.ds-snakeoil-generated
  [ -f "${marker}" ] && [ -f /etc/ssl/private/ssl-cert-snakeoil.key ] && [ -f /etc/ssl/certs/ssl-cert-snakeoil.pem ] && return 0
  echo "Generating the PostgreSQL TLS key"
  find /etc/ssl/certs -lname ssl-cert-snakeoil.pem -delete
  make-ssl-cert generate-default-snakeoil --force-overwrite || { echo "ERROR: make-ssl-cert failed, the bundled PostgreSQL cannot start without its TLS key." >&2; exit 1; }
  touch "${marker}"
}

# Initialize a fresh PostgreSQL cluster, preserving original config backups.
create_postgresql_cluster(){
  local pg_conf_dir=/etc/postgresql/${PG_VERSION}/${PG_NAME}
  local postgresql_conf=$pg_conf_dir/postgresql.conf
  local hba_conf=$pg_conf_dir/pg_hba.conf

  mv "$postgresql_conf" "$postgresql_conf".backup
  mv "$hba_conf" "$hba_conf".backup

  pg_createcluster "${PG_VERSION}" "${PG_NAME}"
}

# Quote a value as a MySQL identifier by doubling backticks.
quote_mysql_identifier(){ local value=${1//\`/\`\`}; printf '`%s`' "${value}"; }

# Quote a value as an MSSQL identifier by doubling closing brackets.
quote_mssql_identifier(){ local value=${1//]/]]}; printf '[%s]' "${value}"; }

# Escape a value for use inside a single-quoted SQL string literal.
escape_sql_literal(){ printf '%s' "${1//\'/\'\'}"; }

# Escape a value for a single-quoted MySQL string literal, where backslash is an escape character.
escape_mysql_literal(){ local value=${1//\\/\\\\}; printf '%s' "${value//\'/\'\'}"; }

# Reject DB_SCHEMA values that would break the SQL statement or the PGOPTIONS value.
validate_db_schema(){
  local name=${DB_SCHEMA}
  [[ "${name}" == \"*\" ]] && name=${name:1:-1}
  case "${name}" in
    ""|*[[:space:]\"\'\;\\]*) echo "ERROR: invalid DB_SCHEMA '${DB_SCHEMA}': whitespace, quotes, semicolons and backslashes are not allowed" >&2; exit 1 ;;
  esac
}

# Resolve DB_SCHEMA from the environment or from the search_path option kept in local.json.
resolve_db_schema(){
  DB_SCHEMA=${DB_SCHEMA:-$(${JSON} services.CoAuthoring.sql.pgPoolExtraOptions.options 2>/dev/null | sed -n 's/.*search_path=\([^, ]*\).*/\1/p')}
}

# Create the application PostgreSQL user and database.
create_postgresql_db(){
  # Names are psql variables quoted by psql; the password is an escaped literal on stdin, so it stays out of the process list.
  local -a psql_variables=(-v "dbuser=${DB_USER}" -v "dbname=${DB_NAME}")
  printf "CREATE USER :\"dbuser\" WITH password '%s';\n" "$(escape_sql_literal "${DB_PWD}")" | sudo -u postgres psql "${psql_variables[@]}"
  sudo -u postgres psql "${psql_variables[@]}" <<< 'CREATE DATABASE :"dbname" OWNER :"dbuser";'
}

# Dispatch schema create/upgrade to the correct per-backend function.
run_db_tbl() {
  local operation=$1
  declare -A _tbl_fn=([postgres]=postgresql_tbl [mariadb]=mysql_tbl [mysql]=mysql_tbl [mssql]=mssql_tbl [oracle]=oracle_tbl)
  [[ -n "$DB_TYPE" && -n "${_tbl_fn[$DB_TYPE]+x}" ]] && "${_tbl_fn[$DB_TYPE]}" "$operation"
}

# Execute an Oracle SQL script file via sqlplus.
run_oracle_sql_file() {
  printf '%s\n' "@\"$1\"" "exit" | oracle_sqlplus >/dev/null 2>&1
}

# Apply PostgreSQL schema; creates schema namespace if DB_SCHEMA is set.
postgresql_tbl() {
  local operation=$1
  [ -n "$DB_PWD" ] && local -x PGPASSWORD="$DB_PWD"
  local -a psql_command=(psql -q -h "$DB_HOST" -p "$DB_PORT" -d "$DB_NAME" -U "$DB_USER" -w)
  resolve_db_schema
  if [ -n "${DB_SCHEMA}" ]; then
    validate_db_schema
    export PGOPTIONS="-c search_path=${DB_SCHEMA}"
    "${psql_command[@]}" -c "CREATE SCHEMA IF NOT EXISTS ${DB_SCHEMA};" >/dev/null 2>&1
    PGOPTIONS="${PGOPTIONS}" ${JSON} -I -e "this.services.CoAuthoring.sql.pgPoolExtraOptions ||= {}; this.services.CoAuthoring.sql.pgPoolExtraOptions.options = process.env.PGOPTIONS"
  fi
  [ "$operation" = "upgrade" ] && "${psql_command[@]}" -f "$APP_DIR/server/schema/postgresql/removetbl.sql"
  "${psql_command[@]}" -f "$APP_DIR/server/schema/postgresql/createdb.sql"
}

# Apply MySQL/MariaDB schema; creates database if operation is "create".
mysql_tbl() {
  local operation=$1
  [ -n "$DB_PWD" ] && local -x MYSQL_PWD="$DB_PWD"
  local -a mysql_command=(mysql -q -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -w "${MYSQL_TLS_ARGS[@]}")
  # Errors stay on stderr like the psql ones; the schema scripts are idempotent, so a normal run prints nothing.
  if [ "$operation" = "create" ]; then
    "${mysql_command[@]}" -e "CREATE DATABASE IF NOT EXISTS $(quote_mysql_identifier "$DB_NAME") DEFAULT CHARACTER SET utf8 DEFAULT COLLATE utf8_general_ci;" >/dev/null
  else
    "${mysql_command[@]}" "$DB_NAME" < "$APP_DIR/server/schema/mysql/removetbl.sql" >/dev/null
  fi
  "${mysql_command[@]}" "$DB_NAME" < "$APP_DIR/server/schema/mysql/createdb.sql" >/dev/null
}

# Apply MSSQL schema; creates database and schema if needed.
mssql_tbl() {
  local operation=$1
  local db_name_literal db_user_literal db_schema_literal
  db_name_literal=$(escape_sql_literal "$DB_NAME")
  db_user_literal=$(escape_sql_literal "$DB_USER")
  db_schema_literal=$(escape_sql_literal "$DB_SCHEMA")
  if [ "$operation" = "create" ]; then
    retry_for_two_minutes mssql_sqlcmd -b -Q "IF NOT EXISTS (SELECT * FROM sys.databases WHERE name = N'${db_name_literal}') BEGIN CREATE DATABASE $(quote_mssql_identifier "$DB_NAME"); END" ||
      echo "WARNING: cannot create database '${DB_NAME}' on ${DB_HOST}:${DB_PORT}, check the connection and the database user rights." >&2
  fi
  if [ -n "${DB_SCHEMA}" ]; then
    mssql_sqlcmd -d "$DB_NAME" -b -Q "DECLARE @s sysname=N'${db_schema_literal}'; IF SCHEMA_ID(@s) IS NULL BEGIN DECLARE @sql nvarchar(max); SET @sql=N'CREATE SCHEMA '+QUOTENAME(@s)+N' AUTHORIZATION '+QUOTENAME(N'${db_user_literal}'); EXEC(@sql); END"
    mssql_sqlcmd -d "$DB_NAME" -b -Q "DECLARE @s sysname=N'${db_schema_literal}'; DECLARE @u sysname=N'${db_user_literal}'; IF USER_ID(@u) IS NOT NULL BEGIN DECLARE @sql nvarchar(max); SET @sql=N'ALTER USER '+QUOTENAME(@u)+N' WITH DEFAULT_SCHEMA = '+QUOTENAME(@s); EXEC(@sql); END"
  fi
  [ "$operation" = "upgrade" ] && mssql_sqlcmd -d "$DB_NAME" < "$APP_DIR/server/schema/mssql/removetbl.sql" >/dev/null 2>&1
  # The schema script is not idempotent and hides its errors, so repeat it until the tables exist.
  retry_for_two_minutes mssql_apply_schema
}

# Apply the MSSQL schema script and succeed when the schema exists afterwards.
mssql_apply_schema(){
  mssql_sqlcmd -d "$DB_NAME" < "$APP_DIR/server/schema/mssql/createdb.sql"
  db_tables_exist
}

# Apply Oracle schema via sqlplus.
oracle_tbl() {
  local operation=$1
  [ "$operation" = "upgrade" ] && run_oracle_sql_file "$APP_DIR/server/schema/oracle/removetbl.sql"
  run_oracle_sql_file "$APP_DIR/server/schema/oracle/createdb.sql"
}

# Configure the welcome page and patch Docker-specific HTML placeholders.
update_welcome_page() {
  if [ "${WELCOME_PAGE_ENABLED}" != "true" ] && [ -f /etc/nginx/includes/ds-example.conf ]; then
    sed -Ei '/^\s*location .*welcome/,/^\s*}/{/^\s*location/!d;s/\s*(\{.*)?$/ {\n  return 404;\n}/;}' /etc/nginx/includes/ds-example.conf
  fi

  INDEX_PAGE="${APP_DIR}-example/welcome/index.html"
  WELCOME_PAGE="${APP_DIR}-example/welcome/docker.html"
  EXAMPLE_DISABLED_PAGE="${APP_DIR}-example/welcome/example-disabled.html"
  sed -Ei 's/(data-platform=")[^"]*/\1docker/' "$INDEX_PAGE"
  if ${ADMINPANEL_AVAILABLE}; then
    ADMIN_DISABLED_PAGE="${APP_DIR}-example/welcome/admin-disabled.html"
    sed -Ei 's#sudo systemctl start ds-(adminpanel|example)#sudo docker exec $(sudo docker ps -q) supervisorctl start ds:\1#g' "$ADMIN_DISABLED_PAGE" "$EXAMPLE_DISABLED_PAGE"
  else
    sed -Ei 's#sudo systemctl start ds-example#sudo docker exec $(sudo docker ps -q) supervisorctl start ds:example#g' "$EXAMPLE_DISABLED_PAGE"
  fi

  TARGET_PAGES="$INDEX_PAGE $WELCOME_PAGE $EXAMPLE_DISABLED_PAGE ${ADMIN_DISABLED_PAGE:+$ADMIN_DISABLED_PAGE}"
  if [[ -e $WELCOME_PAGE ]]; then
    [ -r /proc/1/cpuset ] && DOCKER_CONTAINER_ID=$(basename "$(</proc/1/cpuset)") || DOCKER_CONTAINER_ID=""
    (( ${#DOCKER_CONTAINER_ID} < 12 )) && DOCKER_CONTAINER_ID=$(hostname)
    if (( ${#DOCKER_CONTAINER_ID} >= 12 )); then
      if [[ -x $(command -v docker) ]]; then
        DOCKER_CONTAINER_NAME=$(docker inspect --format="{{.Name}}" "$DOCKER_CONTAINER_ID")
        sed 's/$(sudo docker ps -q)/'"${DOCKER_CONTAINER_NAME#/}"'/' -i ${TARGET_PAGES}
        JWT_MESSAGE=$(echo "$JWT_MESSAGE" | sed 's/$(sudo docker ps -q)/'"${DOCKER_CONTAINER_NAME#/}"'/')
      else
        sed 's/$(sudo docker ps -q)/'"${DOCKER_CONTAINER_ID::12}"'/' -i ${TARGET_PAGES}
        JWT_MESSAGE=$(echo "$JWT_MESSAGE" | sed 's/$(sudo docker ps -q)/'"${DOCKER_CONTAINER_ID::12}"'/')
      fi
    fi
  fi
}

# Configure nginx workers, access log, SSL/HTTPS, IPv6 and securelink.
update_nginx_settings(){
  # Worker and connection limits.
  sed -i "${NGINX_CONFIG_PATH}" \
    -e "s/^worker_processes.*/worker_processes ${NGINX_WORKER_PROCESSES};/" \
    -e "s/worker_connections.*/worker_connections ${NGINX_WORKER_CONNECTIONS};/"

  # Access logging.
  sed -ri 's|^\s*(access_log)\b.*;|\1 off;|' "${NGINX_CONFIG_PATH}"
  if [ "${NGINX_ACCESS_LOG}" != "true" ]; then
    sed -ri 's|^\s*(access_log)\b.*;|\1 off;|' \
      "${NGINX_ONLYOFFICE_PATH}/includes/ds-common.conf"
  fi

  # SSL/HTTPS setup.
  if [[ -f "${SSL_CERTIFICATE_PATH}" && -f "${SSL_KEY_PATH}" ]]; then
    cp -f "${NGINX_ONLYOFFICE_PATH}/ds-ssl.conf.tmpl" "${NGINX_ONLYOFFICE_CONF}"
    sed -i "${NGINX_ONLYOFFICE_CONF}" \
      -e "s,{{SSL_CERTIFICATE_PATH}},${SSL_CERTIFICATE_PATH}," \
      -e "s,{{SSL_KEY_PATH}},${SSL_KEY_PATH}," \
      -e "s,\(ssl_verify_client \).*\(;\)$,\1${SSL_VERIFY_CLIENT}\2,"

    if [ -r "${SSL_DHPARAM_PATH}" ]; then
      sed -i "s,\(\#* *\)\?\(ssl_dhparam \).*\(;\)$,\2${SSL_DHPARAM_PATH}\3," "${NGINX_ONLYOFFICE_CONF}"
    else
      sed -i '/ssl_dhparam/d' "${NGINX_ONLYOFFICE_CONF}"
    fi
    if [ "${ONLYOFFICE_HTTPS_HSTS_ENABLED}" == "true" ]; then
      sed -i "s,\(max-age=\).*\(;\)$,\1${ONLYOFFICE_HTTPS_HSTS_MAXAGE}\2," "${NGINX_ONLYOFFICE_CONF}"
    else
      sed -i '/max-age=/d' "${NGINX_ONLYOFFICE_CONF}"
    fi
    [ -f "${CA_CERTIFICATES_PATH}" ] && \
      sed -i "/ssl_verify_client/a ssl_client_certificate ${CA_CERTIFICATES_PATH};" "${NGINX_ONLYOFFICE_CONF}"
  else
    ln -sf "${NGINX_ONLYOFFICE_PATH}/ds.conf.tmpl" "${NGINX_ONLYOFFICE_CONF}"
  fi

  [ ! -f /proc/net/if_inet6 ] && sed -i '/listen\s\+\[::[0-9]*\].\+/d' "${NGINX_ONLYOFFICE_CONF}"

  # The script reads the secret from the environment, which keeps it out of the process list.
  SECURE_LINK_SECRET="${SECURE_LINK_SECRET}" start_process documentserver-update-securelink -r false
}

# Succeed when the doc_changes table exists in the external database; unsupported types and connection errors count as missing.
db_tables_exist(){
  local existing=""
  case "${DB_TYPE}" in
    postgres)
      [ -n "${DB_PWD}" ] && local -x PGPASSWORD="${DB_PWD}"
      resolve_db_schema
      if [ -n "${DB_SCHEMA}" ]; then validate_db_schema; local -x PGOPTIONS="-c search_path=${DB_SCHEMA}"; fi
      existing=$(psql -h "${DB_HOST}" -p "${DB_PORT}" -d "${DB_NAME}" -U "${DB_USER}" -w -tA -c "SELECT to_regclass('doc_changes') IS NOT NULL" 2>/dev/null)
      [ "${existing}" = "t" ]
      ;;
    mysql|mariadb)
      [ -n "${DB_PWD}" ] && local -x MYSQL_PWD="${DB_PWD}"
      existing=$(mysql -N -h "${DB_HOST}" -P "${DB_PORT}" -u "${DB_USER}" -w "${MYSQL_TLS_ARGS[@]}" -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$(escape_mysql_literal "${DB_NAME}")' AND table_name = 'doc_changes'" 2>/dev/null)
      [ "${existing}" = "1" ]
      ;;
    mssql)
      local mssql_table="doc_changes"
      [ -n "${DB_SCHEMA}" ] && mssql_table="$(quote_mssql_identifier "${DB_SCHEMA}").[doc_changes]"
      existing=$(mssql_sqlcmd -d "${DB_NAME}" -h -1 -W -Q "SET NOCOUNT ON; SELECT CASE WHEN OBJECT_ID(N'$(escape_sql_literal "${mssql_table}")', N'U') IS NOT NULL THEN 1 ELSE 0 END" 2>/dev/null | tr -d '[:space:]')
      [ "${existing}" = "1" ]
      ;;
    oracle)
      existing=$(printf '%s\n' "SET HEADING OFF FEEDBACK OFF PAGESIZE 0" "SELECT COUNT(*) FROM user_tables WHERE table_name = 'DOC_CHANGES';" "exit" | oracle_sqlplus 2>/dev/null | tr -d '[:space:]')
      [ "${existing}" = "1" ]
      ;;
    *) return 1 ;;
  esac
}

# Tell on a first start without a release marker that existing tables of the external database are kept.
warn_kept_tables(){
  db_tables_exist && echo "WARNING: no release marker in ${PRIVATE_DATA_DIR}, existing tables of the external database are kept; set DS_DB_UPGRADE=true to recreate them after an image upgrade." >&2
}

# Set up database: configure remote or initialize local PostgreSQL.
setup_db(){
  if [ "$DB_HOST" != "localhost" ]; then
    update_db_settings; waiting_for_db
    [ "${IS_FIRST_START}" = "true" ] && [ "${IS_UPGRADE}" != "true" ] && warn_kept_tables
    run_db_tbl create
    # The MSSQL and Oracle schema scripts hide their errors and MySQL may lack rights, so verify that the schema exists afterwards.
    [[ "${DB_TYPE}" =~ ^(mssql|oracle|mysql|mariadb)$ ]] && ! db_tables_exist && echo "WARNING: the doc_changes table was not created in the external database, check the connection and the database user rights." >&2
  else
    # The bundled role gets DB_PWD when it is created, so local.json must carry the same password on every start
    update_db_settings
    find "${PG_ROOT}" \( ! -user postgres -o ! -group postgres \) -exec chown -h postgres:postgres {} +; find "${PG_ROOT}" ! -type l ! -perm 700 -exec chmod 700 {} +
    ensure_snakeoil_cert
    if [ ! -d "${PGDATA}" ]; then create_postgresql_cluster; PG_NEW_CLUSTER=true; fi
    LOCAL_SERVICES+=("postgresql")
  fi
}

# Set up RabbitMQ: configure remote or initialize local broker.
setup_rabbitmq(){
  if [ "${AMQP_SERVER_HOST}" != "localhost" ]; then
    update_rabbitmq_setting
  else
    find "${RABBITMQ_DATA}" \( ! -user rabbitmq -o ! -group rabbitmq \) -exec chown -h rabbitmq:rabbitmq {} +; find "${RABBITMQ_DATA}" ! -type l ! \( -type d -perm 755 \) ! \( -type f \( -perm 644 -o -perm 755 \) \) -exec chmod go=rX,u=rwX {} +
    [ -f "${RABBITMQ_DATA}"/.erlang.cookie ] && [ ! -L "${RABBITMQ_DATA}"/.erlang.cookie ] && chmod 400 "${RABBITMQ_DATA}"/.erlang.cookie
    sed -i '/^[[:space:]]*ulimit[[:space:]]\+-n[[:space:]]\+/d' /etc/default/rabbitmq-server
    printf 'ulimit -n %s\n' "${RABBIT_CONNECTIONS}" >> /etc/default/rabbitmq-server
    LOCAL_SERVICES+=("rabbitmq-server"); rm -rf /var/run/rabbitmq
  fi
}

# Set up Redis: configure remote, or generate a password and initialize local instance.
setup_redis(){
  if [ "${REDIS_SERVER_HOST}" != "localhost" ]; then
    update_redis_settings
  else
    local redis_pass_file="${REDIS_DATA}/.redis_pass"
    refuse_symlinks "${redis_pass_file}"
    REDIS_SERVER_PASS=${REDIS_SERVER_PASS:-$(cat "${redis_pass_file}" 2>/dev/null)}
    REDIS_SERVER_PASS=${REDIS_SERVER_PASS:-$(random_secret 16)}
    printf '%s' "${REDIS_SERVER_PASS}" > "${redis_pass_file}"
    sed -i '/^[[:space:]]*#\?[[:space:]]*requirepass\b/d; /^[[:space:]]*#\?[[:space:]]*protected-mode\b/d' /etc/redis/redis.conf
    printf 'requirepass %s\nprotected-mode yes\n' "$(quote_redis_value "${REDIS_SERVER_PASS}")" >> /etc/redis/redis.conf
    update_redis_settings
    find "${REDIS_DATA}" \( ! -user redis -o ! -group redis \) -exec chown -h redis:redis {} +; find "${REDIS_DATA}" ! -type l ! -perm 750 -exec chmod 750 {} +; chmod 600 "${redis_pass_file}"
    LOCAL_SERVICES+=("redis-server")
  fi
}

# Create PostgreSQL database and schema if cluster is new or database is missing.
init_postgresql_db(){
  [ "${DB_TYPE}" = "postgres" ] || return
  local pg_db_exists="" probe_result probe_database probe_error_file probe_connected=false
  local -a probe_args=(-v "dbname=${DB_NAME}" -tA)
  local probe_sql="SELECT 1 FROM pg_database WHERE datname = :'dbname';"
  [ -n "${DB_PWD}" ] && local -x PGPASSWORD="${DB_PWD}"
  # A new local cluster has neither the role nor the database yet, so there is nothing to probe.
  [ "${PG_NEW_CLUSTER}" = "true" ] && probe_connected=true
  # The bundled cluster ships without the application role, so the local superuser checks the database; DB_USER is checked only when it exists.
  if [ "${DB_HOST}" = "localhost" ] && [ "${probe_connected}" != "true" ]; then
    pg_db_exists=$(sudo -u postgres psql "${probe_args[@]}" <<< "${probe_sql}" 2>/dev/null) && [ "${pg_db_exists}" != "1" ] && probe_connected=true
  fi
  probe_error_file=$(mktemp)
  # Log in as DB_USER through a maintenance database so that DB_USER may differ from DB_NAME; this also checks DB_PWD.
  for probe_database in postgres template1 "${DB_NAME}"; do
    [ "${probe_connected}" = "true" ] && break
    if probe_result=$(psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${probe_database}" -w "${probe_args[@]}" <<< "${probe_sql}" 2>"${probe_error_file}"); then
      pg_db_exists=${probe_result}
      probe_connected=true
    fi
  done
  [ "${probe_connected}" = "true" ] || echo "WARNING: cannot log in to ${DB_HOST}:${DB_PORT} as '${DB_USER}' to check database '${DB_NAME}': $(head -n 1 "${probe_error_file}")" >&2
  rm -f "${probe_error_file}"
  if [ "${PG_NEW_CLUSTER}" = "true" ] || [ "${pg_db_exists}" != "1" ]; then
    # Only the bundled cluster gets the role and the database; the local superuser cannot reach an external server.
    [ "${DB_HOST}" = "localhost" ] && create_postgresql_db
    run_db_tbl create
  fi
}

# Allow logrotate to run as root when invoked via cron; the blocks for ds-owned directories run as ds.
update_logrotate_settings(){
  sed 's|\(^su\b\).*|\1 root root|' -i /etc/logrotate.conf
  local ds_rotate="${CONF_DIR}/logrotate/ds.conf"
  [ -f "${ds_rotate}" ] || return 0
  # Older packages rotate the service logs and delete the error dumps as root, which follows links that ds plants there.
  sed -i -e '\#\*\*/\*\.log#,/^}/{/^[[:space:]]*su[[:space:]]/d;s/^}/        su ds ds\n}/}' \
    -e '\#/errors/#,/^}/{/^[[:space:]]*su[[:space:]]/d;s/^}/        su ds ds\n}/}' \
    -e 's#^\([[:space:]]*\)find /var/lib/#\1cd / \&\& runuser -u ds -- find /var/lib/#' "${ds_rotate}"
}

# Persist the current release date so the next start can detect upgrades.
update_release_date(){
  mkdir -p "${PRIVATE_DATA_DIR}" && echo "${RELEASE_DATE}" > "${DS_RELEASE_DATE}" || echo "WARNING: cannot write the release marker ${DS_RELEASE_DATE}." >&2
}

# Enable optional supervisor services based on environment flags.
# Adminpanel autostarts by default; set ADMINPANEL_ENABLED=false to opt out.
configure_autostart(){
  ${ADMINPANEL_AVAILABLE} && [ "${ADMINPANEL_ENABLED:-true}" = "false" ] && \
    sed -i 's,\(autostart=\)true,\1false,' "${SUPERVISOR_CONF_DIR}"/ds-adminpanel.conf
  [ "${EXAMPLE_ENABLED:-false}" = "true" ] && \
    sed -i 's,\(autostart=\)false,\1true,' "${SUPERVISOR_CONF_DIR}"/ds-example.conf
}

# --------------------------- End of function definitions; execution starts below. ---------------------------

trap clean_exit SIGTERM SIGQUIT SIGABRT SIGINT # Graceful shutdown on any termination signal.
trap cleanup_on_exit EXIT # Stop started services when the script fails.

# Initialize variables, SSL certificates, and filesystem layout.
init_config
init_ssl
init_folders

# Configure services: apply settings locally or wait for remote data container.
if [ "${ONLYOFFICE_DATA_CONTAINER_HOST}" = "localhost" ]; then
  read_setting
  update_welcome_page
  update_ipfilter_rules
  update_ds_settings
  # The data container shares its configuration with app containers, which may reach docservice over the network.
  [ "${ONLYOFFICE_DATA_CONTAINER}" = "true" ] || bind_services_to_loopback
  [ "${DB_AVAILABLE}" = "true" ]       && setup_db
  [ "${RABBITMQ_AVAILABLE}" = "true" ] && setup_rabbitmq
  [ "${REDIS_AVAILABLE}" = "true" ]    && setup_redis
  [ "${METRICS_ENABLED}" = "true" ]    && update_statsd_settings
else
  waiting_for_connection "${ONLYOFFICE_DATA_CONTAINER_HOST}" "${ONLYOFFICE_DATA_CONTAINER_PORT}"
  read_setting
  update_welcome_page
  check_shared_jwt_secret
fi

# Start bundled local services (postgresql, rabbitmq, redis if running in-container).
for SVC in "${LOCAL_SERVICES[@]}"; do service "$SVC" start; done

# Create PostgreSQL database and schema if this is a new or missing database.
[ "${DB_AVAILABLE}" = "true" ] && init_postgresql_db

chown ds:ds "${DATA_DIR}"
find "/etc/${COMPANY_NAME}" -type f -name '*.json' -exec chown root:ds {} + -exec chmod 0640 {} +

# Full startup: only runs in non-data-container mode.
remove_stale_pid_files
if [ "${ONLYOFFICE_DATA_CONTAINER}" != "true" ]; then
  # Start plugin manager in background before waiting for services.
  [ "${PLUGINS_ENABLED}" = "true" ] && { documentserver-pluginsmanager -r false --update="${APP_DIR}/sdkjs-plugins/plugin-list-default.json" >/dev/null & PLUGINSMANAGER_PID=$!; }

  # Wait for external services to become ready.
  [ "${DB_AVAILABLE}" = "true" ]       && { waiting_for_db; [ "${IS_UPGRADE}" = "true" ] && run_db_tbl upgrade; }
  [ "${RABBITMQ_AVAILABLE}" = "true" ] && waiting_for_connection "${AMQP_SERVER_HOST}" "${AMQP_SERVER_PORT}"
  [ "${REDIS_AVAILABLE}" = "true" ]    && waiting_for_connection "${REDIS_SERVER_HOST}" "${REDIS_SERVER_PORT}"
  [ "${IS_UPGRADE}" = "true" ] || [ "${IS_FIRST_START}" = "true" ] && update_release_date

  # Apply nginx configuration (SSL, workers, access log, securelink).
  update_nginx_settings

  # Enable optional supervisor services and start supervisor and cron.
  configure_autostart
  ${ADMINPANEL_AVAILABLE} && runuser -u ds -- tail -n 0 -F "$DS_LOG_DIR/adminpanel/out.log" &
  service supervisor start; STARTED_SERVICES+=("supervisor")
  update_logrotate_settings
  service cron start; STARTED_SERVICES+=("cron")
fi

# nginx runs in all modes: as a proxy and as a data-container health endpoint.
start_process documentserver-flush-cache -r false
service nginx start; STARTED_SERVICES+=("nginx")

# Obtain or renew Let's Encrypt certificate if domain is configured.
if [[ -n "${LETS_ENCRYPT_DOMAIN}" && -n "${LETS_ENCRYPT_MAIL}" ]]; then
  if [[ ! -f "${SSL_CERTIFICATE_PATH}" && ! -f "${SSL_KEY_PATH}" ]]; then
    start_process documentserver-letsencrypt "${LETS_ENCRYPT_MAIL}" "${LETS_ENCRYPT_DOMAIN}"
  fi
fi

# Background tasks: font generation, static gzip, log tailing.
if [ ! -s "${APP_DIR}/sdkjs/common/AllFonts.js" ]; then
  GENERATE_FONTS=true
fi
[ "${GENERATE_FONTS}" == "true" ] && start_process documentserver-generate-allfonts "${ONLYOFFICE_DATA_CONTAINER}"

echo "${JWT_MESSAGE}"

[ -n "${PLUGINSMANAGER_PID}" ] && { wait "${PLUGINSMANAGER_PID}"; echo "[pluginsmanager] Plugins initialization finished"; }

# ds owns the log directories, so tail runs as ds and file names are NUL-separated; root would follow planted links.
start_process runuser -u ds -- bash -c 'find "$1" "$2" -type f -name "*.log" ! -path "$1/adminpanel/out.log" -print0 | xargs -0 tail -F' tail-logs "$DS_LOG_DIR" "$DS_LOG_DIR-example"
