#!/usr/bin/env bash
# Backup local diario de GitLab (sin envío remoto).
# Las bases (gitlabhq_production y registry) se respaldan aparte desde postgres-database-container.
# Deja en ./backups (600, solo root):
#   - gitlab-repos-AAAAMMDD-HHMM.tar        repositorios git (gitlab-backup sin la base)
#   - gitlab-config-AAAAMMDD-HHMM.tar.gz    config/ (gitlab-secrets.json, gitlab.rb), certs/, .env, compose.yaml
#   - gitlab-objects-AAAAMMDD-HHMM.tar.gz   bucket de RustFS (uploads, artifacts, LFS, packages, registry...)
# ¡Sin gitlab-secrets.json los datos cifrados de la base (variables de CI, 2FA, tokens) no se pueden restaurar!
# Borra los backups de este script con más de RETENTION_DAYS días.
# Programado en /etc/cron.d/desarrollosur-backups. Restore: ver README "Restaurar un backup".

#========== CONFIG ==========
APP_NAME=gitlab
SERVICE_NAME=gitlab
# Días que se conservan los backups locales
RETENTION_DAYS=14
# Cliente S3 (se conecta a RustFS por el puerto publicado en el host)
AWS_IMAGE=amazon/aws-cli:2.27.50
#======== END CONFIG ========

set -o pipefail
umask 077
export PATH=/usr/local/bin:/usr/bin:/bin:${PATH}
SCRIPT_PATH=$(realpath "$0")
WORKDIR=$(dirname "${SCRIPT_PATH}")
LOG_FILE=${WORKDIR}/backup.log
LOCAL_DIR=${WORKDIR}/backups
FECHA=$(date +%Y%m%d-%H%M)
ERRORES=0

log() { echo "[$(date)] $*" >>"${LOG_FILE}"; }
fail_step() { log "STATUS: ERROR - $*"; ERRORES=$((ERRORES + 1)); }

cd "${WORKDIR}" || exit 1
mkdir -p "${LOCAL_DIR}"
log "========== Comenzando script Backup (local) - ${APP_NAME} =========="

# --- 1) Repositorios git ---
log ">> Repositorios (gitlab-backup SKIP=db, objetos en RustFS se respaldan aparte)"
OUT=$(docker compose exec -T "${SERVICE_NAME}" gitlab-backup create SKIP=db,uploads,builds,artifacts,lfs,terraform_state,registry,pages,packages,ci_secure_files,external_diffs STRATEGY=copy GZIP_RSYNCABLE=yes </dev/null 2>&1)
RC=$?
BK=$(ls -t data/backups/*_gitlab_backup.tar 2>/dev/null | head -1)
if [ ${RC} -eq 0 ] && [ -n "${BK}" ]; then
    mv "${BK}" "${LOCAL_DIR}/${APP_NAME}-repos-${FECHA}.tar" && chmod 600 "${LOCAL_DIR}/${APP_NAME}-repos-${FECHA}.tar"
    log "STATUS: OK ($(du -h "${LOCAL_DIR}/${APP_NAME}-repos-${FECHA}.tar" | cut -f1))"
else
    echo "${OUT}" | tail -20 >>"${LOG_FILE}"
    fail_step "gitlab-backup rc=${RC}"
fi

# --- 2) Configuración y secretos ---
log ">> Configuración (config/, certs/, .env, compose.yaml)"
FILE=${LOCAL_DIR}/${APP_NAME}-config-${FECHA}.tar.gz
if tar -czf "${FILE}" config certs .env compose.yaml 2>>"${LOG_FILE}" && tar -tzf "${FILE}" config/gitlab-secrets.json >/dev/null 2>&1; then
    log "STATUS: OK ($(du -h "${FILE}" | cut -f1), incluye gitlab-secrets.json)"
else
    rm -f "${FILE}"; fail_step "no se pudo generar ${FILE}"
fi

# --- 3) Objetos en RustFS (bucket completo) ---
S3_BUCKET=$(grep -E '^S3_BUCKET=' .env | cut -d= -f2-)
S3_PORT=$(grep -E '^S3_ENDPOINT=' .env | grep -oE '[0-9]+$')
log ">> Objetos: bucket ${S3_BUCKET} (RustFS 127.0.0.1:${S3_PORT})"
STAGE=$(mktemp -d "${LOCAL_DIR}/.stage-XXXXXX")
AWS_ENV=$(mktemp "${LOCAL_DIR}/.aws-XXXXXX")
grep -E '^S3_(ACCESS|SECRET)_KEY=' .env | sed -e 's/^S3_ACCESS_KEY=/AWS_ACCESS_KEY_ID=/' -e 's/^S3_SECRET_KEY=/AWS_SECRET_ACCESS_KEY=/' >"${AWS_ENV}"
FILE=${LOCAL_DIR}/${APP_NAME}-objects-${FECHA}.tar.gz
if docker run --rm --network host -e AWS_DEFAULT_REGION=us-east-1 --env-file "${AWS_ENV}" -v "${STAGE}:/out" "${AWS_IMAGE}" \
       --endpoint-url "http://127.0.0.1:${S3_PORT}" s3 sync "s3://${S3_BUCKET}" /out --only-show-errors </dev/null >>"${LOG_FILE}" 2>&1 \
   && tar -czf "${FILE}" -C "${STAGE}" . 2>>"${LOG_FILE}"; then
    log "STATUS: OK ($(du -h "${FILE}" | cut -f1), $(find "${STAGE}" -type f | wc -l) objetos)"
else
    rm -f "${FILE}"; fail_step "no se pudo respaldar el bucket ${S3_BUCKET}"
fi
rm -rf "${STAGE}" "${AWS_ENV}"

# --- Retención ---
log ">> Eliminando backups con más de ${RETENTION_DAYS} días"
find "${LOCAL_DIR}" -maxdepth 1 -type f -regextype posix-extended \
    -regex ".*/${APP_NAME}-(repos|config|objects)-[0-9]{8}-[0-9]{4}\.tar(\.gz)?" -mtime +$((RETENTION_DAYS - 1)) -print -delete >>"${LOG_FILE}" 2>&1
log "STATUS: OK"

if [ ${ERRORES} -eq 0 ]; then
    log "STATUS: BACKUP FINALIZADO CORRECTAMENTE"; log "------------------------------------"; exit 0
else
    log "STATUS: BACKUP INCOMPLETO (${ERRORES} errores)"; log "------------------------------------"; exit 1
fi
