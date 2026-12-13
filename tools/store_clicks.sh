#!/usr/bin/env bash
# How many people tapped a store button on neatapp.gr, or opened the QR link,
# as far back as the server keeps its nginx logs.
set -euo pipefail
HOST="${NEAT_DEPLOY_HOST:-bitnami@63.181.201.175}"
KEY="${NEAT_DEPLOY_KEY:-$HOME/Desktop/LightsailDefaultKey-eu-central-1.pem}"
ssh -i "$KEY" "$HOST" 'sudo sh -c "zcat -f /var/log/nginx/*access*log*"' |
  awk '/"GET \/t\/appstore[ ?]/ {a++} /"GET \/t\/googleplay[ ?]/ {g++} /"GET \/\?get[ &]/ {q++}
       END { printf "App Store taps:   %d\nGoogle Play taps: %d\nQR link opens:    %d\n", a, g, q }'
