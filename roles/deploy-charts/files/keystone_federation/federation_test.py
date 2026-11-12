#!/usr/bin/env python3
#    Licensed under the Apache License, Version 2.0 (the "License"); you may
#    not use this file except in compliance with the License. You may obtain
#    a copy of the License at
#
#         http://www.apache.org/licenses/LICENSE-2.0
#
#    Unless required by applicable law or agreed to in writing, software
#    distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
#    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
#    License for the specific language governing permissions and limitations
#    under the License.

"""Log in to keystone through the Apache auth modules of the API sidecar.

Runs in a pod inside the cluster (see test.sh) and talks to keystone through
its Service, that is through the Apache sidecar. It:

1. creates, as the admin, a group with the member role on a project, the
   identity providers "kerberos" and "keycloak", their mappings (every
   federated user goes to that group) and their protocols;
2. gets a Kerberos ticket for alice and calls the federated auth URL of
   "kerberos" with SPNEGO: mod_auth_gssapi checks the ticket and sets
   REMOTE_USER;
3. logs in to the federated auth URL of "keycloak" the way a browser would:
   mod_auth_mellon redirects to Keycloak, the script fills in the login form,
   posts the SAML response back to mellon, which sets MELLON_NAME_ID and
   MELLON_IDP;
4. for each of the two unscoped tokens checks the user name and gets a token
   scoped to the project with it.

Both logins only work if Apache passes these variables to keystone, which is
what the uwsgi protocol between the sidecar and uWSGI is for.
"""

import html.parser
import json
import os
import subprocess
import sys
import tempfile

import requests

KEYSTONE = os.environ["OS_AUTH_URL"].rstrip("/")
if not KEYSTONE.endswith("/v3"):
    KEYSTONE += "/v3"
CA = os.environ["OS_CACERT"]
REALM = "OSH.TEST"
KDC = os.environ["KDC_HOST"]
KEYCLOAK_ENTITY_ID = os.environ["KEYCLOAK_ENTITY_ID"]
ALICE_PASSWORD = os.environ["ALICE_PASSWORD"]

GROUP = "federated-users"
PROJECT = "federation-test"
ROLE = "member"

KRB_AUTH = (KEYSTONE + "/OS-FEDERATION/identity_providers/kerberos"
            "/protocols/mapped/auth")
SAML_AUTH = (KEYSTONE + "/OS-FEDERATION/identity_providers/keycloak"
             "/protocols/saml2/auth")


def log(msg):
    print(msg, flush=True)


def check(resp, *codes):
    if resp.status_code not in codes:
        raise SystemExit("%s %s -> %s, expected %s\n%s" % (
            resp.request.method, resp.request.url, resp.status_code,
            codes, resp.text[:2000]))
    return resp


class Admin:
    def __init__(self):
        body = {"auth": {
            "identity": {"methods": ["password"], "password": {"user": {
                "name": os.environ["OS_USERNAME"],
                "domain": {"name": os.environ["OS_USER_DOMAIN_NAME"]},
                "password": os.environ["OS_PASSWORD"]}}},
            "scope": {"project": {
                "name": os.environ["OS_PROJECT_NAME"],
                "domain": {"name": os.environ["OS_PROJECT_DOMAIN_NAME"]}}}}}
        resp = check(requests.post(KEYSTONE + "/auth/tokens", json=body,
                                   verify=CA), 201)
        self.headers = {"X-Auth-Token": resp.headers["X-Subject-Token"]}

    def call(self, method, path, *codes, headers=None, **kwargs):
        resp = requests.request(method, KEYSTONE + path,
                                headers=dict(self.headers, **(headers or {})),
                                verify=CA, **kwargs)
        return check(resp, *codes)

    def get_or_create(self, collection, key, name, body):
        found = self.call("GET", "/%s?name=%s" % (collection, name),
                          200).json()[collection]
        if found:
            return found[0]["id"]
        return self.call("POST", "/" + collection, 201,
                         json={key: body}).json()[key]["id"]

    def put(self, path, key, body):
        # Create, or replace what an earlier run of the test left.
        resp = self.call("PUT", path, 201, 409, json={key: body})
        if resp.status_code == 409:
            self.call("PATCH", path, 200, json={key: body})


def setup(admin):
    group_id = admin.get_or_create(
        "groups", "group", GROUP, {"name": GROUP, "domain_id": "default"})
    project_id = admin.get_or_create(
        "projects", "project", PROJECT,
        {"name": PROJECT, "domain_id": "default"})
    role_id = admin.call("GET", "/roles?name=" + ROLE, 200).json()["roles"][0]["id"]
    admin.call("PUT", "/projects/%s/groups/%s/roles/%s" % (
        project_id, group_id, role_id), 204)

    for idp, remote, protocol, remote_ids in (
            ("kerberos", "REMOTE_USER", "mapped", []),
            ("keycloak", "MELLON_NAME_ID", "saml2", [KEYCLOAK_ENTITY_ID])):
        idp_body = {"enabled": True, "domain_id": "default"}
        if remote_ids:
            idp_body["remote_ids"] = remote_ids
        resp = admin.call("PUT", "/OS-FEDERATION/identity_providers/" + idp,
                          201, 409, json={"identity_provider": idp_body})
        if resp.status_code == 409:
            idp_body.pop("domain_id")
            admin.call("PATCH", "/OS-FEDERATION/identity_providers/" + idp,
                       200, json={"identity_provider": idp_body})
        rules = [{"local": [{"user": {"name": "{0}"},
                             "group": {"id": group_id}}],
                  "remote": [{"type": remote}]}]
        admin.put("/OS-FEDERATION/mappings/%s-mapping" % idp, "mapping",
                  {"rules": rules})
        admin.put("/OS-FEDERATION/identity_providers/%s/protocols/%s" % (
            idp, protocol), "protocol", {"mapping_id": "%s-mapping" % idp})
    log("identity providers, mappings and protocols are in place")


def verify_token(admin, token, user_name, method):
    """Check the user of an unscoped token and scope it to the project."""
    data = admin.call("GET", "/auth/tokens", 200,
                      headers={"X-Subject-Token": token}).json()
    user = data["token"]["user"]["name"]
    methods = data["token"]["methods"]
    log("token of %r, methods %s" % (user, methods))
    if user != user_name or method not in methods:
        raise SystemExit("expected user %r and method %r" % (user_name, method))

    body = {"auth": {"identity": {"methods": ["token"],
                                  "token": {"id": token}},
                     "scope": {"project": {"name": PROJECT,
                                           "domain": {"id": "default"}}}}}
    resp = check(requests.post(KEYSTONE + "/auth/tokens", json=body,
                               verify=CA), 201)
    roles = [r["name"] for r in resp.json()["token"]["roles"]]
    log("scoped to %s with roles %s" % (PROJECT, roles))
    if ROLE not in roles:
        raise SystemExit("role %r missing" % ROLE)


def test_kerberos(admin):
    log("== Kerberos (mod_auth_gssapi)")
    tmp = tempfile.mkdtemp()
    krb5_conf = os.path.join(tmp, "krb5.conf")
    with open(krb5_conf, "w") as f:
        f.write("[libdefaults]\n"
                "    default_realm = %s\n"
                "    dns_canonicalize_hostname = false\n"
                "    rdns = false\n"
                "    udp_preference_limit = 1\n"
                "[realms]\n"
                "    %s = {\n"
                "        kdc = %s\n"
                "    }\n" % (REALM, REALM, KDC))
    env = dict(os.environ, KRB5_CONFIG=krb5_conf,
               KRB5CCNAME="FILE:" + os.path.join(tmp, "ccache"))

    # Without a ticket Apache answers itself and keystone is not called.
    resp = requests.post(KRB_AUTH, verify=CA)
    check(resp, 401)
    if "Negotiate" not in resp.headers.get("WWW-Authenticate", ""):
        raise SystemExit("no Negotiate challenge: %s" % resp.headers)

    subprocess.run(["kinit", "alice@" + REALM], input=ALICE_PASSWORD + "\n",
                   text=True, env=env, check=True)
    out = subprocess.run(
        ["curl", "-sS", "--fail-with-body", "--negotiate", "-u", ":",
         "--cacert", CA, "-X", "POST", "-D", "-", "-o", "/dev/null",
         KRB_AUTH],
        env=env, check=True, capture_output=True, text=True).stdout
    token = None
    for line in out.splitlines():
        if line.lower().startswith("x-subject-token:"):
            token = line.split(":", 1)[1].strip()
    if not token:
        raise SystemExit("no X-Subject-Token in\n" + out)
    verify_token(admin, token, "alice@" + REALM, "mapped")


class FormParser(html.parser.HTMLParser):
    """Collect the forms of a page: action and input fields."""

    def __init__(self):
        super().__init__()
        self.forms = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "form":
            self.forms.append({"action": attrs.get("action"), "fields": {}})
        elif tag == "input" and self.forms and attrs.get("name"):
            self.forms[-1]["fields"][attrs["name"]] = attrs.get("value") or ""


def only_form(text):
    parser = FormParser()
    parser.feed(text)
    if len(parser.forms) != 1:
        raise SystemExit("expected one form, got %d in\n%s" % (
            len(parser.forms), text[:3000]))
    return parser.forms[0]


def test_saml2(admin):
    log("== SAML2 (mod_auth_mellon)")
    session = requests.Session()
    session.verify = CA

    # mellon redirects to the Keycloak login page.
    resp = check(session.get(SAML_AUTH), 200)
    form = only_form(resp.text)
    log("login form at %s" % resp.url.split("?")[0])
    form["fields"].update(username="alice", password=ALICE_PASSWORD)
    resp = check(session.post(form["action"], data=form["fields"]), 200)

    # Keycloak returns the auto-submit form that a browser posts to mellon.
    form = only_form(resp.text)
    if "SAMLResponse" not in form["fields"]:
        raise SystemExit("no SAMLResponse in\n" + resp.text[:3000])
    log("SAML response goes to %s" % form["action"])

    # mellon checks it, sets its session cookie and redirects back to the
    # federated auth URL, which keystone now answers with a token.
    resp = check(session.post(form["action"], data=form["fields"]), 201)
    token = resp.headers.get("X-Subject-Token")
    if not token:
        raise SystemExit("no X-Subject-Token: %s" % resp.headers)
    verify_token(admin, token, "alice", "saml2")


def main():
    admin = Admin()
    setup(admin)
    test_kerberos(admin)
    test_saml2(admin)
    log("PASSED")


if __name__ == "__main__":
    sys.exit(main())
