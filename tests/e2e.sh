#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:-freescout-custom}"
# mariadb, or pgsql as in the preprod and the production.
DB_TYPE="${2:-mariadb}"
APP_URL=http://localhost:8080
APP_CONTAINER=freescout-e2e-app
DB_CONTAINER=freescout-e2e-db
NETWORK=freescout-e2e
VOLUME=freescout-e2e-data
ADMIN_EMAIL=admin@example.com
# Spaces, '#', '&' and '${…}' exercise the quoting of values written to .env.
ADMIN_PASS='Admin pass #1 & more'
# shellcheck disable=SC2016 # ${HOME} is part of the password.
DB_PASS='db pass #1 & ${HOME} more'
PROBE_MODULE_MANIFEST='{"name": "E2eProbe", "alias": "e2eprobe", "description": "", "version": "1.0.0",
"author": "e2e", "authorUrl": "https://example.com", "license": "AGPL-3.0", "keywords": [], "active": 0,
"order": 0, "providers": [], "aliases": {}, "files": [], "requires": []}'
DROPPED_MODULE_MANIFEST=$(sed 's/E2eProbe/E2eDropped/; s/e2eprobe/e2edropped/;
    s/"providers": \[\]/"providers": ["Modules\\\\E2eDropped\\\\Providers\\\\E2eDroppedServiceProvider"]/' <<<"${PROBE_MODULE_MANIFEST}")
DROPPED_MODULE_PROVIDER='<?php
namespace Modules\E2eDropped\Providers;

class E2eDroppedServiceProvider extends \Illuminate\Support\ServiceProvider
{
    public function register()
    {
    }
}'
LOG_PROBE_PATH=/var/www/html/public/e2e-log-probe.php
# Logs a debug entry through Laravel as an error report does: a long message and an exception.
# shellcheck disable=SC2016 # $app belongs to the PHP code.
LOG_PROBE='<?php
require "/var/www/html/vendor/autoload.php";
$app = require "/var/www/html/bootstrap/app.php";
$app->bootstrapWith([
    Illuminate\Foundation\Bootstrap\LoadEnvironmentVariables::class,
    Illuminate\Foundation\Bootstrap\LoadConfiguration::class,
]);
$app->make("log")->debug(
    "e2e-log-probe-" . PHP_SAPI . " " . str_repeat("x", 4096) . " end-of-entry",
    ["exception" => new Exception("e2e-log-probe-exception")]
);'
# Restarts the queue several times a second, as FreeScout does on each of the activations of modules in a row.
# shellcheck disable=SC2016 # $app belongs to the PHP code.
QUEUE_RESTARTS_PROBE='<?php
require "/var/www/html/vendor/autoload.php";
$app = require "/var/www/html/bootstrap/app.php";
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
for ($i = 0; $i < 12; $i++) {
    Helper::queueWorkerRestart();
    usleep(700000);
}'
# Receives an email as the fetch command does, without IMAP server, in a new mailbox: prints the mailbox and the
# conversation ids. Read from the standard input, the script has no file which route() could build URLs from.
# shellcheck disable=SC2016 # $app and the others belong to the PHP code.
RECEIVED_EMAIL_PROBE='<?php
require "/var/www/html/vendor/autoload.php";
$app = require "/var/www/html/bootstrap/app.php";
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
$mailbox = new App\Mailbox();
$mailbox->name = "E2E";
$mailbox->email = "e2e@example.com";
$mailbox->save();
$mailbox->users()->sync(App\User::pluck("id"));
$mailbox->syncPersonalFolders();
new Webklex\PHPIMAP\ClientManager(config("imap"));
$message = Webklex\PHPIMAP\Message::fromString("From: customer@example.com\nTo: e2e@example.com\nSubject: E2E probe\n"
    . "Message-ID: <e2e-probe@example.com>\nContent-Type: text/plain; charset=utf-8\n\nHello");
$fetch_emails = new class() extends App\Console\Commands\FetchEmails {
    public function __construct()
    {
        parent::__construct();
        $this->output = new Illuminate\Console\OutputStyle(
            new Symfony\Component\Console\Input\ArrayInput([]),
            new Symfony\Component\Console\Output\NullOutput()
        );
    }

    public function setSeen($message, $mailbox)
    {
    }
};
$fetch_emails->processMessage($message, "e2e-probe@example.com", $mailbox, [$mailbox]);
echo $mailbox->id, " ", App\Thread::where("message_id", "e2e-probe@example.com")->firstOrFail()->conversation_id;'
COOKIE_JAR=$(mktemp)

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

on_exit() {
    local exit_status=$?
    if [ "${exit_status}" -ne 0 ] && docker inspect "${APP_CONTAINER}" >/dev/null 2>&1; then
        echo "=== ${APP_CONTAINER} logs ===" >&2
        docker logs "${APP_CONTAINER}" >&2
    fi
    docker rm -f "${APP_CONTAINER}" "${DB_CONTAINER}" >/dev/null 2>&1 || true
    docker volume rm "${VOLUME}" >/dev/null 2>&1 || true
    docker network rm "${NETWORK}" >/dev/null 2>&1 || true
    rm -f "${COOKIE_JAR}"
}
trap on_exit EXIT

wait_until() {
    local description="$1"
    shift
    for _ in $(seq 1 60); do
        if "$@"; then
            return 0
        fi
        sleep 5
    done
    fail "timed out waiting for ${description}"
}

start_database() {
    case "${DB_TYPE}" in
        mariadb)
            docker run -d --name "${DB_CONTAINER}" --network "${NETWORK}" \
                -e MARIADB_ROOT_PASSWORD=root \
                -e MARIADB_DATABASE=freescout \
                -e MARIADB_USER=freescout \
                -e MARIADB_PASSWORD="${DB_PASS}" \
                mariadb:11 >/dev/null
            ;;
        pgsql)
            docker run -d --name "${DB_CONTAINER}" --network "${NETWORK}" \
                -e POSTGRES_DB=freescout \
                -e POSTGRES_USER=freescout \
                -e POSTGRES_PASSWORD="${DB_PASS}" \
                postgres:17 >/dev/null
            ;;
        *)
            fail "database type must be mariadb or pgsql (got '${DB_TYPE}')"
            ;;
    esac
}

database_ready() {
    case "${DB_TYPE}" in
        mariadb) docker exec "${DB_CONTAINER}" healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 ;;
        # Over TCP: while initializing the database, PostgreSQL only listens on its socket.
        pgsql)   docker exec "${DB_CONTAINER}" pg_isready -h 127.0.0.1 -U freescout -d freescout >/dev/null 2>&1 ;;
    esac
}

query_database() {
    case "${DB_TYPE}" in
        mariadb) docker exec "${DB_CONTAINER}" mariadb -ufreescout -p"${DB_PASS}" -N -e "$1" freescout ;;
        pgsql)   docker exec "${DB_CONTAINER}" psql -U freescout -d freescout -At -c "$1" ;;
    esac
}

list_tables() {
    case "${DB_TYPE}" in
        mariadb) query_database 'SHOW TABLES' ;;
        pgsql)   query_database "SELECT tablename FROM pg_tables WHERE schemaname = 'public'" ;;
    esac
}

app_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "${APP_CONTAINER}")" = true ]
}

program_running() {
    grep -qF -- "$1" <<<"$(docker exec "${APP_CONTAINER}" ps -eo args=)"
}

login_page_ready() {
    app_running || fail "${APP_CONTAINER} exited"
    curl -fs -o /dev/null "${APP_URL}/login"
}

start_app() {
    docker run -d --name "${APP_CONTAINER}" --network "${NETWORK}" \
        -p 8080:8080 \
        --cap-drop ALL \
        --security-opt no-new-privileges \
        -v "${VOLUME}:/data" \
        -e APP_URL="${APP_URL}" \
        -e DB_TYPE="${DB_TYPE}" \
        -e DB_HOST="${DB_CONTAINER}" \
        -e DB_NAME=freescout \
        -e DB_USER=freescout \
        -e DB_PASS="${DB_PASS}" \
        -e ADMIN_EMAIL="${ADMIN_EMAIL}" \
        -e ADMIN_PASS="${ADMIN_PASS}" \
        "${IMAGE}" >/dev/null
    wait_until "the login page" login_page_ready
}

# Once active, the Focus module redirects the dashboard to its own page; logged out, both lead to the login form.
assert_home_page_opens() {
    local moment="$1" home_page
    home_page=$(curl -sS -L -o /dev/null -w '%{http_code} %{url_effective}' -b "${COOKIE_JAR}" "${APP_URL}/")
    [[ "${home_page}" == '200 '* && "${home_page}" != */login* ]] || fail "GET / ${moment} led to ${home_page}"
}

assert_admin_can_log_in() {
    local login_page csrf_token
    rm -f "${COOKIE_JAR}"
    login_page=$(curl -fsS -c "${COOKIE_JAR}" "${APP_URL}/login")
    grep -q 'name="password"' <<<"${login_page}" || fail "login form not rendered"
    csrf_token=$(grep -o -m1 'name="_token" value="[^"]*"' <<<"${login_page}" | cut -d'"' -f4)
    [ -n "${csrf_token}" ] || fail "CSRF token missing from the login form"

    curl -fsS -o /dev/null -b "${COOKIE_JAR}" -c "${COOKIE_JAR}" \
        --data-urlencode "_token=${csrf_token}" \
        --data-urlencode "email=${ADMIN_EMAIL}" \
        --data-urlencode "password=${ADMIN_PASS}" \
        "${APP_URL}/login"
    assert_home_page_opens 'after login'
}

assert_runs_unprivileged() {
    local image_user process_list root_processes program
    image_user=$(docker inspect -f '{{.Config.User}}' "${IMAGE}")
    [ "${image_user}" = 1000:1000 ] || fail "image USER is '${image_user}', expected 1000:1000"

    process_list=$(docker exec "${APP_CONTAINER}" ps -eo uid=,args=)
    root_processes=$(awk '$1 == 0' <<<"${process_list}")
    [ -z "${root_processes}" ] || fail "processes running as root: ${root_processes}"
    # The worker exits when the first start restarts the queue, until supervisord starts it again.
    for program in 'nginx: master' 'php-fpm: master' 'queue:work' 'scheduler.sh'; do
        wait_until "${program}" program_running "${program}"
    done

    docker exec "${APP_CONTAINER}" sh -c "grep -q '^error_log = /proc/self/fd/2' /etc/php*/php-fpm.conf" \
        || fail "php-fpm error_log is not sent to stderr"
    docker exec "${APP_CONTAINER}" php -r 'exit(extension_loaded("intl") && extension_loaded("Zend OPcache") ? 0 : 1);' \
        || fail "intl or OPcache extension missing"
}

assert_modules_installed() {
    local tables table module_alias broken_links
    tables=$(list_tables)
    for table in personal_templates presence_views; do
        grep -qx "${table}" <<<"${tables}" || fail "module table ${table} was not migrated"
    done
    for module_alias in personaltemplates presence; do
        docker exec "${APP_CONTAINER}" test -L "/var/www/html/public/modules/${module_alias}" \
            || fail "assets of module ${module_alias} are not published"
    done
    # A module without assets too: the core reports a link leading nowhere as invalid, and cannot fix it.
    broken_links=$(docker exec "${APP_CONTAINER}" sh -c \
        'for link in /var/www/html/public/modules/*; do [ -d "${link}" ] || echo "${link}"; done')
    [ -z "${broken_links}" ] || fail "module assets links lead nowhere: ${broken_links}"
}

assert_hardened() {
    local path status headers service_pid
    for path in /install /install/database /install.php /tools.php; do
        status=$(curl -s -o /dev/null -w '%{http_code}' "${APP_URL}${path}")
        [ "${status}" = 404 ] || fail "${path} returned ${status}, expected 404"
    done
    headers=$(curl -sI "${APP_URL}/login")
    if grep -qi '^server: nginx/' <<<"${headers}"; then
        fail "nginx discloses its version"
    fi

    docker exec "${APP_CONTAINER}" sh -c \
        'test ! -w /var/www/html && test ! -w /var/www/html/public/index.php && test ! -w /var/www/html/config/app.php' \
        || fail "application code is writable by the runtime user"
    for service_pid in 1 $(docker exec "${APP_CONTAINER}" pgrep -f 'php-fpm: pool'); do
        if docker exec "${APP_CONTAINER}" grep -qa DB_PASS "/proc/${service_pid}/environ"; then
            fail "secrets leaked into the environment of PID ${service_pid}"
        fi
    done
    [ "$(docker exec "${APP_CONTAINER}" wget -qO- http://127.0.0.1:8081/fpm-ping)" = pong ] || fail "php-fpm ping failed"
}

# Not grep -q: exiting at the first match would break the pipe of docker logs, and pipefail would report a failure.
log_entry_received() {
    docker logs "${APP_CONTAINER}" 2>&1 | grep -F -- "$1" >/dev/null
}

assert_laravel_logs_reach_the_container_output() {
    local web_entries
    # As root: the runtime user cannot write the code.
    docker exec -i -u 0 "${APP_CONTAINER}" sh -c "cat > ${LOG_PROBE_PATH}" <<<"${LOG_PROBE}"
    curl -fsS -o /dev/null "${APP_URL}/$(basename "${LOG_PROBE_PATH}")"
    wait_until "the web log entry in the container output" log_entry_received e2e-log-probe-fpm-fcgi
    web_entries=$(docker logs "${APP_CONTAINER}" 2>&1 | grep 'e2e-log-probe-fpm-fcgi')
    [ "$(wc -l <<<"${web_entries}")" -eq 1 ] || fail "web log entry repeated in the container output: ${web_entries}"
    grep -q 'x end-of-entry' <<<"${web_entries}" || fail "web log entry truncated in the container output"
    grep -qE '^\[[^]]+\] [a-z]+\.DEBUG: e2e-log-probe-fpm-fcgi' <<<"${web_entries}" \
        || fail "web log entry not dated exactly once: ${web_entries:0:200}"
    # The context is JSON: the line breaks of the stack trace stay escaped.
    grep -qF '[stacktrace]\n#0' <<<"${web_entries}" || fail "web log entry lacks its stack trace on its line"

    # As the scheduler runs its commands, output discarded.
    docker exec "${APP_CONTAINER}" sh -c "php ${LOG_PROBE_PATH} >/dev/null 2>&1"
    wait_until "the command line log entry in the container output" log_entry_received e2e-log-probe-cli

    docker exec -u 0 "${APP_CONTAINER}" rm "${LOG_PROBE_PATH}"
    if docker exec "${APP_CONTAINER}" grep -rqs e2e-log-probe /data/storage/logs; then
        fail "Laravel still writes its logs to /data/storage/logs"
    fi
}

# Each restart stops the worker soon after its start: supervisord must not take a row of them for failed starts, after
# which it would stop the container.
assert_worker_survives_queue_restarts() {
    docker exec -i "${APP_CONTAINER}" php <<<"${QUEUE_RESTARTS_PROBE}" || fail "the queue could not be restarted"
    # Longer than the backoffs of supervisord before it gives a program up.
    sleep 15
    app_running || fail "${APP_CONTAINER} stopped after restarts of the queue in a row (the worker went FATAL)"
    wait_until "queue:work" program_running 'queue:work'
}

fetch_modules_csrf_token() {
    local modules_page csrf_token
    modules_page=$(curl -fsS -b "${COOKIE_JAR}" "${APP_URL}/modules/list")
    csrf_token=$(grep -o -m1 'name="csrf-token" content="[^"]*"' <<<"${modules_page}" | cut -d'"' -f4)
    [ -n "${csrf_token}" ] || fail "CSRF token missing from the modules page"
    echo "${csrf_token}"
}

# The core answers success even when it deactivates the module again after an error: the database tells.
activate_module() {
    local module_alias="$1" csrf_token="$2"
    curl -fsS -o /dev/null -b "${COOKIE_JAR}" -H 'X-Requested-With: XMLHttpRequest' \
        --data-urlencode "_token=${csrf_token}" \
        --data action=activate \
        --data "alias=${module_alias}" \
        "${APP_URL}/modules/ajax"
    [ "$(query_database "SELECT COUNT(*) FROM modules WHERE alias = '${module_alias}' AND active = true")" = 1 ] \
        || fail "module ${module_alias} is not active after its activation"
}

# Activation clears the caches and regenerates the JS/CSS builds, so it exercises every path left writable.
assert_modules_activate() {
    local module_aliases module_alias csrf_token
    module_aliases=$(docker exec "${APP_CONTAINER}" module-aliases /var/www/html/Modules | cut -f2)
    [ -n "${module_aliases}" ] || fail "no module in the image"
    csrf_token=$(fetch_modules_csrf_token)
    for module_alias in ${module_aliases}; do
        activate_module "${module_alias}" "${csrf_token}"
    done
    assert_home_page_opens 'after the modules activation'
}

# The module tests run on PHP 8.3: the image, on PHP 8.5, may deprecate a use of theirs, which FreeScout turns into a
# server error on the pages they hook into.
assert_pages_render_with_the_modules() {
    local probe_output mailbox_id conversation_id page_url page
    probe_output=$(docker exec -i "${APP_CONTAINER}" php <<<"${RECEIVED_EMAIL_PROBE}") \
        || fail "the email of the pages check was not received: ${probe_output}"
    read -r mailbox_id conversation_id <<<"${probe_output}"
    for page_url in "${APP_URL}/mailbox/${mailbox_id}" "${APP_URL}/conversation/${conversation_id}"; do
        page=$(curl -fsS -L -b "${COOKIE_JAR}" "${page_url}") \
            || fail "GET ${page_url} with every module active failed"
        grep -qF 'E2E probe' <<<"${page}" || fail "GET ${page_url} with every module active did not show the email"
    done
}

# Installing from Manage » Modules extracts the module into Modules/ as the runtime user, then activates it.
assert_module_installs_like_the_interface() {
    local csrf_token
    docker exec -i "${APP_CONTAINER}" sh -c \
        'mkdir -p /var/www/html/Modules/E2eProbe && cat > /var/www/html/Modules/E2eProbe/module.json' \
        <<<"${PROBE_MODULE_MANIFEST}" || fail "the runtime user cannot add a module to Modules/"
    csrf_token=$(fetch_modules_csrf_token)
    activate_module e2eprobe "${csrf_token}"
    docker exec "${APP_CONTAINER}" test -d /var/www/html/public/modules/e2eprobe \
        || fail "assets of the module installed like the interface are not linked"
}

# Installed from the interface, these modules cannot have their assets linked: the container must start anyway.
add_unlinkable_modules() {
    docker exec -i "${APP_CONTAINER}" sh -c \
        'mkdir -p /var/www/html/Modules/E2eLoop && ln -s Public /var/www/html/Modules/E2eLoop/Public &&
        cat > /var/www/html/Modules/E2eLoop/module.json' \
        <<<"$(sed 's/E2eProbe/E2eLoop/; s/e2eprobe/e2eloop/' <<<"${PROBE_MODULE_MANIFEST}")"
    docker exec -i "${APP_CONTAINER}" sh -c \
        'mkdir -p /var/www/html/Modules/E2eNoAlias && cat > /var/www/html/Modules/E2eNoAlias/module.json' \
        <<<"$(sed 's/E2eProbe/E2eNoAlias/; s/"alias": "e2eprobe", //' <<<"${PROBE_MODULE_MANIFEST}")"
}

assert_unlinkable_modules_reported() {
    local start_logs="$1"
    grep -q 'E2eLoop/Public is a broken link' <<<"${start_logs}" || fail "module with a broken Public link not reported"
    grep -q 'no valid alias in .*E2eNoAlias' <<<"${start_logs}" || fail "module without alias not reported"
    docker exec "${APP_CONTAINER}" rm -rf /var/www/html/Modules/E2eLoop /var/www/html/Modules/E2eNoAlias
}

# As left by a previous image that bundled it: with a provider, and active.
add_module_dropped_from_the_image() {
    docker exec -i "${APP_CONTAINER}" sh -c \
        'mkdir -p /var/www/html/Modules/E2eDropped/Providers && touch /var/www/html/Modules/E2eDropped/.bundled-module &&
        cat > /var/www/html/Modules/E2eDropped/module.json' <<<"${DROPPED_MODULE_MANIFEST}"
    docker exec -i "${APP_CONTAINER}" sh -c \
        'cat > /var/www/html/Modules/E2eDropped/Providers/E2eDroppedServiceProvider.php' <<<"${DROPPED_MODULE_PROVIDER}"
    activate_module e2edropped "$(fetch_modules_csrf_token)"
    # As the instance keeps running: the cached list of the modules then holds it, active.
    docker exec "${APP_CONTAINER}" php /var/www/html/artisan freescout:clear-cache >/dev/null
}

assert_writable_folders_execute_no_php() {
    local web_path status
    for web_path in modules/e2eprobe js/builds css/builds; do
        docker exec "${APP_CONTAINER}" sh -c "echo '<?php echo 1;' > /var/www/html/public/${web_path}/e2e-probe.php" \
            || fail "the runtime user cannot write to public/${web_path}"
        status=$(curl -s -o /dev/null -w '%{http_code}' "${APP_URL}/${web_path}/e2e-probe.php")
        [ "${status}" = 404 ] || fail "/${web_path}/e2e-probe.php returned ${status}, expected 404"
        docker exec "${APP_CONTAINER}" rm "/var/www/html/public/${web_path}/e2e-probe.php"
    done
}

assert_modules_kept_on_recreation() {
    docker exec "${APP_CONTAINER}" test -f /var/www/html/Modules/Presence/module.json \
        || fail "bundled module removed from the volume was not restored"
    if docker exec "${APP_CONTAINER}" test -e /var/www/html/Modules/E2eDropped; then
        fail "module no longer bundled by the image was kept"
    fi
    docker exec "${APP_CONTAINER}" test -d /var/www/html/public/modules/e2eprobe \
        || fail "module installed like the interface lost its assets link on recreation"
    assert_modules_installed
}

docker network create "${NETWORK}" >/dev/null
start_database
wait_until "the ${DB_TYPE} database" database_ready

echo "--- First start on an empty database"
start_app
first_start_logs=$(docker logs "${APP_CONTAINER}" 2>&1)
grep -q 'creating admin' <<<"${first_start_logs}" || fail "admin was not created on first start"
assert_admin_can_log_in
assert_runs_unprivileged
assert_modules_installed
assert_hardened
assert_laravel_logs_reach_the_container_output
assert_worker_survives_queue_restarts
assert_modules_activate
assert_pages_render_with_the_modules
assert_module_installs_like_the_interface
assert_writable_folders_execute_no_php
add_unlinkable_modules
add_module_dropped_from_the_image
app_key=$(docker exec "${APP_CONTAINER}" grep '^APP_KEY=' /data/.env)
docker exec "${APP_CONTAINER}" rm -rf /var/www/html/Modules/Presence

echo "--- Recreated container on the same volume"
docker rm -f "${APP_CONTAINER}" >/dev/null
start_app
assert_modules_kept_on_recreation
second_start_logs=$(docker logs "${APP_CONTAINER}" 2>&1)
assert_unlinkable_modules_reported "${second_start_logs}"
if grep -q 'creating admin' <<<"${second_start_logs}"; then
    fail "admin re-created on restart"
fi
[ "$(docker exec "${APP_CONTAINER}" grep '^APP_KEY=' /data/.env)" = "${app_key}" ] || fail "APP_KEY changed"
assert_admin_can_log_in
app_running || fail "${APP_CONTAINER} stopped after start (a supervised program went FATAL)"

echo "PASS"
