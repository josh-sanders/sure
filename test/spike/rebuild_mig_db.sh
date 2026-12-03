#!/bin/bash
# Spike A: a scratch DB at today's schema with N legacy chats, then PR 6's migrations, timed.
set -e
# The schema before PR 6's migrations is the base commit's.
PRE=$(mktemp --suffix=.rb); trap 'rm -f "$PRE"' EXIT
git show a771deaad:db/schema.rb > "$PRE"
bin/rails db:drop db:create >/dev/null 2>&1
SCHEMA=$PRE bin/rails db:schema:load >/dev/null 2>&1
FIXTURES=families,users bin/rails db:fixtures:load >/dev/null 2>&1
bin/rails runner test/spike/seed_legacy_chats.rb ${1:-2500}
start=$(date +%s%N); bin/rails db:migrate 2>&1 | grep -E "migrated|rror" || true; echo "migrate: $(( ($(date +%s%N) - start) / 1000000 )) ms"
bin/rails runner test/spike/verify_moved_chats.rb
