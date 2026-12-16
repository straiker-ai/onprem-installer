#!/usr/bin/env python3
"""Renders the Keycloak realm configuration that charts/straiker-identity's config Job applies (files/configure.sh).

Called by install-straiker.sh (phase identity). Inputs come from the environment, never argv (secrets); the output
directory becomes the Kubernetes Secret the Job mounts at /config:

  realm.json, users-profile.json, client-console.json, idp-<alias>.json, idpmapper-<alias>--<name>.json,
  ldap.json, user-admin.json

Environment:
  OUT_DIR, REALM, ORIGIN (console origin, https://host[:port]), CONSOLE_CLIENT_ID, CONSOLE_CLIENT_SECRET,
  DISPLAY_NAME, PASSWORD_POLICY, MFA (off|optional|required)
  SMTP_HOST, SMTP_PORT, SMTP_FROM, SMTP_FROM_NAME, SMTP_TLS (starttls|ssl|none), SMTP_USERNAME, SMTP_PASSWORD
  ADMIN_EMAIL, ADMIN_TEMP_PASSWORD
  SSO_TYPE (SAML|OIDC|Google|Microsoft|GitHub|Facebook), SSO_ALIAS, SSO_DISPLAY_NAME, SSO_CLIENT_ID,
  SSO_CLIENT_SECRET, SSO_EMAIL_CLAIM, SSO_TENANT_ID, SSO_SAML_METADATA (XML), SSO_OIDC_DISCOVERY (JSON)
  LDAP_URL, LDAP_BIND_DN, LDAP_BIND_PASSWORD, LDAP_USERS_DN, LDAP_VENDOR (ad|other), LDAP_USER_FILTER, LDAP_START_TLS
"""
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

E = os.environ
OUT = E["OUT_DIR"]
REALM = E.get("REALM", "straiker")
ORIGIN = E["ORIGIN"].rstrip("/")

DEFAULT_PASSWORD_POLICY = (
    "length(12) and upperCase(1) and lowerCase(1) and digits(1) and specialChars(1) "
    "and notUsername(undefined) and notEmail(undefined) and passwordHistory(5)"
)
SAML_EMAIL_ATTRIBUTES = [
    "email",
    "mail",
    "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress",
    "urn:oid:0.9.2342.19200300.100.1.3",
]


def write(name, obj):
    with open(os.path.join(OUT, name), "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2, sort_keys=True)


def die(msg):
    print("ERROR: " + msg, file=sys.stderr)
    sys.exit(1)


def realm():
    smtp_host = E.get("SMTP_HOST", "")
    r = {
        "realm": REALM,
        "enabled": True,
        "displayName": E.get("DISPLAY_NAME") or "Straiker",
        # Users exist only when an administrator creates them, they sign in through the customer's provider, or the
        # directory (LDAP) knows them; nobody registers themselves.
        "registrationAllowed": False,
        "registrationEmailAsUsername": True,
        "loginWithEmailAllowed": True,
        "duplicateEmailsAllowed": False,
        "editUsernameAllowed": False,
        "rememberMe": False,
        "verifyEmail": False,
        # "Forgot password?" sends a reset link: only offered when there is a mail relay.
        "resetPasswordAllowed": bool(smtp_host),
        "sslRequired": "external",
        "passwordPolicy": E.get("PASSWORD_POLICY") or DEFAULT_PASSWORD_POLICY,
        # Lockout: 5 failures, then waits that grow from 1 to 15 minutes (never a permanent lock an admin must clear).
        "bruteForceProtected": True,
        "permanentLockout": False,
        "failureFactor": 5,
        "waitIncrementSeconds": 60,
        "maxFailureWaitSeconds": 900,
        "minimumQuickLoginWaitSeconds": 60,
        "quickLoginCheckMilliSeconds": 1000,
        "maxDeltaTimeSeconds": 43200,
        # The console's session lasts as long as the ID token (1 hour, as with Cognito); Keycloak's own session then
        # signs the user back in without a password for up to 10 hours, unless they were idle for an hour.
        "accessTokenLifespan": 3600,
        "ssoSessionIdleTimeout": 3600,
        "ssoSessionMaxLifespan": 36000,
        # Audit trail: sign-ins (incl. failures) and admin changes, kept 90 days in Keycloak's database.
        "eventsEnabled": True,
        "eventsExpiration": 7776000,
        "adminEventsEnabled": True,
        "adminEventsDetailsEnabled": False,
        "internationalizationEnabled": False,
    }
    if smtp_host:
        tls = (E.get("SMTP_TLS") or "starttls").lower()
        user = E.get("SMTP_USERNAME", "")
        smtp = {
            "host": smtp_host,
            "port": E.get("SMTP_PORT") or ("465" if tls == "ssl" else "587"),
            "from": E["SMTP_FROM"],
            "fromDisplayName": E.get("SMTP_FROM_NAME") or "Straiker",
            "starttls": "true" if tls == "starttls" else "false",
            "ssl": "true" if tls == "ssl" else "false",
            "auth": "true" if user else "false",
        }
        if user:
            smtp["user"] = user
            smtp["password"] = E.get("SMTP_PASSWORD", "")
        r["smtpServer"] = smtp
    return r


def users_profile():
    """Email is the identity; first and last name are optional, so a provider that sends no names (common with SAML)
    does not stop the user on a "complete your profile" page."""
    admin_only = {"view": ["admin", "user"], "edit": ["admin"]}
    user_edit = {"view": ["admin", "user"], "edit": ["admin", "user"]}
    return {
        "unmanagedAttributePolicy": "ADMIN_EDIT",
        "attributes": [
            {
                "name": "username",
                "displayName": "${username}",
                "validations": {"length": {"min": 3, "max": 255}, "username-prohibited-characters": {}, "up-username-not-idn-homograph": {}},
                "permissions": admin_only,
                "multivalued": False,
            },
            {
                "name": "email",
                "displayName": "${email}",
                "validations": {"email": {}, "length": {"max": 255}},
                "required": {"roles": ["user"]},
                "permissions": admin_only,
                "multivalued": False,
            },
            {
                "name": "firstName",
                "displayName": "${firstName}",
                "validations": {"length": {"max": 255}, "person-name-prohibited-characters": {}},
                "permissions": user_edit,
                "multivalued": False,
            },
            {
                "name": "lastName",
                "displayName": "${lastName}",
                "validations": {"length": {"max": 255}, "person-name-prohibited-characters": {}},
                "permissions": user_edit,
                "multivalued": False,
            },
        ],
        "groups": [
            {"name": "user-metadata", "displayHeader": "User metadata", "displayDescription": "Attributes, which refer to user metadata"}
        ],
    }


def console_client():
    secret = E.get("CONSOLE_CLIENT_SECRET", "")
    if not secret:
        die("CONSOLE_CLIENT_SECRET is empty")
    return {
        "clientId": E.get("CONSOLE_CLIENT_ID") or "straiker-console",
        "name": "Straiker console",
        "enabled": True,
        "protocol": "openid-connect",
        "publicClient": False,
        "clientAuthenticatorType": "client-secret",
        "secret": secret,
        "standardFlowEnabled": True,
        "implicitFlowEnabled": False,
        "directAccessGrantsEnabled": False,
        "serviceAccountsEnabled": False,
        "frontchannelLogout": True,
        "rootUrl": ORIGIN,
        "baseUrl": ORIGIN + "/",
        # /login: where the first admin's set-password email returns them (execute-actions-email redirect_uri).
        "redirectUris": [ORIGIN + "/login/oidc/callback", ORIGIN + "/login"],
        "webOrigins": [ORIGIN],
        "attributes": {
            "pkce.code.challenge.method": "S256",
            "post.logout.redirect.uris": ORIGIN + "/*",
        },
        "defaultClientScopes": ["web-origins", "acr", "basic", "profile", "email", "roles"],
        "optionalClientScopes": ["offline_access", "address", "phone", "microprofile-jwt"],
    }


def saml_idp(alias, display):
    xml = E.get("SSO_SAML_METADATA", "")
    if not xml.strip():
        die("SAML: the identity provider's metadata is empty")
    try:
        root = ET.fromstring(xml)
    except ET.ParseError as e:
        die("SAML: the metadata is not valid XML (%s)" % e)

    def local(tag):
        return tag.rsplit("}", 1)[-1]

    ed = root if local(root.tag) == "EntityDescriptor" else next((el for el in root.iter() if local(el.tag) == "EntityDescriptor"), None)
    if ed is None:
        die("SAML: no EntityDescriptor in the metadata")
    idp = next((el for el in ed.iter() if local(el.tag) == "IDPSSODescriptor"), None)
    if idp is None:
        die("SAML: no IDPSSODescriptor in the metadata (is it the identity provider's metadata?)")
    sso = {el.get("Binding", ""): el.get("Location", "") for el in idp if local(el.tag) == "SingleSignOnService"}
    slo = {el.get("Binding", ""): el.get("Location", "") for el in idp if local(el.tag) == "SingleLogoutService"}
    post = "urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST"
    redirect = "urn:oasis:names:tc:SAML:2.0:bindings:HTTP-Redirect"
    sso_url = sso.get(post) or sso.get(redirect)
    if not sso_url:
        die("SAML: no HTTP-POST or HTTP-Redirect SingleSignOnService in the metadata")
    certs = []
    for kd in (el for el in idp if local(el.tag) == "KeyDescriptor"):
        if kd.get("use", "signing") != "signing":
            continue
        for c in kd.iter():
            if local(c.tag) == "X509Certificate" and c.text:
                certs.append(re.sub(r"\s+", "", c.text))
    if not certs:
        die("SAML: no signing certificate in the metadata")
    want_signed = idp.get("WantAuthnRequestsSigned", "false").lower() == "true"
    slo_url = slo.get(post) or slo.get(redirect) or ""
    config = {
        "idpEntityId": ed.get("entityID", ""),
        # Our side (service provider): the realm's URL, the same entity ID the metadata at
        # <origin>/auth/realms/<realm>/broker/<alias>/endpoint/descriptor shows.
        "entityId": "%s/auth/realms/%s" % (ORIGIN, REALM),
        "singleSignOnServiceUrl": sso_url,
        "singleLogoutServiceUrl": slo_url,
        "postBindingAuthnRequest": "true" if sso_url == sso.get(post) else "false",
        "postBindingResponse": "true",
        "postBindingLogout": "true" if slo_url and slo_url == slo.get(post) else "false",
        "validateSignature": "true",
        "signingCertificate": ",".join(dict.fromkeys(certs)),
        "wantAssertionsSigned": "false",
        "wantAssertionsEncrypted": "false",
        "wantAuthnRequestsSigned": "true" if want_signed else "false",
        "signatureAlgorithm": "RSA_SHA256",
        "xmlSigKeyInfoKeyNameTransformer": "KEY_ID",
        "nameIDPolicyFormat": "urn:oasis:names:tc:SAML:1.1:nameid-format:emailAddress",
        "principalType": "SUBJECT",
        "allowCreate": "true",
        "forceAuthn": "false",
        "syncMode": "FORCE",
        "guiOrder": "1",
    }
    mappers = {}
    claims = [E["SSO_EMAIL_CLAIM"]] if E.get("SSO_EMAIL_CLAIM") else SAML_EMAIL_ATTRIBUTES
    for i, attr in enumerate(claims):
        mappers["email-%d" % i] = {
            "name": "email-%d" % i,
            "identityProviderAlias": alias,
            "identityProviderMapper": "saml-user-attribute-idp-mapper",
            "config": {"syncMode": "FORCE", "attribute.name": attr, "user.attribute": "email"},
        }
    for name, attrs, target in (
        ("first-name", ["givenName", "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/givenname", "firstName"], "firstName"),
        ("last-name", ["sn", "surname", "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/surname", "lastName"], "lastName"),
    ):
        for i, attr in enumerate(attrs):
            mappers["%s-%d" % (name, i)] = {
                "name": "%s-%d" % (name, i),
                "identityProviderAlias": alias,
                "identityProviderMapper": "saml-user-attribute-idp-mapper",
                "config": {"syncMode": "FORCE", "attribute.name": attr, "user.attribute": target},
            }
    return {"providerId": "saml", "config": config}, mappers


def oidc_idp(alias, display):
    raw = E.get("SSO_OIDC_DISCOVERY", "")
    try:
        d = json.loads(raw)
    except ValueError:
        die("OIDC: the provider's discovery document (.well-known/openid-configuration) is missing or not JSON")
    for k in ("issuer", "authorization_endpoint", "token_endpoint", "jwks_uri"):
        if not d.get(k):
            die("OIDC: the discovery document has no %s" % k)
    config = {
        "issuer": d["issuer"],
        "authorizationUrl": d["authorization_endpoint"],
        "tokenUrl": d["token_endpoint"],
        "jwksUrl": d["jwks_uri"],
        "userInfoUrl": d.get("userinfo_endpoint", ""),
        "logoutUrl": d.get("end_session_endpoint", ""),
        "useJwksUrl": "true",
        "validateSignature": "true",
        "clientId": E["SSO_CLIENT_ID"],
        "clientSecret": E.get("SSO_CLIENT_SECRET", ""),
        # client_secret_post works with every provider (PingOne, Okta, Entra ID, Auth0); Basic is not universal.
        "clientAuthMethod": "client_secret_post",
        "defaultScope": "openid email profile",
        "pkceEnabled": "true",
        "pkceMethod": "S256",
        "syncMode": "FORCE",
        "guiOrder": "1",
    }
    mappers = {}
    if E.get("SSO_EMAIL_CLAIM"):
        mappers["email"] = {
            "name": "email",
            "identityProviderAlias": alias,
            "identityProviderMapper": "oidc-user-attribute-idp-mapper",
            "config": {"syncMode": "FORCE", "claim": E["SSO_EMAIL_CLAIM"], "user.attribute": "email"},
        }
    return {"providerId": "oidc", "config": config}, mappers


def social_idp(provider_id):
    config = {
        "clientId": E["SSO_CLIENT_ID"],
        "clientSecret": E.get("SSO_CLIENT_SECRET", ""),
        "syncMode": "FORCE",
        "guiOrder": "1",
    }
    if provider_id == "google":
        config["defaultScope"] = "openid email profile"
        domains = [x.strip() for x in E.get("SSO_DOMAINS", "").split(",") if x.strip()]
        if len(domains) == 1:
            # Google Workspace: only accounts of that domain (the console checks the allowed domains as well).
            config["hostedDomain"] = domains[0]
    if provider_id == "microsoft":
        config["defaultScope"] = "openid email profile"
        if E.get("SSO_TENANT_ID"):
            config["tenantId"] = E["SSO_TENANT_ID"]
    if provider_id == "github":
        config["defaultScope"] = "user:email"
    return {"providerId": provider_id, "config": config}, {}


def identity_provider():
    t = E.get("SSO_TYPE", "")
    if not t:
        return
    alias = E["SSO_ALIAS"]
    display = E.get("SSO_DISPLAY_NAME") or alias
    if t == "SAML":
        idp, mappers = saml_idp(alias, display)
    elif t == "OIDC":
        idp, mappers = oidc_idp(alias, display)
    elif t in ("Google", "Microsoft", "GitHub", "Facebook"):
        idp, mappers = social_idp(t.lower())
    else:
        die("unsupported SSO type %r" % t)
    idp.update({
        "alias": alias,
        "displayName": display,
        "enabled": True,
        # The provider vouches for the email (users are matched to their console account by it).
        "trustEmail": True,
        "storeToken": False,
        "addReadTokenRoleOnCreate": False,
        "linkOnly": False,
        "hideOnLogin": False,
        "firstBrokerLoginFlowAlias": "first broker login",
    })
    write("idp-%s.json" % alias, idp)
    for name, m in mappers.items():
        write("idpmapper-%s--%s.json" % (alias, name), m)


def ldap():
    url = E.get("LDAP_URL", "")
    if not url:
        return
    ad = (E.get("LDAP_VENDOR") or "ad").lower() == "ad"
    cfg = {
        "enabled": ["true"],
        "priority": ["0"],
        "vendor": ["ad" if ad else "other"],
        "connectionUrl": [url],
        "startTls": ["true" if E.get("LDAP_START_TLS", "").lower() == "true" else "false"],
        "useTruststoreSpi": ["always"],
        "connectionPooling": ["true"],
        "authType": ["simple"],
        "bindDn": [E["LDAP_BIND_DN"]],
        "bindCredential": [E.get("LDAP_BIND_PASSWORD", "")],
        "usersDn": [E["LDAP_USERS_DN"]],
        "searchScope": ["2"],
        "editMode": ["READ_ONLY"],
        "importEnabled": ["true"],
        "syncRegistrations": ["false"],
        "usernameLDAPAttribute": ["sAMAccountName" if ad else "uid"],
        "rdnLDAPAttribute": ["cn" if ad else "uid"],
        "uuidLDAPAttribute": ["objectGUID" if ad else "entryUUID"],
        "userObjectClasses": ["person, organizationalPerson, user" if ad else "inetOrgPerson, organizationalPerson"],
        "pagination": ["true"],
        "trustEmail": ["true"],
        "validatePasswordPolicy": ["false"],
        "fullSyncPeriod": ["-1"],
        "changedSyncPeriod": ["86400"],
        "cachePolicy": ["DEFAULT"],
    }
    if E.get("LDAP_USER_FILTER"):
        cfg["customUserSearchFilter"] = [E["LDAP_USER_FILTER"]]
    write("ldap.json", {
        "name": "ldap",
        "providerId": "ldap",
        "providerType": "org.keycloak.storage.UserStorageProvider",
        # No parentId: Keycloak then uses the realm's internal id (a UUID, not the realm name). Setting the
        # name here leaves the component orphaned: no federation, and the lookup by type never finds it.
        "config": cfg,
    })
    # Body for Keycloak's LDAP connection test (configure.sh runs it before saving: a wrong URL or bind login otherwise
    # goes unnoticed, since a full sync against an unreachable directory reports "0 imported users" and succeeds).
    write("ldap-test.json", {
        "action": "testAuthentication",
        "connectionUrl": url,
        "authType": "simple",
        "bindDn": E["LDAP_BIND_DN"],
        "bindCredential": E.get("LDAP_BIND_PASSWORD", ""),
        "startTls": cfg["startTls"][0],
        "useTruststoreSpi": "always",
    })


def admin_user():
    email = E.get("ADMIN_EMAIL", "")
    if not email:
        return
    pw = E.get("ADMIN_TEMP_PASSWORD", "")
    if not pw:
        die("ADMIN_TEMP_PASSWORD is empty")
    actions = ["UPDATE_PASSWORD"]
    if (E.get("MFA") or "optional") == "required":
        actions.append("CONFIGURE_TOTP")
    write("user-admin.json", {
        "username": email.lower(),
        "email": email.lower(),
        "emailVerified": True,
        "enabled": True,
        "requiredActions": actions,
        "credentials": [{"type": "password", "value": pw, "temporary": True}],
    })


def main():
    os.makedirs(OUT, exist_ok=True)
    write("realm.json", realm())
    write("users-profile.json", users_profile())
    write("client-console.json", console_client())
    identity_provider()
    ldap()
    admin_user()


if __name__ == "__main__":
    main()
