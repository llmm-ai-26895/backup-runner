#!/bin/bash
# JOB = nightly | mirror | watchdog | probe. Public repo: never print hosts, tokens, connection strings or tool stderr.
set -u; set +x
JOB="${1:-probe}"
case "$JOB" in
  nightly) : "${DB_CONN:?}" "${DB_PASSWORD:?}" "${TEAM_BACKUP_KEY:?}" "${GH_PUSH_TOKEN:?}" "${GL_MIRROR_TOKEN:?}" ;;
  mirror)  : "${GH_PUSH_TOKEN:?}" "${GL_MIRROR_TOKEN:?}" ;;
  watchdog) : "${GH_PUSH_TOKEN:?}" ;;
  probe)   : "${GH_PUSH_TOKEN:?}" "${GL_MIRROR_TOKEN:?}" ;;
  *) echo "unknown job"; exit 9 ;;
esac
GL_MIRROR_TOKEN="${GL_MIRROR_TOKEN:-none}"
GHREPO=https://github.com/llmm-ai-26895/n8n-backups.git
GLREPO=https://gitlab.com/llmm-ai-26895/n8n-backups-mirror.git
GH_AUTH="Authorization: Basic $(printf 'x-access-token:%s' "$GH_PUSH_TOKEN" | base64 -w0)"
GL_AUTH="Authorization: Basic $(printf 'oauth2:%s' "$GL_MIRROR_TOKEN" | base64 -w0)"
echo "::add-mask::$(printf 'x-access-token:%s' "$GH_PUSH_TOKEN" | base64 -w0)"
echo "::add-mask::$(printf 'oauth2:%s' "$GL_MIRROR_TOKEN" | base64 -w0)"
GH(){ git -c "http.extraheader=$GH_AUTH" "$@" 2>/dev/null; }
GLG(){ git -c "http.extraheader=$GL_AUTH" "$@" 2>/dev/null; }
PGBIN=/usr/lib/postgresql/17/bin
TS=$(date -u +%Y-%m-%dT%H:%MZ)
RUN="runner ${GITHUB_RUN_ID:-local}"
echo "job=$JOB ts=$TS"
if [ "$JOB" = probe ]; then
  echo "gh main: $(GH ls-remote $GHREPO refs/heads/main | cut -c1-12)"; echo "gl main: $(GLG ls-remote $GLREPO refs/heads/main | cut -c1-12)"; exit 0
fi
rm -rf /tmp/repo; GH clone -q $GHREPO /tmp/repo || { echo "CLONE_FAIL"; exit 1; }
cd /tmp/repo; git config user.name backup-bot; git config user.email llmm26895+ai@gmail.com
parity(){
  # reconcile with concurrent writers (agents push d1 exports): rebase, push GitHub, then mirror; retry before declaring a mismatch
  M=no
  for i in 1 2 3; do
    GH pull --rebase -q origin main
    GH push -q origin HEAD:main || { sleep 10; continue; }
    GLG push -q $GLREPO HEAD:main
    GHH=$(GH ls-remote origin refs/heads/main | cut -f1); GLH=$(GLG ls-remote $GLREPO refs/heads/main | cut -f1)
    [ -n "$GHH" ] && [ "$GHH" = "$GLH" ] && { M=yes; break; }
    sleep 15
  done
  GHH=$(git rev-parse HEAD)
  # mirror backups-inworker branch (HEAD-for-branch, no rebase; agents push d1 exports directly)
  MBI=no; BIH=""; GLBI=""
  if GH fetch -q origin refs/heads/backups-inworker; then
    BIH=$(git rev-parse FETCH_HEAD)
    for i in 1 2 3; do
      GLG push -q $GLREPO "$BIH:refs/heads/backups-inworker"
      GLBI=$(GLG ls-remote $GLREPO refs/heads/backups-inworker | cut -f1)
      [ -n "$GLBI" ] && [ "$BIH" = "$GLBI" ] && { MBI=yes; break; }
      sleep 15
    done
  fi
  echo "$TS | llmm-ai-26895/n8n-backups | branch backups-inworker | github ${BIH:-none} | gitlab ${GLBI:-none} | MATCH $MBI" >> incidents.md
  echo "$TS | llmm-ai-26895/n8n-backups | github $GHH | gitlab ${GLH:-none} | MATCH $M" >> incidents.md
  if [ "$M" = no ]; then N=$(printf '%02d' $(( $(grep -c "INC-$(date -u +%Y%m%d)-" incidents.md) + 1 ))); echo "$TS | INC-$(date -u +%Y%m%d)-$N | mirror | github $GHH vs gitlab ${GLH:-none} | runbook scenario 5 | $RUN" >> incidents.md; fi
  git add incidents.md; git commit -qm "mirror parity log $TS match=$M ($JOB, public runner)" || true
  GH pull --rebase -q origin main; GH push -q origin HEAD:main && GLG push -q $GLREPO HEAD:main
  echo "parity match=$M"
}
case "$JOB" in
nightly)
  mkdir -p dumps; D="dumps/$(date -u +%Y-%m-%dT%H%MZ).dump.enc"
  if ! PGPASSWORD="$DB_PASSWORD" "$PGBIN"/pg_dump "$DB_CONN" -n n8n -Fc -f /tmp/n8n.dump 2>/dev/null; then
    echo "$TS | nightly-backup ($RUN) | fail | pg_dump error | none" >> incidents.md; git add incidents.md; git commit -qm "incident log: fail $TS"; GH push -q origin HEAD:main; echo "PG_DUMP_FAIL"; exit 2; fi
  CNT=$("$PGBIN"/pg_restore -l /tmp/n8n.dump | wc -l)
  openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -in /tmp/n8n.dump -out "$D" -pass env:TEAM_BACKUP_KEY || { echo ENC_FAIL; exit 3; }
  V=$(openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -in "$D" -pass env:TEAM_BACKUP_KEY | "$PGBIN"/pg_restore -l | wc -l)
  [ "$V" = "$CNT" ] || { echo VERIFY_FAIL; exit 4; }
  rm -f /tmp/n8n.dump; SIZE=$(stat -c%s "$D"); SHA=$(sha256sum "$D" | cut -d' ' -f1)
  echo "$TS | nightly-backup ($RUN, https://github.com/${GITHUB_REPOSITORY:-llmm-ai-26895/backup-runner}/actions/runs/${GITHUB_RUN_ID:-0}) | success | $D | $SIZE bytes | sha256 $SHA | verify_toc $V" >> incidents.md
  git add dumps/ incidents.md; git commit -qm "nightly encrypted pg_dump $TS (public runner)"
  ls -1t dumps/*.enc | tail -n +15 | xargs -r git rm -q; git commit -qm 'retention: keep last 14' || true
  parity
  echo "nightly ok: $D $SIZE bytes toc=$V"
  [ -n "${HEALTHCHECKS_PING_URL:-}" ] && curl -fsS -m 10 --retry 2 "$HEALTHCHECKS_PING_URL" >/dev/null 2>&1 || true ;;
mirror) parity ;;
watchdog)
  NOW=$(date -u +%s); PROBLEMS=""
  age(){ T=$(git log -1 --format=%ct -- "$1"); [ -z "$T" ] && echo 999999 || echo $(( (NOW - T) / 3600 )); }
  AD=$(age dumps/); AD1=$(age d1/)
  [ "$AD" -gt 30 ] && PROBLEMS="$PROBLEMS pg_dump_age_${AD}h"; [ "$AD1" -gt 30 ] && PROBLEMS="$PROBLEMS d1_backup_age_${AD1}h"
  LAST=$(grep 'MATCH ' incidents.md | grep -v '^#' | tail -1); case "$LAST" in *"MATCH yes"*) PAR=yes;; *) PAR=no;; esac
  [ "$PAR" = no ] && PROBLEMS="$PROBLEMS parity_no"
  echo "dumps_age_h=$AD d1_age_h=$AD1 parity=$PAR problems=[$PROBLEMS]"
  if [ -n "$PROBLEMS" ]; then
    echo "$TS | dr-watchdog ($RUN) | STALE:$PROBLEMS" >> incidents.md; git add incidents.md; git commit -qm "dr-watchdog: stale $TS"; GH push -q origin HEAD:main
    [ -n "${HEALTHCHECKS_PING_URL:-}" ] && curl -fsS -m 10 --retry 2 "$HEALTHCHECKS_PING_URL/fail" >/dev/null 2>&1 || true
  fi ;;
*) echo "unknown job"; exit 9 ;;
esac
