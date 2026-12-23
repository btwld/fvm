FROM dart:stable

# Canonical install script used by tooling validation
ENV FVM_INSTALL_SCRIPT_URL=https://raw.githubusercontent.com/btwld/fvm/main/docs/public/install.sh

WORKDIR /app

RUN apt-get update && apt-get install -y curl git unzip xz-utils zip \
    && rm -rf /var/lib/apt/lists/*

COPY pubspec.yaml pubspec.lock ./
RUN dart pub get --enforce-lockfile

# Build only the CLI. MCP and release tooling are separate packages.
COPY bin/ bin/
COPY lib/ lib/
RUN dart compile exe bin/main.dart -o /usr/local/bin/fvm
RUN fvm --version
