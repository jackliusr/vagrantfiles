#!/usr/bin/env bash
# 00-env.sh - records the values the Vagrantfile passes in the environment, so
# that the steps ./lab runs over SSH see the same settings as a provisioning
# run. Written before every step, which is what makes an edit of the
# Vagrantfile take effect without a reboot.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/mk-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
save_lab_env
