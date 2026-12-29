#!/bin/bash
set -euo pipefail
exec /bin/bash "$(dirname "$0")/sparkle-key.sh" restore
