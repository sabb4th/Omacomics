#!/usr/bin/env bash
# Alias storico: archivia e carica Omacomics_iOS su TestFlight. Vedi release-appstore.sh, che
# gestisce anche Omacomics_macOS (Mac App Store) con la stessa logica.
set -euo pipefail
exec "$(dirname "$0")/release-appstore.sh" ios
