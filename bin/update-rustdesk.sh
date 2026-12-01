#!/usr/bin/env bash
# Wrapper kept for the old command name — RustDesk is now managed as a conf.
# See bin/updaters.d/rustdesk.conf and `update --help`.
exec "$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/update" rustdesk "$@"
