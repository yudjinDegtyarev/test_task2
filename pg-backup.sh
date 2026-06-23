#!/usr/bin/env bash
#
# pg-backup.sh — резервное копирование баз данных PostgreSQL.
#
# Алгоритм:
#   1. Определяется список баз.
#   2. Для каждой базы создаётся дамп штатным pg_dump.
#   3. Дамп сжимается в gzip.
#   4. Архив проверяется на целостность (gzip -t).
#   5. Исправный архив атомарно переносится в каталог бэкапов.
#
# Принципы:
#   - каждый шаг логируется (успех/ошибка);
#   - ошибка по одной базе не прерывает обработку остальных, но
#     по сломанной базе никакие дальнейшие шаги не выполняются;
#   - после работы скрипта на дисках не остаётся мусора (дампы,
#     временные и недокачанные файлы удаляются при любом исходе);
#   - в каталоге бэкапов оказываются только проверенные архивы.
#
# Запуск:   ./pg-backup.sh [путь_к_конфигу]
# Конфиг:   см. pg-backup.conf.example

set -o nounset
set -o pipefail

# ------------------------------------------------------------------ #
# Параметры по умолчанию (переопределяются в конфиге)                 #
# ------------------------------------------------------------------ #

# Каталог назначения для готовых бэкапов (считаем отдельным диском).
BACKUP_DIR="${BACKUP_DIR:-/backups}"

# Файл журнала.
LOG_FILE="${LOG_FILE:-/var/log/pg-backup.log}"

# Рабочий (временный) каталог. Внутри него создаётся уникальный
# подкаталог на каждый запуск; он всегда удаляется при выходе.
WORK_DIR="${WORK_DIR:-/tmp}"

# Параметры подключения. Пароль НЕ задаём здесь и не передаём в
# командной строке — используем ~/.pgpass или переменную PGPASSWORD
# (см. README, раздел про безопасность).
PGHOST="${PGHOST:-/var/run/postgresql}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-postgres}"

# Список баз. Пусто => определяем автоматически (все пользовательские).
# Можно задать вручную: DATABASES="app billing analytics"
DATABASES="${DATABASES:-}"

# Базы, исключаемые при автоопределении.
EXCLUDE_DATABASES="${EXCLUDE_DATABASES:-postgres template0 template1}"

# Сколько суток хранить бэкапы (0 => не удалять старые).
RETENTION_DAYS="${RETENTION_DAYS:-0}"

# Запас свободного места. Перед дампом проверяем, что на рабочем диске
# есть хотя бы (размер_базы * множитель). Дамп в plain-SQL может быть
# крупнее данных на диске, поэтому берём запас.
SIZE_FACTOR="${SIZE_FACTOR:-1.5}"

# Жёсткий минимум свободного места (в байтах) на каждом из дисков.
MIN_FREE_BYTES="${MIN_FREE_BYTES:-104857600}"   # 100 MiB

# Конфиг по умолчанию (можно переопределить первым аргументом).
CONFIG_FILE="${1:-/etc/pg-backup.conf}"

# ------------------------------------------------------------------ #
# Служебное                                                          #
# ------------------------------------------------------------------ #

SCRIPT_NAME="$(basename "$0")"
RUN_TS="$(date +%Y%m%d-%H%M%S)"
RUN_TMP=""          # уникальный временный каталог запуска
LOCK_FD=""          # дескриптор файла-блокировки (режим flock)
LOCK_DIR=""         # каталог-блокировка (запасной режим без flock)
FAILED=0            # счётчик неуспешных баз
TOTAL=0             # всего обработано баз

# Логирование. Формат: дата уровень сообщение.
# Пишем и в журнал, и в stdout/stderr (удобно при ручном запуске и в cron).
log() {
    local level="$1"; shift
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [${level}] $*"
    # В журнал — всегда (если он доступен).
    if [[ -n "${LOG_FILE}" ]]; then
        printf '%s\n' "${line}" >>"${LOG_FILE}" 2>/dev/null || true
    fi
    # На экран: ошибки в stderr, остальное в stdout.
    if [[ "${level}" == "ERROR" ]]; then
        printf '%s\n' "${line}" >&2
    else
        printf '%s\n' "${line}"
    fi
}
log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

die() {
    log_error "$*"
    exit 1
}

# Свободное место в байтах на диске, которому принадлежит путь.
free_bytes() {
    df -P -B1 "$1" 2>/dev/null | awk 'NR==2 {print $4}'
}

# Размер базы в байтах (для оценки потребности в месте).
db_size_bytes() {
    psql -Atq -c "SELECT pg_database_size('$1');" 2>/dev/null || echo 0
}

# Очистка при любом завершении: удаляем временный каталог запуска,
# чтобы на диске не оставалось дампов/недокачанных файлов.
cleanup() {
    local rc=$?
    if [[ -n "${RUN_TMP}" && -d "${RUN_TMP}" ]]; then
        rm -rf -- "${RUN_TMP}" \
            && log_info "Временный каталог удалён: ${RUN_TMP}" \
            || log_warn "Не удалось удалить временный каталог: ${RUN_TMP}"
    fi
    # Снимаем запасную блокировку (mkdir-режим), если мы её ставили.
    if [[ -n "${LOCK_DIR}" && -d "${LOCK_DIR}" ]]; then
        rm -rf -- "${LOCK_DIR}" 2>/dev/null || true
    fi
    return "${rc}"
}

# Блокировка от параллельных запусков. Предпочитаем flock; если его нет
# в системе — используем атомарный mkdir-замок (переносимый, без зависимостей).
acquire_lock() {
    local lock_base="$1"
    if command -v flock >/dev/null 2>&1; then
        exec {LOCK_FD}>"${lock_base}.lock" \
            || die "Не удалось открыть файл блокировки: ${lock_base}.lock"
        flock -n "${LOCK_FD}" \
            || die "Другой экземпляр уже выполняется. Выход."
    else
        # mkdir атомарен: успешен только у одного процесса.
        if mkdir "${lock_base}.lockd" 2>/dev/null; then
            LOCK_DIR="${lock_base}.lockd"
            printf '%s\n' "$$" >"${LOCK_DIR}/pid" 2>/dev/null || true
        else
            die "Другой экземпляр уже выполняется (замок ${lock_base}.lockd). Выход."
        fi
    fi
}

# ------------------------------------------------------------------ #
# Резервное копирование одной базы.                                  #
# Возвращает 0 при успехе; при любой ошибке логирует причину,        #
# прекращает дальнейшие шаги по этой базе и возвращает 1.            #
# ------------------------------------------------------------------ #
backup_database() {
    local db="$1"
    local dump="${RUN_TMP}/${db}.sql"
    local gz="${RUN_TMP}/${db}-${RUN_TS}.sql.gz"
    local final="${BACKUP_DIR}/${db}-${RUN_TS}.sql.gz"
    local part="${final}.part"

    log_info "База '${db}': старт."

    # 1. Проверка свободного места на рабочем диске под дамп.
    local need free
    need="$(awk -v s="$(db_size_bytes "${db}")" -v f="${SIZE_FACTOR}" \
            'BEGIN { printf "%d", s * f }')"
    [[ "${need}" -lt "${MIN_FREE_BYTES}" ]] && need="${MIN_FREE_BYTES}"
    free="$(free_bytes "${RUN_TMP}")"
    if [[ -z "${free}" ]]; then
        log_error "База '${db}': не удалось определить свободное место в ${WORK_DIR}."
        return 1
    fi
    if [[ "${free}" -lt "${need}" ]]; then
        log_error "База '${db}': мало места на рабочем диске (есть ${free} Б, нужно ~${need} Б). Пропуск."
        return 1
    fi

    # 2. Дамп штатными средствами. Если pg_dump упал — дальше не идём.
    #    Пишем в .tmp и переименовываем только после успеха, чтобы
    #    частичный дамп не попал в следующий шаг.
    if ! pg_dump --no-password --format=plain --file="${dump}.tmp" -- "${db}" \
            2> >(while IFS= read -r l; do log_error "База '${db}': pg_dump: ${l}"; done); then
        log_error "База '${db}': ошибка создания дампа. Архивирование не выполняется."
        rm -f -- "${dump}.tmp"
        return 1
    fi
    mv -f -- "${dump}.tmp" "${dump}"
    log_info "База '${db}': дамп создан ($(du -h -- "${dump}" | cut -f1))."

    # 3. Сжатие в gzip.
    if ! gzip -c -- "${dump}" >"${gz}"; then
        log_error "База '${db}': ошибка сжатия дампа в gzip."
        rm -f -- "${dump}" "${gz}"
        return 1
    fi
    rm -f -- "${dump}"   # несжатый дамп больше не нужен
    log_info "База '${db}': архив создан ($(du -h -- "${gz}" | cut -f1))."

    # 4. Проверка целостности архива.
    if ! gzip -t -- "${gz}"; then
        log_error "База '${db}': архив повреждён (проверка целостности не пройдена)."
        rm -f -- "${gz}"
        return 1
    fi
    log_info "База '${db}': проверка целостности пройдена."

    # 5. Перенос в каталог бэкапов.
    #    Проверяем место на диске назначения, копируем во временный
    #    *.part, ещё раз проверяем целостность на месте и атомарно
    #    переименовываем. Так под финальным именем никогда не окажется
    #    неполный/битый файл.
    local gz_size
    gz_size="$(stat -c %s -- "${gz}" 2>/dev/null || echo 0)"
    free="$(free_bytes "${BACKUP_DIR}")"
    if [[ -z "${free}" || "${free}" -lt $(( gz_size + MIN_FREE_BYTES )) ]]; then
        log_error "База '${db}': мало места в ${BACKUP_DIR} (есть ${free:-0} Б, нужно > $(( gz_size + MIN_FREE_BYTES )) Б)."
        rm -f -- "${gz}"
        return 1
    fi

    if ! cp -f -- "${gz}" "${part}"; then
        log_error "База '${db}': не удалось скопировать архив в ${BACKUP_DIR}."
        rm -f -- "${gz}" "${part}"
        return 1
    fi
    rm -f -- "${gz}"

    # Контрольная проверка уже на целевом диске.
    if ! gzip -t -- "${part}"; then
        log_error "База '${db}': архив повреждён после копирования в ${BACKUP_DIR}."
        rm -f -- "${part}"
        return 1
    fi

    if ! mv -f -- "${part}" "${final}"; then
        log_error "База '${db}': не удалось финализировать архив в ${BACKUP_DIR}."
        rm -f -- "${part}"
        return 1
    fi

    log_info "База '${db}': готово -> ${final}"
    return 0
}

# Удаление устаревших бэкапов (только наши *.sql.gz, не *.part).
rotate_old_backups() {
    [[ "${RETENTION_DAYS}" -le 0 ]] && return 0
    log_info "Удаление бэкапов старше ${RETENTION_DAYS} сут."
    local f removed=0
    while IFS= read -r -d '' f; do
        if rm -f -- "${f}"; then
            log_info "Удалён старый бэкап: $(basename "${f}")"
            removed=$(( removed + 1 ))
        else
            log_warn "Не удалось удалить старый бэкап: ${f}"
        fi
    done < <(find "${BACKUP_DIR}" -maxdepth 1 -type f -name '*.sql.gz' \
                 -mtime "+${RETENTION_DAYS}" -print0 2>/dev/null)
    log_info "Удалено старых бэкапов: ${removed}."
}

# ------------------------------------------------------------------ #
# Основной поток                                                     #
# ------------------------------------------------------------------ #
main() {
    # Подхватываем конфиг, если есть.
    if [[ -f "${CONFIG_FILE}" ]]; then
        # shellcheck source=/dev/null
        source "${CONFIG_FILE}"
    fi

    export PGHOST PGPORT PGUSER

    # Журнал должен быть доступен до первой записи.
    if ! { : >>"${LOG_FILE}"; } 2>/dev/null; then
        echo "Не удаётся писать в журнал ${LOG_FILE}" >&2
        exit 1
    fi

    log_info "==== ${SCRIPT_NAME}: запуск (${RUN_TS}) ===="

    # Проверяем наличие штатных утилит.
    local bin
    for bin in pg_dump psql gzip df awk find; do
        command -v "${bin}" >/dev/null 2>&1 || die "Не найдена утилита: ${bin}"
    done

    # Блокировка: не допускаем параллельных запусков.
    acquire_lock "${WORK_DIR}/${SCRIPT_NAME}"

    # Каталог назначения должен существовать и быть записываемым.
    if [[ ! -d "${BACKUP_DIR}" ]]; then
        mkdir -p -- "${BACKUP_DIR}" || die "Нет каталога бэкапов и не удалось создать: ${BACKUP_DIR}"
    fi
    [[ -w "${BACKUP_DIR}" ]] || die "Каталог бэкапов недоступен для записи: ${BACKUP_DIR}"

    # Создаём уникальный временный каталог и вешаем очистку.
    RUN_TMP="$(mktemp -d "${WORK_DIR}/${SCRIPT_NAME}.XXXXXX")" \
        || die "Не удалось создать временный каталог в ${WORK_DIR}"
    trap cleanup EXIT
    log_info "Рабочий каталог: ${RUN_TMP}"

    # Проверка подключения к серверу до начала работы — отделяет
    # проблему доступа (неверный пароль/хост) от ошибок конкретных баз.
    if ! psql -Atq -c 'SELECT 1;' >/dev/null 2> >(while IFS= read -r l; do log_error "psql: ${l}"; done); then
        die "Нет подключения к PostgreSQL (хост '${PGHOST}', пользователь '${PGUSER}'). Проверьте доступ/пароль."
    fi
    log_info "Подключение к PostgreSQL установлено (хост '${PGHOST}', пользователь '${PGUSER}')."

    # Определяем список баз.
    local db_list
    if [[ -n "${DATABASES}" ]]; then
        db_list="${DATABASES}"
        log_info "Список баз задан вручную: ${db_list}"
    else
        local exclude_sql=""
        local d
        for d in ${EXCLUDE_DATABASES}; do
            exclude_sql+="'${d}',"
        done
        exclude_sql="${exclude_sql%,}"
        db_list="$(psql -Atq -c \
            "SELECT datname FROM pg_database
             WHERE datistemplate = false AND datallowconn = true
               AND datname NOT IN (${exclude_sql:-''})
             ORDER BY datname;" 2>/dev/null)" \
            || die "Не удалось получить список баз."
        log_info "Базы определены автоматически: $(echo ${db_list} | tr '\n' ' ')"
    fi

    if [[ -z "${db_list// }" ]]; then
        log_warn "Не найдено ни одной базы для бэкапа. Завершение."
        exit 0
    fi

    # Обрабатываем базы по очереди. Ошибка одной не прерывает остальные.
    local db
    for db in ${db_list}; do
        TOTAL=$(( TOTAL + 1 ))
        if ! backup_database "${db}"; then
            FAILED=$(( FAILED + 1 ))
        fi
    done

    # Ротация старых бэкапов (если настроена).
    rotate_old_backups

    # Итог.
    local ok=$(( TOTAL - FAILED ))
    if [[ "${FAILED}" -eq 0 ]]; then
        log_info "Итог: успешно ${ok}/${TOTAL}. Все бэкапы созданы."
        log_info "==== ${SCRIPT_NAME}: завершено успешно ===="
        exit 0
    else
        log_error "Итог: успешно ${ok}/${TOTAL}, с ошибками ${FAILED}. См. сообщения выше."
        log_error "==== ${SCRIPT_NAME}: завершено с ошибками ===="
        exit 1
    fi
}

main "$@"
