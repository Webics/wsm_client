# wsm_client

Lightweight monitoring, Gemfile/CVE inspection, and Ed25519-verified remote operations client gem for **WSM**.

`wsm_client` is a standalone RubyGem with zero C-extension dependencies (native OpenSSL Ed25519 + HMAC-SHA256). It contains **no hardcoded endpoints or default mount paths**, so you always configure your own route path and WSM server URL explicitly.

## Requirements

- Ruby 3.2+
- Rails 7.1+ / 8.x (or plain Rack via `WsmClient::RackApp`)

## Installation (Mounted Rails Engine — Recommended)

1. Add `wsm_client` to your Rails application's `Gemfile`:

```ruby
gem "wsm_client", git: "https://github.com/Webics/wsm_client.git"
```

2. Run the install generator with your chosen endpoint path:

```bash
bundle exec rails generate wsm_client:install /your-chosen-endpoint
```

This mounts `WsmClient::Engine` at your chosen path in `config/routes.rb` and creates a minimal `config/initializers/wsm_client.rb`.

3. Add your server credentials (from WSM's **Server → Setup & Security** tab) to `bin/rails credentials:edit --environment=production`:

```yaml
wsm:
  server_id: "<uuid>"
  api_secret: "<secret>"
  public_key: "<wsm-ed25519-public-key>"
  allow_remote_commands: true
```

Or configure via environment variables (ENV overrides Rails credentials; `WsmClient.configure` overrides both):

```bash
WSM_SERVER_ID=<uuid>
WSM_API_SECRET=<secret>
WSM_PUBLIC_KEY=<wsm-ed25519-public-key>
WSM_ALLOW_REMOTE_COMMANDS=true
# Optional: restrict inbound requests to your WSM server IP(s) / CIDR(s)
# WSM_ALLOWED_IPS=203.0.113.10/32
```

4. Register the full mounted URL (`https://your-app.example.com/your-chosen-endpoint`) on the server in WSM.

## Optional Configuration & Custom Health Checks

Most apps need no changes to `config/initializers/wsm_client.rb`. You can optionally customize allowlisted commands, Delayed Job flags, or register custom health checks:

```ruby
WsmClient.configure do |config|
  # Only needed for outbound mode or `wsm-client notify-deploy`:
  # config.endpoint = ENV["WSM_ENDPOINT"]

  # config.allowed_commands = %w[health:check delayed_job:status delayed_job:restart]
  # config.delayed_job_workers = 2
  # config.delayed_job_queues = %w[default mailers]
end

WsmClient.register_check(:redis) do
  Redis.current.ping == "PONG"
end
```

## Optional: Deploy Notifications & Standalone Outbound Daemon

For Capistrano / CI deploy hooks or firewalled servers pushing outbound heartbeats, set `WSM_ENDPOINT` (or `config.endpoint` / `credentials.wsm.endpoint`):

```bash
WSM_ENDPOINT=https://wsm.example.com \
  bundle exec wsm-client notify-deploy --branch main --deployer "$USER" --message "Release v1.2.3"
```

```bash
WSM_ENDPOINT=https://wsm.example.com bundle exec wsm-client start
```

## Plain Rack Usage

```ruby
require "wsm_client"

WsmClient.configure do |config|
  config.server_id = ENV.fetch("WSM_SERVER_ID")
  config.api_secret = ENV.fetch("WSM_API_SECRET")
  config.public_key = ENV["WSM_PUBLIC_KEY"]
  config.allow_remote_commands = true
end

run WsmClient::RackApp.new(mount_path: ENV.fetch("WSM_MOUNT_PATH"))
```

## Security Model

- **No default mount path or server endpoint** in source code.
- **HMAC-SHA256** request authentication with ±60s clock drift check, optional IP/CIDR allowlist, and file-locked multi-worker replay protection.
- **Ed25519 asymmetric verification** on every remote command (`POST /commands`) against locally pinned public key(s) and a local command allowlist.
- **Zero shell interpolation**: `bin/delayed_job` runs strictly via `Open3` argument arrays with timeouts and process-group cleanup.

## Testing

```bash
# Local
bundle install
bundle exec rspec

# Linux Docker container (tests Linux /proc collectors)
docker build -t wsm-client-test -f Dockerfile.test .
docker run --rm wsm-client-test
```

## License

MIT
