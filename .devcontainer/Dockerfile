# The Juggernaut development image (bin/dev runs it as juggernaut-dev). The base is pinned by
# digest, the same image as notbot, so Juggernaut is built and tested on the Elixir and OTP
# its first consumer runs.
FROM docker.io/hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261104@sha256:7c76e22566460b95f8d1c10423bcea7090c4967336eb6f717389ae300ed293d3

ENV LANG=C.UTF-8 \
    SHELL=/bin/sh \
    MIX_HOME=/root/.mix \
    HEX_HOME=/root/.hex

# git: the changed-code lane diffs against a base ref. chromium: screenshots of the HTML
# report. jq: reading the agent and JSON output in scripts.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        chromium \
        git \
        jq \
    && rm -rf /var/lib/apt/lists/*

RUN mix local.hex --force \
    && mix local.rebar --force

WORKDIR /workspace
