# wsm_client

A mountable Rails engine that lets a monitoring portal poll your app for metrics,
health checks and its Gemfile.lock, and send it signed operational commands such as
restarting `bin/delayed_job`. It runs nothing in the background: no daemon, no threads,
no outbound calls.

Requires Ruby 3.2+ and Rails 7.1+.

## Install

```ruby
# Gemfile
gem "wsm_client"
```

```bash
bin/rails generate wsm_client:install
```

The generator adds one line to `config/routes.rb` and prints a credentials snippet with a
random mount path:

```ruby
mount WsmClient::Engine, at: WsmClient.mount_path if WsmClient.mount_path
```

The path is never written in your source. Set it, and the values from your portal, in
`bin/rails credentials:edit` or in the environment:

| Credentials (`wsm:`)    | ENV                         | Required                               |
| :---------------------- | :-------------------------- | :------------------------------------- |
| `mount_path`            | `WSM_MOUNT_PATH`            | yes, pick something unguessable        |
| `server_id`             | `WSM_SERVER_ID`             | yes                                    |
| `api_secret`            | `WSM_API_SECRET`            | yes                                    |
| `public_key`            | `WSM_PUBLIC_KEY`            | for commands                           |
| `allow_remote_commands` | `WSM_ALLOW_REMOTE_COMMANDS` | for commands (default `false`)         |
| `allowed_portal_ips`    | `WSM_ALLOWED_PORTAL_IPS`    | no, IP/CIDR allowlist                  |
| `previous_api_secret`   | `WSM_PREVIOUS_API_SECRET`   | no, accepted during secret rotation    |
| `database_backup_path`  | `WSM_DATABASE_BACKUP_PATH`  | no, glob of backup files (`/var/backups/app/*.sql.gz`); newest mtime = last backup |

ENV wins over credentials. No initializer is needed.

## Request timings and errors

The engine records how long each controller action takes, which ones answered with a 5xx, and the
unhandled exceptions Rails reports (grouped by class and app backtrace line). It keeps the last 30 minutes and
3 hours in `tmp/wsm_client_request_stats.json`, shared by all processes of the app, and serves them in the
snapshot. Nothing runs in the background and no request waits for the file.

| Setting                  | ENV                   | Default |
| :----------------------- | :-------------------- | :------ |
| `config.track_requests`  | `WSM_TRACK_REQUESTS`  | `true` (set `false` to switch it off) |
| `config.slow_request_ms` | `WSM_SLOW_REQUEST_MS` | `1000`  |

## Endpoints

| Route                         | What it does                                                         |
| :---------------------------- | :------------------------------------------------------------------- |
| `GET <mount_path>/snapshot`   | System, runtime, database, Delayed Job and custom health checks. Add `?include_dependencies=true` for the parsed Gemfile.lock. |
| `POST <mount_path>/commands`  | Runs a signed, allowlisted command and returns its result.           |
| `GET <mount_path>/database_health` | Database size, largest tables, pending migrations, most expensive queries (`pg_stat_statements` / `performance_schema`), connections and the last backup. |

All require HMAC-signed headers. Any request that fails authentication (wrong IP, missing
or bad signature, old timestamp, reused nonce) gets an empty `404`, exactly like a path that
doesn't exist. The reason is logged to your app's log.

## Optional settings

Only add an initializer if you need to change a default:

```ruby
# config/initializers/wsm_client.rb
WsmClient.configure do |config|
  config.allowed_commands = %w[health:check delayed_job:status delayed_job:restart] # default
  config.delayed_job_bin = "bin/delayed_job"                                       # default
  config.delayed_job_workers = 2
  config.delayed_job_queues = %w[default mailers]
  config.delayed_job_handler = ->(subcommand, params) { ... } # manage workers without bin/delayed_job
  config.database_backup_check = -> { BackupLog.maximum(:finished_at) } # last backup, when backups aren't files here
end

WsmClient.register_check(:redis) { Redis.current.ping == "PONG" }
```

Commands that can be allowed: `health:check`, `delayed_job:status`, `delayed_job:start`,
`delayed_job:stop`, `delayed_job:restart`, `delayed_job:retry_failed`, `delayed_job:clear_failed`,
`delayed_job:retry_job`, `delayed_job:delete_job`.

The last two act on one failed job by id, so the portal can offer a retry or delete button per job:

```ruby
config.allowed_commands += %w[delayed_job:retry_job delayed_job:delete_job]
```

Job names in the snapshot (`InvoiceJob`, `UserMailer.welcome`, `User#send_reminder`) are read from the
`handler` column as text. The YAML is never loaded, and job arguments are never sent. Error messages are
trimmed to the first few lines and obvious emails, passwords, tokens and URL credentials are redacted.

## Tests

```bash
bundle exec rspec

# Linux container (exercises the /proc collectors)
docker build -t wsm-engine-test -f Dockerfile.test . && docker run --rm wsm-engine-test
```
