# pg-backup — резервное копирование баз PostgreSQL

BASH-скрипт для регулярного резервного копирования всех (или выбранных) баз
PostgreSQL. Написан как для рабочего сервера: с логированием, обработкой
нештатных ситуаций, контролем свободного места и аккуратной уборкой за собой.

## Что делает скрипт

Для каждой базы по очереди:

1. **Определяет список баз** — автоматически (все пользовательские) или из конфига.
2. **Создаёт дамп** штатным `pg_dump`.
3. **Сжимает** дамп в `gzip`.
4. **Проверяет целостность** архива (`gzip -t`).
5. **Переносит** исправный архив в каталог бэкапов (`/backups`).

Имя готового файла: `<база>-<ГГГГММДД-ЧЧММСС>.sql.gz`.

## Ключевые свойства (production)

- **Логирование.** Каждый шаг по каждой базе пишется в журнал с отметкой времени
  и уровнем (`INFO`/`WARN`/`ERROR`). Сообщения короткие, по делу; в журнал
  попадает и итог по всему запуску.
- **Изоляция ошибок.** Сбой по одной базе не прерывает обработку остальных.
  При этом по «сломанной» базе дальнейшие шаги не выполняются: например, архив
  **не** создаётся, если дамп завершился ошибкой.
- **Никакого мусора.** Все промежуточные файлы пишутся во временный каталог
  запуска (`mktemp -d`), который удаляется при любом исходе (`trap … EXIT`),
  включая аварийное завершение. В `/backups` попадают только проверенные архивы.
- **Атомарность переноса.** Архив сначала копируется в `*.part`, повторно
  проверяется уже на целевом диске и только потом переименовывается в финальное
  имя. Под финальным именем никогда не окажется неполного/битого файла.
- **Контроль места.** Перед дампом проверяется свободное место на рабочем диске
  (с запасом от размера базы), перед переносом — на диске бэкапов.
- **Безопасность.** Пароль не передаётся в командной строке и не пишется в журнал.
  Используются `~/.pgpass` или переменная `PGPASSWORD`. Конфиг рассчитан на `chmod 600`.
- **Защита от гонок.** Параллельный запуск блокируется через `flock`.
- **Предполётные проверки.** Наличие утилит (`pg_dump`, `psql`, `gzip`, …),
  доступность журнала и каталога бэкапов, подключение к серверу — до начала работы.
- **Ротация** (опционально): удаление бэкапов старше N суток.

## Обрабатываемые нештатные ситуации

| Ситуация | Поведение |
|---|---|
| Неверный пароль / нет доступа к серверу | Останов до начала бэкапов, понятное сообщение в журнал |
| `pg_dump` завершился ошибкой | Логируется, архив **не** создаётся, переход к следующей базе |
| Повреждённый архив (`gzip -t`) | Архив удаляется, в `/backups` не попадает |
| Нет места на рабочем диске или на диске бэкапов | База пропускается с ошибкой в журнале |
| Сбой/прерывание скрипта | Временные файлы удаляются трапом, мусор не остаётся |

Код возврата: `0` — все базы успешно; `1` — была хотя бы одна ошибка.

## Требования

- `bash` 4+, `postgresql-client` (`pg_dump`, `psql`), `gzip`, `coreutils`,
  `findutils`, `util-linux` (`flock`).
- Пользователь с правом читать нужные базы (роль с `CONNECT` и доступом к данным;
  для полного дампа обычно достаточно прав владельца или суперпользователя/роли
  с `pg_read_all_data`).

## Установка

```bash
sudo install -m 0750 pg-backup.sh /usr/local/sbin/pg-backup.sh
sudo cp pg-backup.conf.example /etc/pg-backup.conf
sudo chmod 600 /etc/pg-backup.conf
sudo $EDITOR /etc/pg-backup.conf      # укажите подключение, BACKUP_DIR и т.д.

# Каталог бэкапов (отдельный диск/раздел) и журнал:
sudo mkdir -p /backups && sudo chown postgres:postgres /backups
sudo touch /var/log/pg-backup.log && sudo chown postgres:postgres /var/log/pg-backup.log
```

### Настройка доступа без пароля в командной строке

Вариант 1 — `~/.pgpass` (рекомендуется), права `600`:

```
# hostname:port:database:username:password
*:5432:*:backup:S3cretPass
```

Вариант 2 — переменная окружения:

```bash
export PGPASSWORD='S3cretPass'
```

## Запуск

```bash
# С конфигом по умолчанию (/etc/pg-backup.conf):
sudo -u postgres /usr/local/sbin/pg-backup.sh

# С указанием своего конфига:
sudo -u postgres /usr/local/sbin/pg-backup.sh /path/to/pg-backup.conf
```

### По расписанию (cron)

```cron
# каждый день в 02:30 от имени postgres
30 2 * * * postgres /usr/local/sbin/pg-backup.sh >/dev/null 2>&1
```

Скрипт сам пишет в журнал, поэтому stdout/stderr в cron можно гасить.

## Как проверить

### Быстрая проверка в Docker (ничего ставить не нужно)

```bash
# 1. Поднять PostgreSQL и наполнить тестовыми данными
docker run -d --name pg-test -e POSTGRES_PASSWORD=secret -p 5432:5432 postgres:16
sleep 5
docker exec -i pg-test psql -U postgres -c "CREATE DATABASE shop;"
docker exec -i pg-test psql -U postgres -d shop \
  -c "CREATE TABLE goods(id serial, name text); INSERT INTO goods(name) SELECT 'item'||g FROM generate_series(1,1000) g;"

# 2. Запустить бэкап против контейнера
export PGPASSWORD=secret
BACKUP_DIR=./backups LOG_FILE=./pg-backup.log WORK_DIR=/tmp \
PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres \
  bash pg-backup.sh /dev/null      # /dev/null = «конфига нет», берём значения из окружения

# 3. Посмотреть результат
cat ./pg-backup.log
ls -lh ./backups            # должны быть только *.sql.gz, без *.part и временных файлов
gzip -t ./backups/shop-*.sql.gz && echo "архив целый"
zcat ./backups/shop-*.sql.gz | head    # убедиться, что внутри SQL-дамп
```

### Проверка восстановления

```bash
docker exec -i pg-test psql -U postgres -c "CREATE DATABASE shop_restore;"
zcat ./backups/shop-*.sql.gz | docker exec -i pg-test psql -U postgres -d shop_restore
docker exec -i pg-test psql -U postgres -d shop_restore -c "SELECT count(*) FROM goods;"  # 1000
```

### Проверка нештатных ситуаций

```bash
# Неверный пароль -> останов до бэкапов, ошибка в журнале:
PGPASSWORD=wrong BACKUP_DIR=./backups LOG_FILE=./pg-backup.log \
PGHOST=127.0.0.1 PGUSER=postgres bash pg-backup.sh /dev/null; echo "rc=$?"

# Несуществующая база -> ошибка дампа, архив не создаётся, остальные базы обрабатываются:
DATABASES="shop no_such_db" PGPASSWORD=secret BACKUP_DIR=./backups \
LOG_FILE=./pg-backup.log PGHOST=127.0.0.1 PGUSER=postgres bash pg-backup.sh /dev/null
grep -E "ERROR|Итог" ./pg-backup.log
```

После любого из сценариев убедитесь, что в `WORK_DIR` не осталось каталогов
`pg-backup.sh.XXXXXX`, а в `BACKUP_DIR` нет файлов `*.part`.

### Очистка

```bash
docker rm -f pg-test
```

## Параметры конфигурации

Все параметры задаются в конфиге (`/etc/pg-backup.conf`) или через переменные
окружения. Полный список с описанием — в [pg-backup.conf.example](pg-backup.conf.example).

| Параметр | По умолчанию | Назначение |
|---|---|---|
| `BACKUP_DIR` | `/backups` | Каталог готовых бэкапов (отдельный диск) |
| `LOG_FILE` | `/var/log/pg-backup.log` | Файл журнала |
| `WORK_DIR` | `/tmp` | Рабочий каталог для временных дампов |
| `PGHOST` / `PGPORT` / `PGUSER` | сокет / `5432` / `postgres` | Подключение |
| `DATABASES` | (пусто = все) | Явный список баз через пробел |
| `EXCLUDE_DATABASES` | `postgres template0 template1` | Исключения при автоопределении |
| `RETENTION_DAYS` | `0` (не удалять) | Хранение бэкапов, суток |
| `SIZE_FACTOR` | `1.5` | Множитель оценки места под дамп |
| `MIN_FREE_BYTES` | `104857600` | Жёсткий минимум свободного места, байт |

## Структура репозитория

```
.
├── pg-backup.sh              # сам скрипт
├── pg-backup.conf.example    # пример конфига
└── README.md                 # этот файл
```
