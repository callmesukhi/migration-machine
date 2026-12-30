#!/bin/bash
# A custom step that asks lib/admin.sh for an admin step provision did not plan.
exec /bin/bash "$MIGRATE_ROOT/lib/admin.sh" --step hosts
