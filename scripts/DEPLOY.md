# Регламент деплоя SIEM Source Tracker

> **Легаси-регламент.** Основной способ деплоя теперь — просто `docker compose up -d`
> на prod-хосте (см. README в корне репозитория). Скрипты этого регламента
> (`deploy-prod.ps1`, `deploy_app.sh`) сохранены в `scripts/` и пока не удаляются.
>
> Реальные значения prod-хоста, пользователя и пути к SSH-ключу **намеренно не
> хранятся в этом публичном репозитории** — в примерах ниже используются
> плейсхолдеры `<prod-host>`, `<prod-user>`, `C:\path\to\...`; реальные значения
> передаются параметрами `deploy-prod.ps1` (`-ProdHost`/`-ProdUser`/`-SshKey`).

## 1. Назначение

Документ описывает порядок доставки доработок приложения **SIEM Source Tracker** с локальной dev-машины Windows на удаленный Linux-хост в корпоративной лаборатории.

Цель регламента:

- обновлять приложение без потери данных;
- не собирать приложение на prod-хосте;
- перед каждым обновлением делать резервную копию БД;
- применять миграции Prisma штатным способом;
- иметь возможность повторить деплой с уже запушенного в реестр образа;
- иметь возможность отката.

---

## 2. Общая схема

```text
Windows dev
  ├─ разработка
  ├─ проверка локально
  ├─ docker build -t ngmaibulat/usiem-tracker:<tag> -t ngmaibulat/usiem-tracker:latest .
  └─ docker push (оба тега)             # в реестр (Docker Hub)

Linux prod
  ├─ mariadb-dump БД (оба плана)
  ├─ docker compose pull app            # тянет :latest из реестра
  ├─ docker compose up -d               # приложение само применяет миграции при старте
  └─ проверка приложения
```

Prod всегда запускает тег **`latest`** (захардкожен в `docker-compose.yml`);
версионный тег `<tag>` пушится рядом с ним и служит для отката (см. раздел 20).

Образ доставляется через **реестр** (`docker push` на dev → `docker compose
pull` на prod), а не tar-архивом. Образ `ngmaibulat/usiem-tracker` **публичный**,
поэтому prod-хосту `docker login` не нужен; для `docker push` на dev-машине
логин в реестр под этим namespace обязателен.

Если деплой прервался уже после `docker push`, повторный запуск можно выполнить
без пересборки — образ уже в реестре:

```powershell
-NoBuild
```

В этом режиме `docker build`/`docker push` не выполняются — prod просто заново
подтянет текущий `latest` из реестра.

---

## 3. Структура prod-директории

На Linux prod приложение размещено в:

```bash
/opt/siem-source-tracker
```

Рекомендуемая структура:

```text
/opt/siem-source-tracker/          # = содержимое репозитория siem-tracker-deploy
  docker-compose.yml
  nginx/
    conf.d/app.conf                # справочный шаблон (НЕ монтируется — см. §6)
  .env
  deploy_app.sh
  backups/
```

Содержимое репозитория **siem-tracker-deploy** (`docker-compose.yml`, `nginx/` и
`scripts/deploy_app.sh`) копируется в `/opt/siem-source-tracker/` (скрипт — в корень
app-каталога, не в подкаталог `scripts/`), поэтому compose
запускается без флага `-f` (`docker-compose.yml` берется по умолчанию), а
`deploy_app.sh` оказывается по ожидаемому пути. Каталог `releases/` для
tar-архивов больше не нужен — образ тянется из реестра.

Назначение каталогов:

| Путь | Назначение |
|---|---|
| `/opt/siem-source-tracker/docker-compose.yml` | Compose-конфигурация prod-окружения (из репозитория siem-tracker-deploy) |
| `/opt/siem-source-tracker/.env` | Runtime-переменные приложения |
| `/opt/siem-source-tracker/deploy_app.sh` | Скрипт деплоя на Linux prod (из репозитория siem-tracker-deploy) |
| `/opt/siem-source-tracker/backups/` | Дампы MariaDB (оба плана) перед деплоем; сюда же приложение пишет ночные архивы полного бэкапа (FR-95) |

Данные БД — оба плана (домен `siem_source_tracker` и control
`siem_source_tracker_control`) на одном сервере MariaDB — хранятся в Docker volume:

```text
siem-source-tracker_mariadb_master_data
```

Имя тома осталось от прежней схемы (master + 2 реплики) и намеренно не
переименовано: новое имя выдало бы существующей установке пустую БД.

---

## 4. Что запрещено на prod

Не выполнять без осознанной необходимости:

```bash
docker compose down -v
```

```bash
docker volume rm siem-source-tracker_mariadb_master_data
```

```bash
pnpm exec prisma migrate reset
```

```bash
docker system prune --volumes
```

Эти команды могут удалить данные БД.

---

## 5. Prod `.env`

Файл:

```bash
/opt/siem-source-tracker/.env
```

Пример:

```env
COMPOSE_PROJECT_NAME=siem-source-tracker
# APP_SECRET здесь больше не нужен: приложение генерирует стойкий секрет при
# первом же старте и хранит его в реестре подключений (том `app_data`).
# compose-файл эту переменную не пробрасывает.
# Необязательно: APP_URL и TARGET_DATE оба задаются Мастером первоначальной
# настройки (/setup) при первом запуске и сохраняются в БД/реестре — задавайте
# их здесь только если нужно зафиксировать стабильное значение между
# перезапусками (пустое значение переменной равносильно её отсутствию).
# TARGET_DATE=2026-06-15
# APP_URL=https://siem.example.local
# Необязательно: мастер-ключ Meilisearch. Сервис стартует с MEILI_ENV=development
# (только внутренняя сеть, порт не публикуется), поэтому работает и без ключа —
# без собственной аутентификации Meilisearch. Задайте, если нужна аутентификация
# запросов к Meilisearch. Сгенерировать: openssl rand -base64 32
# MEILI_MASTER_KEY=your-meili-master-key
# Необязательно: общий секрет для cron-эндпоинта ежедневных снапшотов (FR-14).
# SNAPSHOT_TOKEN=your-snapshot-token
```

Шаблон со всеми ключами лежит в этом репозитории — `example.env`
(`cp example.env .env`). Тег образа в `.env` не задаётся: compose-файл
запускает `ngmaibulat/usiem-tracker:latest` (оставшаяся от старых версий строка
`APP_IMAGE_TAG=` в prod `.env` безвредна — её можно удалить).

Назначение переменных:

| Переменная | Назначение |
|---|---|
| `COMPOSE_PROJECT_NAME` | фиксирует имя Docker Compose проекта |
| ~~`APP_SECRET`~~ | больше не задаётся: генерируется приложением при первом старте и хранится в реестре подключений |
| `TARGET_DATE` | (опц.) целевой срок прогноза — задаётся Мастером настройки; переменная нужна только чтобы зафиксировать значение |
| `APP_URL` | (опц.) публичный HTTPS-адрес (для ссылок в письмах) — за nginx это `https://<host>`; задаётся Мастером настройки, переменная нужна только чтобы зафиксировать значение |
| `MEILI_MASTER_KEY` | (опц.) мастер-ключ Meilisearch — сервис работает и без него (`MEILI_ENV=development`) |
| `SNAPSHOT_TOKEN` | (опц.) секрет cron-эндпоинта ежедневных снапшотов |

---

## 6. Prod `docker-compose.yml`

Prod-конфигурация хранится в этом репозитории (siem-tracker-deploy: файл
`docker-compose.yml` вместе с `nginx/`). Скопируйте содержимое
репозитория на prod в `/opt/siem-source-tracker/` и запускайте `docker compose` из
этого каталога (файл `docker-compose.yml` берется по умолчанию, флаг `-f` не
нужен).

Топология: **nginx (TLS) → app → mariadb (оба плана) + redis + squid +
meilisearch + minio + scheduler**. Порты наружу публикует **только nginx**
(80/443); `app`, `mariadb`, `redis` и остальные доступны лишь во внутренней сети
compose. Приложение запускается из **публичного образа реестра
`ngmaibulat/usiem-tracker:latest`** (`docker compose pull` на prod,
сборка и `docker push` на dev — см. остальные разделы); этот файл ничего не
собирает.

Сервисы файла:

| Сервис | Назначение |
|---|---|
| `mariadb` | MariaDB, один узел, оба плана (`siem_source_tracker` + `siem_source_tracker_control`), том `mariadb_master_data`, сетевой алиас `mariadb-master` (для установок, чей реестр подключений хранит этот хост), healthcheck `SELECT 1` |
| `redis` | Опциональный кэш, том `redis_data`, healthcheck `redis-cli ping` |
| `meilisearch` | Поисковый движок, том `meili_data`, только внутренняя сеть. Полнотекстовый поиск по комментариям источников и feature requests (`MEILI_URL`/`MEILI_MASTER_KEY` на сервисе `app`); при недоступности приложение прозрачно откатывается на подстрочный поиск в БД. Стартует с `MEILI_ENV=development`, поэтому `MEILI_MASTER_KEY` необязателен |
| `app` | Приложение из образа `ngmaibulat/usiem-tracker:latest`, том `app_data` + bind-mount `./backups` (FR-95) + тома `proxy_conf` + `proxy_certs` + `nginx_logs` (ro) + `squid_logs` (ro) + `app_logs`, без публикации портов; исходящий HTTP/HTTPS идёт через `squid` (`HTTP_PROXY`/`HTTPS_PROXY`) |
| `nginx` | Реверс-прокси, терминирует TLS, публикует 80/443; конфиг и сертификаты читает из общих томов `proxy_conf` / `proxy_certs`, логи пишет в том `nginx_logs` |
| `squid` | Исходящий (egress) форвард-прокси (FR-32): через него идут все внешние HTTP/HTTPS-запросы приложения (Telegram, мониторинг доступности, проверка обновлений пакетов, импорт календаря). Конфиг `./squid/squid.conf` (ro), журналы — том `squid_logs`. Портов не публикует; его остановка не блокирует приложение — исходящие функции деградируют |

**Конфигурация nginx и сертификаты — через общие тома (генерирует мастер
настройки).** Bind-монтирования `./nginx/conf.d` и `./nginx/certs` больше нет;
вместо них четыре именованных тома:

| Том | app (запись) | nginx (чтение) | Содержимое |
|---|---|---|---|
| `proxy_conf` | `/app/nginx` | `/etc/nginx/conf.d` (ro) | `app.conf` — конфиг, сгенерированный мастером настройки |
| `proxy_certs` | `/app/tls` | `/etc/nginx/certs` (ro) | `cert.pem` + `key.pem` из шага «TLS» мастера |
| `nginx_logs` | `/app/nginx-logs` (ro, `NGINX_LOG_DIR`) | `/var/log/nginx` (`nocopy`) | access.log / error.log как обычные файлы; приложение читает их в просмотрщике журналов `/admin/logs` (только ADMIN). **`nocopy` обязателен**: пустой named volume при первом использовании инициализируется содержимым каталога из образа, а nginx-образ держит там `access.log -> /dev/stdout` и `error.log -> /dev/stderr` — без `nocopy` эти симлинки попадают в том, nginx пишет в stdout контейнера, том остаётся пустым, и `/admin/logs` бесконечно показывает «журнал пуст». Команда сервиса `nginx` дополнительно пересоздаёт оба файла (`rm -f` + `touch` + `chmod 644`), чтобы вылечить тома, уже инициализированные прежними версиями стека |
| `squid_logs` | `/app/squid-logs` (ro, `SQUID_LOG_DIR`) | squid: `/var/log/squid` | access.log / cache.log исходящего прокси; те же вкладки `/admin/logs`. HTTPS отображается строками `CONNECT host:443` (SSL-bump нет намеренно) |
| `app_logs` | `/app/logs` | — | зарезервирован (приложение пишет в stdout) |

Как это работает:

1. **Первый запуск.** Entrypoint приложения создает временный HTTP-конфиг
   (`app.conf`) в `proxy_conf`, поэтому мастер настройки доступен по
   `http://<host>/` (порт 80) еще до появления сертификатов.
2. **Мастер настройки.** Шаг «TLS» записывает `cert.pem`/`key.pem` в
   `proxy_certs`; шаг «Сводка» генерирует боевой `app.conf` (имена серверов из
   `APP_URL` + SAN сертификата, апстрим `app:3000`) и дает скачать отчет и конфиг.
3. **Применение.** Ничего делать не нужно: nginx сам подхватывает новый
   конфиг и сертификат в течение 15 секунд — сторожевой цикл в его `command:`
   считает контрольную сумму `app.conf`, пары сертификатов и адреса, в который
   резолвится `app`, и перезагружается при любом изменении (с проверкой
   `nginx -t`). Ручной `nginx -s reload` больше не требуется.

> **Миграция существующей установки.** Файлы `fullchain.pem`/`privkey.pem` из
> старого каталога `nginx/certs/` при обновлении не подхватятся: скопируйте их в
> том как `cert.pem`/`key.pem` (`docker compose cp` в контейнер `app` по путям
> `/app/tls/cert.pem` и `/app/tls/key.pem`) либо заново пройдите шаг «TLS»
> мастера. Ручной установки без мастера больше нет: каталог `nginx/` (справочный
> конфиг и скрипт `generate-self-signed.sh`) из репозитория удален — TLS выдает
> только мастер, а для быстрой проверки достаточно HTTP на порту 80. На хостах,
> развернутых раньше, остаточный `/opt/siem-source-tracker/nginx/` ничем не
> монтируется и удаляется вручную (`rm -rf`).

Так как доступ теперь идет через nginx, адрес хоста в письмах со ссылками
берется из значения, сохраненного на шаге «App URL» мастера настройки — вводите
его там **с HTTPS**, например `https://siem.example.local`. Переменная `APP_URL`
в `.env` не обязательна: задавайте ее только если нужно зафиксировать значение
поверх того, что сохранено мастером, например `APP_URL=https://siem.example.local`.

> **Об образе и пользователе.** Образ запускается под непривилегированным
> пользователем `node` (uid 1000), имеет `HEALTHCHECK` на `/api/health` и содержит
> `mariadb-client` (`mariadb-dump`) — это нужно для ночного полного бэкапа
> (FR-95). Том `app_data` и каталог `./backups` принадлежат `node`.

Сначала вытянуть свежий `latest` из реестра (`run`/`up` ниже всё равно
подтянут отсутствующий образ, но явный `pull` нагляднее — и без него уже
скачанный старый `latest` не обновится):

```bash
cd /opt/siem-source-tracker
docker compose pull app
```

Миграции схемы применяются самим приложением при каждом запуске (FR-47) — оно
мигрирует **оба плана**, ориентируясь на подключения, реально разрешенные
SQLite-реестром (а не на `DB_MARIADB_URL` — так что
переключение активного подключения в реестре подхватывается тем же
механизмом, без отдельного шага под конкретную БД), защищено advisory
lock'ом от параллельного старта нескольких контейнеров и никогда не роняет
запуск сам по себе — реальный gate остается за проверкой обязательных таблиц
сразу после. Отключается через `AUTO_MIGRATE=off` (тогда приложение лишь
предупреждает в логе о неприменённых миграциях). Отдельного сервиса/шага
`migrate` в этом репозитории больше нет.
Сида админа тоже нет: на чистой установке (нет учётных записей) приложение
запускает **Мастер первоначальной настройки** (`/setup`), где создаётся первый
администратор и задаются APP_URL / SMTP / целевая дата / TLS — схема при этом
создаётся самим мастером, независимо от механизма выше.

Поднять весь стек (nginx + app + mariadb + redis + squid + meilisearch + minio + scheduler):

```bash
cd /opt/siem-source-tracker
docker compose up -d
```

Достаточно одной команды `docker compose up -d app` — приложение само
применит все ожидающие миграции при старте, до того как начнет отвечать на
запросы.

> **Обновление установки со схемы master + 2 реплики + Postgres.** Это
> обычный деплой — том данных и хост `mariadb-master` в реестре сохраняются, —
> но старые контейнеры и тома требуют решения. Порядок (свежий бэкап FR-95
> заранее, `up -d --remove-orphans`, проверка, затем — по желанию — удаление
> осиротевших томов `postgres_data`/`mariadb_slave*_data`) описан в
> `labs/default/README.md`, раздел «Upgrading an install from the
> master+replicas layout».

В prod-версии не должно быть `build: .` — prod-хост использует готовый Docker
image, а не собирает приложение локально. Проверка:

```bash
cd /opt/siem-source-tracker
docker compose config | grep build
```

Если команда ничего не вывела — `build` отсутствует.

---

## 7. Dev `.dockerignore`

В корне проекта есть файл `.dockerignore` (в git) — отдельно создавать его не
нужно, актуальное содержимое всегда смотрите в репозитории. Он, в частности:

- исключает `node_modules`, `.svelte-kit`, `apps/sveltekit/build`, `.git`, `.env`/`.env.*` (шаблон
  `example.env` под них не попадает и остаётся в контексте), бэкапы/архивы, каталог `data` (SQLite-реестр с секретами), корневые
  `docker-compose*.yml` из build-контекста (prod-стек — compose + `nginx/` +
  сертификаты + deploy-скрипты — теперь живет в отдельном репозитории
  siem-tracker-deploy и в контекст не попадает);
- **сохраняет** `CHANGELOG.md` и `docs/` в образе — страница `/changelog` (и
  `/help`/`/deployment`) читают эти файлы из файловой системы приложения, поэтому
  при правке правил исключения `*.md` обязательно оставляйте исключения
  `!CHANGELOG.md` и `!docs/`.

---

## 8. SSH-доступ с Windows dev на Linux prod

PowerShell-скрипт использует системные команды Windows:

```powershell
ssh
scp
```

Проверить, какой SSH используется:

```powershell
Get-Command ssh
Get-Command scp
```

Обычно ожидается:

```text
C:\Windows\System32\OpenSSH\ssh.exe
C:\Windows\System32\OpenSSH\scp.exe
```

Проверить подключение по ключу:

```powershell
ssh -i "C:\path\to\.ssh\id_ed25519" <prod-user>@<prod-host>
```

Проверить подключение в режиме, который использует deploy-скрипт:

```powershell
ssh -i "C:\path\to\.ssh\id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes <prod-user>@<prod-host> "echo ok"
```

Ожидаемый результат:

```text
ok
```

Проверить `scp`:

```powershell
scp -i "C:\path\to\.ssh\id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes .\scripts\deploy-prod.ps1 <prod-user>@<prod-host>:/tmp/
```

---

## 9. Настройка прав на приватный SSH-ключ Windows

Если Windows OpenSSH пишет:

```text
WARNING: UNPROTECTED PRIVATE KEY FILE!
Bad permissions.
```

нужно ограничить права на файл ключа.

Отключить наследование:

```powershell
icacls "C:\path\to\.ssh\id_ed25519" /inheritance:r
```

Убрать лишние группы:

```powershell
icacls "C:\path\to\.ssh\id_ed25519" /remove "BUILTIN\Users"
icacls "C:\path\to\.ssh\id_ed25519" /remove "Authenticated Users"
icacls "C:\path\to\.ssh\id_ed25519" /remove "Everyone"
```

Узнать имя текущего пользователя:

```powershell
whoami
```

Выдать права текущему пользователю, подставив результат `whoami`:

```powershell
icacls "C:\path\to\.ssh\id_ed25519" /grant:r "DESKTOP-XXXX\username:(F)"
```

Проверить:

```powershell
icacls "C:\path\to\.ssh\id_ed25519"
```

В выводе не должно быть:

```text
BUILTIN\Users
Authenticated Users
Everyone
```

---

## 10. Passwordless sudo для deploy-скрипта

На prod-хосте `deploy-prod.ps1` вызывает:

```bash
sudo -n /opt/siem-source-tracker/deploy_app.sh ...
```

`sudo -n` не спрашивает пароль. Если passwordless sudo не настроен, деплой завершится ошибкой.

Настроить:

```bash
sudo visudo -f /etc/sudoers.d/siem-source-tracker-deploy
```

Содержимое:

```sudoers
<prod-user> ALL=(root) NOPASSWD: /opt/siem-source-tracker/deploy_app.sh *
```

Права:

```bash
sudo chmod 440 /etc/sudoers.d/siem-source-tracker-deploy
```

Проверка:

```bash
sudo -n /opt/siem-source-tracker/deploy_app.sh
```

Ожидаемый результат — сообщение usage, но без запроса пароля:

```text
Usage: /opt/siem-source-tracker/deploy_app.sh <image_tag>
```

---

## 11. Linux prod `deploy_app.sh`

Скрипт версионируется в этом репозитории — `scripts/deploy_app.sh` — и копируется на
prod вместе с остальным содержимым репозитория, поэтому оказывается по пути:

```bash
/opt/siem-source-tracker/deploy_app.sh
```

Актуальное содержимое всегда смотрите в репозитории (`scripts/deploy_app.sh`).
Сигнатура и порядок шагов:

```text
Usage: deploy_app.sh [image_tag]   # тег — только метка (по умолчанию latest)

1. up -d --remove-orphans mariadb + ожидание SELECT 1
2. mariadb-dump (оба плана) → backups/siem_source_tracker_before_<tag>_<ts>.sql.gz
3. docker compose pull app         # тянет ngmaibulat/usiem-tracker:latest из реестра
4. docker compose up -d --remove-orphans   # поднять весь стек (app мигрирует себя сам при старте)
```

Аргумент `[image_tag]` **не выбирает запускаемый образ** (стек всегда работает
на `latest`) — он лишь попадает в имя файла бэкапа и в итоговый отчёт скрипта.

Образ публичный, поэтому prod-хосту `docker login` не нужен. Tar-архивов и
каталога `releases/` больше нет — `docker load` заменен на `docker compose pull`.

Выдать права (после копирования из репозитория):

```bash
chmod +x /opt/siem-source-tracker/deploy_app.sh
```

---

## 12. Windows dev `deploy-prod.ps1`

Скрипт версионируется в этом репозитории — `deploy-prod.ps1` (запускается с
dev-машины). Build-контекст — корень репозитория приложения `siem-tracker`
(по умолчанию — соседний каталог рядом с этим репозиторием; переопределяется
параметром `-AppRepo`), скрипт сам в него переходит. Актуальное содержимое смотрите в репозитории.

Параметры и шаги:

```text
deploy-prod.ps1 [-ProdHost] [-ProdUser] [-SshKey] [-ImageTag <tag>] [-NoBuild]

Build + push (по умолчанию):
  1. docker build --no-cache -t ngmaibulat/usiem-tracker:<tag>
                             -t ngmaibulat/usiem-tracker:latest .  # контекст = корень
  2. docker push обоих тегов                                       # нужен docker login
  3. ssh sudo -n /opt/siem-source-tracker/deploy_app.sh <tag>

-NoBuild:
  пропускает build/push — prod заново подтянет текущий latest из реестра
  (redeploy). Для отката на старый тег сначала перенаправьте latest в реестре —
  см. раздел 20.
```

`-ImageTag` по умолчанию — UTC-таймстамп (`yyyyMMdd-HHmmss`). Tar-архивов, `scp`
и `releases/` больше нет: образ доставляется через `docker push` → `docker
compose pull`. Перед первым `push` выполните `docker login` под namespace
`ngmaibulat`.

---

## 13. Подготовка доработки на Windows dev

Перейти в проект:

```powershell
cd C:\path\to\siem-tracker-deploy
```

Если менялась Prisma schema (**домен** — `prisma/schema.prisma`), создать миграцию:

```powershell
pnpm.cmd exec prisma migrate dev --name <migration_name>
```

Пример:

```powershell
pnpm.cmd exec prisma migrate dev --name add_source_hold_status
```

Для control-плана (`prisma/control.prisma`) миграция создаётся так:

```powershell
pnpm.cmd run prisma:migrate:control   # prisma migrate dev --config prisma.control.config.ts
```

Чтобы применить оба плана и засеять данные одной командой (dev-БД должна быть
поднята — `docker compose up -d mariadb` в `containers/default` app-репозитория):

```powershell
pnpm.cmd run migrate:dev   # migrate dev (домен + control)
```

`migrate:dev` применяет миграции обоих планов. Сида админа больше нет: при первом
запуске без учётных записей приложение открывает **Мастер первоначальной настройки**
(`/setup`), где создаётся первый администратор. Демо-источников/каталога агентов
тоже нет — их заводят через UI.

Если реестр подключений (FR-31) указывает на несмигрированную схему и приложение
падает на старте, выровнять его под `DB_MARIADB_URL` и получить рабочую БД одной
командой (пересоздаёт данные домена, идемпотентно):

```powershell
pnpm.cmd run dev:reset   # registry:reset + migrate reset --force (домен) + migrate deploy (control) + сид админа
```

Сгенерировать Prisma Client:

```powershell
pnpm.cmd exec prisma generate
```

Проверить production build локально:

```powershell
pnpm.cmd run build
```

Запустить dev-режим:

```powershell
pnpm.cmd run dev
```

Открыть:

```text
http://localhost:3000
```

Остановить dev-сервер:

```powershell
Ctrl + C
```

---

## 14. Обычный деплой с новой сборкой

Из папки проекта:

```powershell
cd C:\path\to\siem-tracker-deploy
```

Однократно (если ещё не выполнен) — логин в реестр под namespace `ngmaibulat`:

```powershell
docker login
```

Запуск (из корня этого репозитория):

```powershell
powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\scripts\deploy-prod.ps1 -ProdHost <prod-host> -ProdUser <prod-user> -SshKey "C:\path\to\.ssh\id_ed25519"
```

Что сделает скрипт:

```text
1. Соберет Docker image с тегами <tag> и latest (контекст = корень репо).
2. Запушит оба тега в реестр (docker push).
3. Проверит SSH-соединение.
4. Запустит удаленный deploy_app.sh <tag> (тег — метка для бэкапа/отчёта).
5. На prod будет сделан дамп MariaDB (оба плана).
6. На prod будет выполнен docker compose pull app (свежий latest из реестра).
7. Будет поднят стек (docker compose up -d) — приложение само применит
   ожидающие миграции при старте.
```

Тег по умолчанию — UTC-таймстамп; задать явный можно через `-ImageTag <tag>`.

---

## 15. Повторный деплой уже запушенного образа

Используется, если предыдущий запуск собрал и **запушил** образ, но завис/упал
на SSH или удаленном деплое — пересобирать не нужно. Флаг `-NoBuild` пропускает
`docker build`/`docker push`; prod заново подтянет текущий `latest` из реестра:

```powershell
powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\scripts\deploy-prod.ps1 -ProdHost <prod-host> -ProdUser <prod-user> -SshKey "C:\path\to\.ssh\id_ed25519" -NoBuild -ImageTag "20260528-175131"
```

(`-ImageTag` здесь — только метка для имени бэкапа.) Для **отката** на ранее
запушенный тег сначала перенаправьте `latest` на него в реестре, затем запустите
этот же режим — см. раздел 20.

---

## 16. Ручной деплой без PowerShell-скрипта

Если нужно обойти PowerShell-скрипт, можно выполнить шаги вручную.

Собрать и запушить образ (из корня репозитория; тег `latest` обязателен — именно
его запускает prod, версионный тег нужен для отката):

```powershell
docker build --no-cache -t ngmaibulat/usiem-tracker:20260528-175131 -t ngmaibulat/usiem-tracker:latest .
docker push ngmaibulat/usiem-tracker:20260528-175131
docker push ngmaibulat/usiem-tracker:latest
```

Запустить deploy на prod (тянет образ из реестра, без scp):

```powershell
ssh -i "C:\path\to\.ssh\id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 <prod-user>@<prod-host> "sudo -n /opt/siem-source-tracker/deploy_app.sh 20260528-175131"
```

---

## 17. Проверка после деплоя

Открыть приложение (через nginx, по HTTPS):

```text
https://<prod-host>
```

Проверить в UI:

```text
1. Приложение открывается.
2. Логин работает.
3. Дашборд отображается.
4. Источники на месте.
5. Карточки источников открываются.
6. Сохранение карточки работает.
7. Прогноз считается.
8. Экспорт отчета работает.
9. Версия приложения соответствует ожидаемой.
10. Change log открывается.
```

Проверить на prod через SSH:

```bash
ssh -i "C:\path\to\.ssh\id_ed25519" <prod-user>@<prod-host>
```

```bash
cd /opt/siem-source-tracker
docker compose ps
docker compose logs --tail=100 app
docker compose logs --tail=50 nginx
```

Проверить HTTP/HTTPS с prod-хоста (`-k` — для самоподписанного сертификата):

```bash
curl -I http://localhost            # ожидается 301 → https
curl -kI https://localhost          # ожидается ответ приложения
curl -k https://localhost/api/health  # {"status":"ok","db":true,...}
```

---

## 18. Проверка MariaDB

На prod (пароль передаётся через окружение контейнера, не в argv):

```bash
cd /opt/siem-source-tracker
docker compose exec mariadb sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb -uroot -e "SELECT 1"'
```

Проверить количество источников:

```bash
docker compose exec mariadb sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb -uroot -e "SELECT count(*) FROM siem_source_tracker.source"'
```

---

## 19. Где лежат backups

Перед каждым деплоем `deploy_app.sh` создает backup:

```text
/opt/siem-source-tracker/backups/
```

Имя файла:

```text
siem_source_tracker_before_<IMAGE_TAG>_<DATE_TIME>.sql.gz
```

Пример:

```text
siem_source_tracker_before_20260528-175131_2026-05-28_16-14-31.sql.gz
```

Проверить:

```bash
ls -lh /opt/siem-source-tracker/backups/
```

---

## 20. Rollback приложения

Prod всегда запускает `latest`, поэтому откат = **перенаправить `latest` в
реестре на предыдущий рабочий версионный тег** (каждый деплой пушит такой тег
рядом с `latest`), после чего повторно прогнать деплой. На dev-машине,
без пересборки и без скачивания образа (манифест переписывается в реестре):

```powershell
docker buildx imagetools create -t ngmaibulat/usiem-tracker:latest ngmaibulat/usiem-tracker:<предыдущий_рабочий_тег>
```

Затем с dev-машины (сделает backup, подтянет перенаправленный `latest`,
применит миграции и поднимет стек):

```powershell
powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\scripts\deploy-prod.ps1 -ProdHost <prod-host> -ProdUser <prod-user> -SshKey "C:\path\to\.ssh\id_ed25519" -NoBuild -ImageTag "<предыдущий_рабочий_тег>"
```

Либо вручную на prod (после перенаправления `latest` в реестре):

```bash
cd /opt/siem-source-tracker
docker compose pull app
docker compose up -d app
```

Посмотреть, какие версионные теги уже подтянуты локально на prod:

```bash
docker images | grep usiem-tracker
```

> Откат образа не откатывает схему БД (миграции односторонние). Если новая версия
> применила миграцию, несовместимую со старым образом, откатывайте и БД — см.
> раздел 21.

Проверить:

```bash
docker compose logs --tail=100 app
curl -kI https://localhost   # приложение доступно только через nginx
```

---

## 21. Rollback БД

Откат БД выполнять только если миграция или новая версия повредила данные.

Остановить app:

```bash
cd /opt/siem-source-tracker
docker compose stop app
```

Восстановить backup (дамп содержит **оба** плана — восстановление откатывает на
момент деплоя и control-план: пользователей, сессии, аудит):

```bash
gunzip -c /opt/siem-source-tracker/backups/<backup_file>.sql.gz \
  | docker compose exec -T mariadb sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb -uroot'
```

Запустить app:

```bash
docker compose up -d app
```

Проверить:

```bash
docker compose logs --tail=100 app
```

---

## 22. Диагностика зависания SSH

Если скрипт завис на шаге:

```text
Checking SSH connectivity
```

или на любой SSH-команде (в т.ч. `Running remote deploy`), проверить вручную:

```powershell
ssh -vvv -i "C:\path\to\.ssh\id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes <prod-user>@<prod-host> "echo ok"
```

Проверить доступность порта 22:

```powershell
Test-NetConnection <prod-host> -Port 22
```

Ожидаемо:

```text
TcpTestSucceeded : True
```

Проверить ping:

```powershell
ping <prod-host>
```

---

## 23. Самый короткий порядок деплоя

### Вариант A. Новый build + push + deploy

```powershell
cd C:\path\to\siem-tracker-deploy
pnpm.cmd run build   # локальная проверка сборки (опционально)
powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\scripts\deploy-prod.ps1 -ProdHost <prod-host> -ProdUser <prod-user> -SshKey "C:\path\to\.ssh\id_ed25519"
```

### Вариант B. Повторить с уже запушенного тега

```powershell
cd C:\path\to\siem-tracker-deploy
powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\scripts\deploy-prod.ps1 -ProdHost <prod-host> -ProdUser <prod-user> -SshKey "C:\path\to\.ssh\id_ed25519" -NoBuild -ImageTag "20260528-175131"
```

### Проверка

```text
Открыть https://<prod-host> (через nginx) и проверить приложение.
```

### Логи prod, если что-то не так

```bash
ssh <prod-user>@<prod-host>
cd /opt/siem-source-tracker
docker compose logs --tail=200 app
```
