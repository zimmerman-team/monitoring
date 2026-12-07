# Zimmerman monitoring

One server collects the logs and metrics of every project's servers (DX, AIDA, TGF Data Explorer, Website), shows them in Grafana, and sends alerts to Slack.

- Grafana: https://monitoring.staging.nyuki.io (server `2.29.218.254`)
- Every server runs one agent, [Grafana Alloy](https://grafana.com/docs/alloy/), that pushes to it. The app servers only make outgoing connections; nothing is published on them.

```
app server (dx-staging, ...)                     monitoring server
  Alloy ──HTTPS, its own password──▶ nginx ─▶ /loki/api/v1/push         ─▶ Loki        logs
                                           └▶ /prometheus/api/v1/write ─▶ Prometheus  metrics
  you ─────────────────────────────▶ nginx ─▶ everything else           ─▶ Grafana     login, dashboards, alerts
```

| | Image | |
|---|---|---|
| Grafana | `grafana/grafana:13.3.1` | dashboards, alerts; its own login |
| Loki | `grafana/loki:3.7.10` | logs, stored on the server's disk |
| Prometheus | `prom/prometheus:v3.16.0` | metrics, received by remote write; it scrapes no other server |
| Alloy | `grafana/alloy:v1.22.0` | the agent, on every server including this one |

## What's collected

From every server, by its agent ([agents/config.alloy](agents/config.alloy)):

| | Source | In Grafana |
|---|---|---|
| Container logs | stdout and stderr of every container, through the Docker socket | Loki, `job="docker"` |
| nginx logs | `/var/log/nginx/*.log` on the host | Loki, `job="nginx"` |
| System logs | the systemd journal: sshd, sudo, Docker, the kernel (out of memory kills) | Loki, `job="journal"` |
| Host metrics | CPU, memory, disk, network (the node exporter built into Alloy) | Prometheus, `job="node"` |
| Container metrics | CPU, memory, network per container (cAdvisor, built into Alloy) | Prometheus, `job="cadvisor"` |

Everything is labelled with:

| Label | Example | From |
|---|---|---|
| `server` | `dx-staging` | the server's `.env.agent` |
| `project` | `dx` | the server's `.env.agent` |
| `compose_project` | `dx-test`, `dx-staging` | Docker Compose, for containers |
| `service` | `server`, `backend` | Docker Compose, for containers |
| `container` | `dx-staging-server-1` | Docker, for containers |

So environments that share a server stay apart: `{compose_project="dx-staging", service="server"}`.

Apps should log to stdout, as the DX apps do. A project that writes log files instead (AIDA does) needs a file source added to its agent.

## Using Grafana

Log in at https://monitoring.staging.nyuki.io. Everyone gets their own account: as admin, Administration > Users and access > Users > New user, with the Viewer role (Editor to change alerts). Sign-up and anonymous access are off.

- **Dashboards**: Servers, Containers, Logs and nginx. They come from [config/grafana/dashboards](config/grafana/dashboards), so change them there: Grafana can't save over them (save a copy, or export the JSON into the repo).
- **Explore**, for anything else. Some queries:
  - `{compose_project="dx-staging", service="backend"} |= "error"`
  - `{job="nginx", server="dx-staging"} |= " 502 "`
  - `{job="journal", identifier="sshd"} |= "Accepted"`: who logged in
  - `{job="journal", identifier="kernel"} |= "Killed process"`: out of memory kills

## Alerts

Grafana checks them every minute and posts to Slack ([config/grafana/provisioning/alerting](config/grafana/provisioning/alerting)). A firing alert is repeated every 4 hours until it's resolved or silenced (Alerting > Silences).

| Alert | Fires when |
|---|---|
| Server not reporting | a server that sent metrics in the last day has sent none for 5 minutes: it's down, can't reach this server, or its agent stopped |
| Disk almost full | a filesystem is over 85% used for 10 minutes |
| Disk full | a filesystem is over 95% used for 2 minutes |
| Container down | a Docker Compose container that ran in the last hour hasn't run for 5 minutes (stopped, removed, or crashing again and again) |
| Container restarting | a container restarted twice or more in 15 minutes |
| Out of memory kill | the kernel killed a process for lack of memory (a container over its memory limit, for example) |

A deploy replaces containers under the same names, so it doesn't count as down or restarting. After stopping an environment on purpose (`make down`), "Container down" fires for up to an hour; silence it. A server shut down for good stops "Server not reporting" after a day.

Not covered yet: if the monitoring server itself is down, nothing alerts. An outside uptime check on `https://monitoring.staging.nyuki.io/api/health` would cover it.

## Commands

On the monitoring server everything takes `ENV_DIR=/opt/monitoring`. `make help` lists them all.

| Command | Where | What it does |
|---|---|---|
| `make up` | monitoring server | Pull and start Grafana, Loki and Prometheus, and wait until they're healthy |
| `make down` | monitoring server | Stop them (data is kept) |
| `make restart svc=loki` | monitoring server | Restart a service after its config changed (all of them without `svc`) |
| `make logs svc=grafana`, `make ps` | monitoring server | Follow logs, list containers |
| `make grafana-password` | monitoring server | Set a new password for Grafana's admin user |
| `make add-agent` | monitoring server, root | Let a server push: paste the line its `make agent-env` printed |
| `make remove-agent name=dx-staging` | monitoring server, root | Stop a server from pushing |
| `make list-agents` | monitoring server, root | List the servers that may push |
| `make agent-env` | any server | Create the server's `.env.agent` with a new password, and print its line for `make add-agent` |
| `make agent-up` | any server | Pull and (re)start the server's agent, picking up config changes |
| `make agent-down`, `make agent-logs`, `make agent-ps` | any server | Stop it, follow its logs, show whether it runs |
| `make check` | anywhere | Check the compose files and the Loki, Prometheus, Alloy and dashboard configs |

## How it's secured

- **Ports.** Every container port is published on `127.0.0.1` only, and nginx is the only way in. Docker's published ports bypass ufw, so nothing may be published on other interfaces. The agent uses the host's network but listens only on `127.0.0.1:12345` (Alloy's own UI).
- **Pushes.** Loki and Prometheus are reachable from outside only through their two push paths, and only with a server's credentials. Their query APIs are reachable only through Grafana.
- **Per-server credentials.** Each server's password is made on that server (`make agent-env`) and stays in its `.env.agent` (chmod 600). The monitoring server keeps only its hash, one line per server in `/etc/nginx/monitoring-agents.htpasswd`. To change a server's password, delete its `.env.agent`, run `make agent-env` and `make add-agent` again, then `make agent-up`. To shut a server out: `make remove-agent name=<server>`.
- **Known limit.** One tenant for everyone: a server's credentials can push any labels, so a compromised server could write logs labelled as another server's. Separate Loki tenants per project would fix that.
- **The agent can do anything Docker can**, through the Docker socket, like Promtail before it. Its mounts are read-only.
- **Servers.** Key-only SSH, ufw allowing 22, 80 and 443, every secret new and random (`openssl rand -hex 24`), and app work as a `deploy` user. As on the DX servers.

## Sizes and retention

Sized for the current server (2 CPUs, 4 GB, 75 GB disk). The env file ([.env.example](.env.example)) holds the knobs; raise them when the server grows, then `make up`:

| | Default | |
|---|---|---|
| `LOKI_RETENTION` | `30d` | how long logs are kept |
| `PROMETHEUS_RETENTION_TIME`, `PROMETHEUS_RETENTION_SIZE` | `90d`, `20GB` | how long metrics are kept, or how much disk they use, whichever comes first |
| `GRAFANA_MEMORY_LIMIT`, `LOKI_MEMORY_LIMIT`, `PROMETHEUS_MEMORY_LIMIT` | `1G` each | caps, not reservations: idle, the three use about 600 MB and the agent about 120 MB, so the 4 GB of swap covers spikes |

Each server adds about 3,000 metric series. Logs depend on how much the apps write. The disk alerts cover the monitoring server too.

Nothing here is backed up: logs and metrics can be lost, and dashboards, alerts and data sources come from this repo. Grafana's database (users, silences) lives in the `monitoring_grafana_data` volume.

## Set up the monitoring server

System steps run as root; everything with Docker runs as the `deploy` user.

1. **DNS.** An A record for `monitoring.staging.nyuki.io` pointing at `2.29.218.254`. Check it from the server:

    ```bash
    getent hosts monitoring.staging.nyuki.io
    ```

2. **Lock it down, as root.**
    - SSH by key only. Check that you're logged in with a key first.

        ```bash
        echo 'PasswordAuthentication no' > /etc/ssh/sshd_config.d/00-no-passwords.conf && systemctl reload ssh && sshd -T | grep -i '^passwordauthentication'
        ```

    - A firewall that lets in only 22, 80 and 443:

        ```bash
        ufw allow 22/tcp && ufw allow 80/tcp && ufw allow 443/tcp && ufw --force enable && ufw status
        ```

    - 4 GB of swap:

        ```bash
        fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile && echo '/swapfile none swap sw 0 0' >> /etc/fstab && free -h
        ```

3. **Clone this repo and run the setup script, as root.** It installs Docker, creates `/opt/monitoring/.env` with new random secrets, and sets up nginx with the HTTPS certificate. Have the Slack webhook URL ready.

    ```bash
    apt-get update && apt-get install -y git make
    ```

    ```bash
    mkdir -p /opt/monitoring && git clone https://github.com/zimmerman-team/monitoring.git /opt/monitoring/monitoring
    ```

    ```bash
    cd /opt/monitoring/monitoring && bash scripts/setup.sh
    ```

4. **Create the deploy user** and give it `/opt/monitoring`:

    ```bash
    adduser --disabled-password --gecos '' deploy && usermod -aG docker deploy && chown -R deploy:deploy /opt/monitoring
    ```

5. **Start the stack, as deploy** (`sudo -iu deploy`):

    ```bash
    cd /opt/monitoring/monitoring && make up ENV_DIR=/opt/monitoring
    ```

6. **Log in to Grafana** at https://monitoring.staging.nyuki.io as `admin`, with the password the setup script put in the env file:

    ```bash
    grep '^GRAFANA_ADMIN_PASSWORD=' /opt/monitoring/.env
    ```

    Then check Slack: Alerting > Contact points > slack > Test.
7. **Add the monitoring server's own agent**, the same way as any other server (below), with the name `monitoring` and the project `monitoring`.

To update later: `git pull`, then `make up ENV_DIR=/opt/monitoring`, plus `make restart svc=<service> ENV_DIR=/opt/monitoring` for a service whose config file changed.

## Add a server

Each server needs Docker, git, make and a `deploy` user in the `docker` group, as the DX servers have.

1. **On the server, as root**, clone this repo:

    ```bash
    mkdir -p /opt/monitoring && git clone https://github.com/zimmerman-team/monitoring.git /opt/monitoring/monitoring && chown -R deploy:deploy /opt/monitoring
    ```

2. **On the server, as deploy**, create its env file. It asks for the server's name (`dx-staging`), its project (`dx`) and the monitoring server's address (the default), then prints one line:

    ```bash
    cd /opt/monitoring/monitoring && make agent-env ENV_DIR=/opt/monitoring
    ```

3. **On the monitoring server, as root**, paste that line:

    ```bash
    cd /opt/monitoring/monitoring && make add-agent
    ```

4. **On the server, as deploy**, start the agent and check its log for errors:

    ```bash
    make agent-up ENV_DIR=/opt/monitoring && sleep 30 && docker logs monitoring-agent-alloy-1 2>&1 | grep -E 'level=(error|warn)' | tail
    ```

The server shows up in the Servers dashboard within a minute, and its containers in Containers and Logs.

To update its agent later: `git pull && make agent-up ENV_DIR=/opt/monitoring`.

## The old setup

Until November 2026 each project server ran its own copy of this repo (as a submodule, on a `project/*` branch): Grafana, Loki, MinIO, Promtail and node-exporter on every server. That stack is gone. Promtail is replaced by Alloy, MinIO (whose image can no longer be pulled) by Loki's own filesystem storage, and node-exporter by Alloy's built-in exporters. The `project/*` and `feat/frontend-logging` branches only hold that old setup.
