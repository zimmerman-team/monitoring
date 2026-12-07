# Zimmerman's central monitoring. Two parts, each a thin wrapper over docker compose:
#   - the monitoring server's stack (compose.yaml): Grafana, Loki, Prometheus
#   - the agent every server runs, the monitoring server too (agents/): Grafana Alloy
# Run `make` or `make help` for the list.

SHELL := /bin/bash

# Servers keep their env files outside the checkout: make up ENV_DIR=/opt/monitoring
ENV_DIR ?= .
ENV_FILE ?= $(ENV_DIR)/.env
AGENT_ENV_FILE ?= $(ENV_DIR)/.env.agent

DC := docker compose -p monitoring --env-file $(ENV_FILE) -f compose.yaml
AGENT_DC := docker compose -p monitoring-agent --env-file $(AGENT_ENV_FILE) -f agents/compose.yaml

# The images make check runs the config checkers from: the ones compose.yaml uses.
LOKI_IMAGE := $(shell sed -n 's/^ *image: \(grafana\/loki:.*\)/\1/p' compose.yaml)
PROMETHEUS_IMAGE := $(shell sed -n 's/^ *image: \(prom\/prometheus:.*\)/\1/p' compose.yaml)
ALLOY_IMAGE := $(shell sed -n 's/^ *image: \(grafana\/alloy:.*\)/\1/p' agents/compose.yaml)

svc ?=
name ?=

.DEFAULT_GOAL := help
.PHONY: help env up down restart logs ps config pull grafana-password \
	agent-env agent-up agent-down agent-logs agent-ps add-agent remove-agent list-agents check

help: ## List the commands
	@echo "Usage: make <command> [ENV_DIR=/opt/monitoring]"
	@echo
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-17s %s\n", $$1, $$2}'

# ------------------------------------------------------------ the monitoring server

up: env ## Pull and start Grafana, Loki and Prometheus, and wait until they're healthy
	$(DC) pull --quiet
	$(DC) up -d --remove-orphans --wait --wait-timeout 300

down: env ## Stop them (the data volumes are kept)
	$(DC) down --remove-orphans

restart: env ## Restart one service, after changing its config: make restart svc=loki
	$(DC) restart $(svc)

logs: env ## Follow the logs, of one service with svc=grafana
	$(DC) logs -f --tail=200 $(svc)

ps: env ## List the containers and their health
	$(DC) ps

config: env ## Print the full compose config
	$(DC) config

pull: env ## Pull the images
	$(DC) pull

grafana-password: env ## Set a new password for Grafana's admin user (asks for it)
	@read -rsp "New password for Grafana's admin user: " password && echo && \
	  $(DC) exec -T grafana grafana cli --homepath /usr/share/grafana admin reset-admin-password --password-from-stdin <<< "$$password"

env:
	@if [ ! -f "$(ENV_FILE)" ]; then \
	  if [ "$(ENV_DIR)" = . ]; then \
	    cp .env.example "$(ENV_FILE)" && echo "Created $(ENV_FILE) from .env.example, for trying the stack locally."; \
	  else \
	    echo "$(ENV_FILE) is missing. Create it with: bash scripts/setup.sh" >&2; exit 1; \
	  fi; \
	fi

# ---------------------------------------------------- the agent, on every server

agent-env: ## Create this server's .env.agent and print its line for the monitoring server
	@bash scripts/agent-env.sh "$(AGENT_ENV_FILE)"

agent-up: ## Pull and (re)start this server's agent, picking up config changes
	@[ -f "$(AGENT_ENV_FILE)" ] || { echo "$(AGENT_ENV_FILE) is missing. Create it with: make agent-env ENV_DIR=$(ENV_DIR)" >&2; exit 1; }
	$(AGENT_DC) pull --quiet
	$(AGENT_DC) up -d --remove-orphans --force-recreate

agent-down: ## Stop this server's agent
	$(AGENT_DC) down --remove-orphans

agent-logs: ## Follow this server's agent's logs
	$(AGENT_DC) logs -f --tail=200

agent-ps: ## Show whether this server's agent runs
	$(AGENT_DC) ps

# ------------------------------------- which servers may push (monitoring server, root)

add-agent: ## As root: let a server push, with the line its make agent-env printed
	@bash scripts/agents.sh add

remove-agent: ## As root: stop a server from pushing: make remove-agent name=dx-staging
	@bash scripts/agents.sh remove "$(name)"

list-agents: ## As root: list the servers that may push
	@bash scripts/agents.sh list

# ----------------------------------------------------------------------------- checks

check: ## Check the compose files and the Loki, Prometheus, Alloy and dashboard configs
	@docker compose -p monitoring --env-file .env.example -f compose.yaml config --quiet && echo "ok  compose.yaml"
	@docker compose -p monitoring-agent --env-file agents/.env.example -f agents/compose.yaml config --quiet && echo "ok  agents/compose.yaml"
	@docker run --rm -v "$(CURDIR)/config/loki.yaml:/etc/loki/config.yaml:ro" $(LOKI_IMAGE) \
	  -config.file=/etc/loki/config.yaml -config.expand-env=true -verify-config && echo "ok  config/loki.yaml"
	@docker run --rm --entrypoint promtool -v "$(CURDIR)/config/prometheus.yml:/prometheus.yml:ro" $(PROMETHEUS_IMAGE) \
	  check config --syntax-only /prometheus.yml >/dev/null && echo "ok  config/prometheus.yml"
	@docker run --rm -v "$(CURDIR)/agents/config.alloy:/config.alloy:ro" $(ALLOY_IMAGE) fmt /config.alloy \
	  | diff -q agents/config.alloy - >/dev/null || { echo "agents/config.alloy isn't formatted; see: docker run --rm -v \$$PWD/agents:/a $(ALLOY_IMAGE) fmt /a/config.alloy" >&2; exit 1; }
	@docker run --rm -e SERVER_NAME=check -e PROJECT=check -e MONITORING_URL=https://check -e AGENT_PASSWORD=check \
	  -v "$(CURDIR)/agents/config.alloy:/config.alloy:ro" $(ALLOY_IMAGE) validate /config.alloy && echo "ok  agents/config.alloy"
	@for f in config/grafana/dashboards/*.json; do python3 -m json.tool "$$f" >/dev/null || { echo "$$f isn't valid JSON" >&2; exit 1; }; done && echo "ok  config/grafana/dashboards"
