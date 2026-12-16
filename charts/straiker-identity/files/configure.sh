#!/bin/bash
# Applies the realm configuration the installer rendered into /config, through Keycloak's admin CLI. Idempotent: each
# object is created when missing and updated in place otherwise. Nothing is deleted (an identity provider that is
# removed from the install stays until an administrator deletes it: deleting it would drop its users' links).
#
# /config (Secret config.secretName):
#   realm.json                    realm settings (policies, SMTP, brute force, sessions, audit events)
#   users-profile.json            user profile (email required, first/last name optional)
#   client-console.json           the console's OIDC client
#   idp-<alias>.json              one identity provider each (SAML / OIDC / social)
#   idpmapper-<alias>--<n>.json   its mappers (by name)
#   ldap.json                     LDAP / Active Directory user federation (optional)
#   user-admin.json               the first administrator (created once, never updated)
set -euo pipefail

KCADM=/opt/keycloak/bin/kcadm.sh
CFG=/tmp/kcadm.config
kc() { "${KCADM}" "$@" --config "${CFG}"; }
log() { echo "[keycloak-config] $*"; }

# Keycloak may still be starting (or another replica migrating the schema): retry the admin login for up to 10 minutes.
for i in $(seq 1 120); do
  if "${KCADM}" config credentials --config "${CFG}" --server "${KC_URL}" --realm master \
      --user "${KC_ADMIN_USER}" --password "${KC_ADMIN_PASSWORD}" >/dev/null 2>&1; then
    break
  fi
  if [[ "${i}" == 120 ]]; then
    log "ERROR: cannot log in to ${KC_URL} as ${KC_ADMIN_USER}."
    exit 1
  fi
  sleep 5
done
log "Logged in to ${KC_URL}."

# One value per line (csv, no quotes) of a field across a listing; empty when nothing matches.
ids() { kc get "$@" --fields id --format csv --noquotes 2>/dev/null | sed '/^$/d' || true; }

# Realm.
if kc get "realms/${REALM}" >/dev/null 2>&1; then
  kc update "realms/${REALM}" -f /config/realm.json
  log "Realm ${REALM} updated."
else
  kc create realms -f /config/realm.json
  log "Realm ${REALM} created."
fi
if [[ -f /config/users-profile.json ]]; then
  kc update users/profile -r "${REALM}" -f /config/users-profile.json >/dev/null
  log "User profile updated (email required, names optional)."
fi

# The console's client.
cid="$(ids clients -r "${REALM}" -q "clientId=${CONSOLE_CLIENT_ID}" | head -1)"
if [[ -n "${cid}" ]]; then
  kc update "clients/${cid}" -r "${REALM}" -f /config/client-console.json
  log "Client ${CONSOLE_CLIENT_ID} updated."
else
  kc create clients -r "${REALM}" -f /config/client-console.json
  log "Client ${CONSOLE_CLIENT_ID} created."
fi

# The master realm (Keycloak's own admin) is not routed by the edge, but a customer ingress (edge type none) may expose
# it: lock out password guessing there too.
kc update realms/master -s bruteForceProtected=true -s failureFactor=5 -s permanentLockout=false \
  -s waitIncrementSeconds=60 -s maxFailureWaitSeconds=900

# MFA: off = no TOTP at all, optional = users may enrol (account console), required = every new user enrols at their
# first sign-in. "Every" includes users who arrive through SSO or LDAP: Keycloak adds default required actions to every
# account it creates. When the customer's identity provider already enforces MFA, use optional.
case "${MFA}" in
  off) kc update authentication/required-actions/CONFIGURE_TOTP -r "${REALM}" -s enabled=false -s defaultAction=false ;;
  required) kc update authentication/required-actions/CONFIGURE_TOTP -r "${REALM}" -s enabled=true -s defaultAction=true ;;
  *) kc update authentication/required-actions/CONFIGURE_TOTP -r "${REALM}" -s enabled=true -s defaultAction=false ;;
esac
log "MFA: ${MFA}."

# Identity providers and their mappers.
shopt -s nullglob
for f in /config/idp-*.json; do
  alias="${f#/config/idp-}"
  alias="${alias%.json}"
  if kc get "identity-provider/instances/${alias}" -r "${REALM}" >/dev/null 2>&1; then
    kc update "identity-provider/instances/${alias}" -r "${REALM}" -f "${f}"
    log "Identity provider ${alias} updated."
  else
    kc create identity-provider/instances -r "${REALM}" -f "${f}"
    log "Identity provider ${alias} created."
  fi
  existing="$(kc get "identity-provider/instances/${alias}/mappers" -r "${REALM}" --fields id,name --format csv --noquotes 2>/dev/null || true)"
  for m in /config/idpmapper-"${alias}"--*.json; do
    name="${m#/config/idpmapper-"${alias}"--}"
    name="${name%.json}"
    # Pure bash: the Keycloak image has no awk/jq/python.
    mid=""
    while IFS=, read -r row_id row_name; do
      if [[ "${row_name}" == "${name}" ]]; then mid="${row_id}"; break; fi
    done <<<"${existing}"
    if [[ -n "${mid}" ]]; then
      kc update "identity-provider/instances/${alias}/mappers/${mid}" -r "${REALM}" -f "${m}" -s "id=${mid}"
    else
      kc create "identity-provider/instances/${alias}/mappers" -r "${REALM}" -f "${m}"
    fi
  done
done

# LDAP / Active Directory.
if [[ -f /config/ldap.json ]]; then
  # Connect and bind first: Keycloak saves a wrong URL or password without complaint, and its sync then reports success.
  if [[ -f /config/ldap-test.json ]]; then
    if ! out="$(kc create testLDAPConnection -r "${REALM}" -f /config/ldap-test.json 2>&1)"; then
      log "ERROR: cannot connect or bind to the LDAP directory (${out##*$'\n'}). Check --ldap-url, --ldap-bind-dn, LDAP_BIND_PASSWORD"
      log "       and that the cluster can reach the directory (and trusts its certificate: --ca-bundle-file)."
      exit 1
    fi
    log "LDAP directory reachable; bind login accepted."
  fi
  lid="$(ids components -r "${REALM}" -q name=ldap -q type=org.keycloak.storage.UserStorageProvider | head -1)"
  if [[ -n "${lid}" ]]; then
    kc update "components/${lid}" -r "${REALM}" -f /config/ldap.json
    log "LDAP federation updated."
  else
    kc create components -r "${REALM}" -f /config/ldap.json
    lid="$(ids components -r "${REALM}" -q name=ldap -q type=org.keycloak.storage.UserStorageProvider | head -1)"
    log "LDAP federation created."
  fi
  # Import the directory's users now (later changes are picked up at sign-in and by the periodic sync, if enabled).
  if [[ -n "${lid}" ]]; then
    kc create "user-storage/${lid}/sync?action=triggerFullSync" -r "${REALM}" >/dev/null 2>&1 \
      || log "WARN: the first LDAP sync failed; users are still looked up in the directory when they sign in."
  fi
fi

# First administrator: created once with a temporary password and "set a new password" (and TOTP when required) at the
# first sign-in. Never updated afterwards, so a re-run cannot reset a password they chose.
if [[ -f /config/user-admin.json && -n "${ADMIN_EMAIL}" ]]; then
  uid="$(ids users -r "${REALM}" -q "email=${ADMIN_EMAIL}" -q exact=true | head -1)"
  if [[ -z "${uid}" ]]; then
    kc create users -r "${REALM}" -f /config/user-admin.json
    uid="$(ids users -r "${REALM}" -q "email=${ADMIN_EMAIL}" -q exact=true | head -1)"
    log "First administrator ${ADMIN_EMAIL} created."
    if [[ "${SMTP_ENABLED}" == "true" && -n "${uid}" ]]; then
      if kc update "users/${uid}/execute-actions-email" -r "${REALM}" -b '["UPDATE_PASSWORD"]' \
          -q "client_id=${CONSOLE_CLIENT_ID}" -q "redirect_uri=${CONSOLE_ORIGIN}/login" -q lifespan=604800 >/dev/null 2>&1; then
        log "Sent ${ADMIN_EMAIL} a link to set their password (valid 7 days)."
      else
        log "WARN: could not email ${ADMIN_EMAIL}; they can sign in with the temporary password instead."
      fi
    fi
  else
    log "First administrator ${ADMIN_EMAIL} already exists; left as is."
  fi
fi

log "Done."
