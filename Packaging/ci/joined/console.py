#!/usr/bin/env python3
"""Use the control plane's console in a browser, as its Owner, for joined-proof.sh.

    console.py token    make a token that enrols Linux devices, and print it
    console.py devices  print what the console and its API say about every device
    console.py ubuntu   also check the Ubuntu security updates in Inventory
"""

import base64
import contextlib
import datetime
import json
import secrets
import sys
import time
import urllib.error
import urllib.request

ORIGIN = "https://mdm.example.test"
REQUEST = """return (async (method, path, body, extra) => {
    const csrf = document.cookie.split('; ').find((entry) => entry.startsWith('__Host-brewmdm-csrf='))
    const headers = {'X-CSRF-Token': csrf.slice(csrf.indexOf('=') + 1), ...extra}
    if (body !== null) headers['Content-Type'] = 'application/json'
    const answer = await fetch(path, {method, headers, body: body === null ? undefined : JSON.stringify(body)})
    return [answer.status, await answer.text()]
})(...arguments)"""
# The table of packages with the time of the observation, when the page has them.
SOFTWARE = """const table = [...document.querySelectorAll('table')].find(
    (entry) => entry.caption?.textContent.includes('Homebrew inventory'))
const observed = [...document.querySelectorAll('p')].find((entry) => entry.textContent.startsWith('Observed '))
if (table === undefined || observed === undefined) return null
const packages = [...table.querySelectorAll('tbody strong')].map((entry) => entry.textContent.trim()).sort()
return {packages, observed: observed.querySelector('time').dateTime}"""
# Every fact on the page, when it has the last one.
FACTS = """const facts = Object.fromEntries([...document.querySelectorAll('dt')].map(
    (term) => [term.textContent.trim(), term.parentElement.querySelector('dd')?.textContent.trim()]))
return 'Kernel' in facts && 'Apple security posture' in facts ? facts : null"""
UPDATES = """const section = document.querySelector('section[aria-label="Ubuntu security updates"]')
const observed = section?.querySelector('time[datetime]')
if (!observed?.checkVisibility()) return null
const rows = [...section.querySelectorAll('tbody tr')].filter(row => row.checkVisibility())
return {observed: observed.dateTime, rows: rows.map(row => [...row.cells].map(cell => cell.innerText.trim()))}"""
FACT_NAMES = (
    "Platform",
    "Homebrew prefix",
    "Distribution",
    "Distribution version",
    "Kernel",
    "Architecture",
    "AppArmor",
    "Serial number",
    "Apple security posture",
)
SIGNED_IN = "return document.cookie.includes('__Host-brewmdm-csrf=')"


class Browser:
    """The few WebDriver calls that this needs. The browser is in this container."""

    session = ""

    def __init__(self):
        options = {"args": ["--headless=new", "--window-size=1600,1200"]}
        asked = {"browserName": "chrome", "acceptInsecureCerts": True, "goog:chromeOptions": options}
        answer = self.call("POST", "", {"capabilities": {"alwaysMatch": asked}})
        self.session = "/" + answer["sessionId"]

    def call(self, method, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(f"http://127.0.0.1:4444/session{self.session}{path}", data, method=method)
        with urllib.request.urlopen(request, timeout=300) as answer:
            return json.load(answer)["value"]

    def open(self, path):
        self.call("POST", "/url", {"url": ORIGIN + path})

    def run(self, script, *arguments):
        return self.call("POST", "/execute/sync", {"script": script, "args": arguments})

    def wait(self, script):
        """The first true answer of the script. It shows the page if there is none."""
        for _ in range(240):
            # A script that runs while the browser changes the page fails.
            with contextlib.suppress(urllib.error.HTTPError):
                found = self.run(script)
                if found:
                    return found
            time.sleep(0.5)
        sys.exit("The page did not become ready:\n" + self.run("return location.href + '\\n' + document.body.innerText"))


def api(browser, method, path, body=None, headers=None):
    status, text = browser.run(REQUEST, method, path, body, headers or {})
    if status not in (200, 201):
        sys.exit(f"{method} {path} answered {status}: {text}")
    return json.loads(text)


def token(browser):
    key = base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode()
    group = {"name": "Joined proof", "endpointIds": []}
    made = api(browser, "POST", "/api/v1/device-groups", group, {"Idempotency-Key": key})["result"]["group"]
    expires = datetime.datetime.now(datetime.UTC).replace(microsecond=0) + datetime.timedelta(hours=1)
    asked = {
        "platform": "linux",
        "count": 1,
        "maximumUses": 5,
        "endpointUpdateVariant": "production",
        "placement": None,
        "targetGroupId": made["id"],
        "expiresAt": expires.isoformat().replace("+00:00", "Z"),
    }
    answer = api(browser, "POST", "/api/v1/device-enrollment/preauthorizations", asked)
    print(answer["authorizations"][0]["capability"])


def milliseconds(value):
    """Write a time as the agent and the page do. The API leaves out zeros at the end of a fraction."""
    whole, _, fraction = value.removesuffix("Z").partition(".")
    return f"{whole}.{fraction.ljust(3, '0')}Z"


def ubuntu_updates(browser, device_id):
    report = api(browser, "GET", f"/api/v1/devices/{device_id}/facts")
    facts = report["facts"]
    if report["deviceId"] != device_id or facts["hashRevision"] != "brewmdm.device-facts/v5":
        sys.exit("Missing Linux device facts v5 for the enrolled device")
    assessment = facts["ubuntuSecurityUpdates"]
    if assessment["state"] != "complete":
        sys.exit(f"Expected a complete Ubuntu security assessment, got {assessment['state']}")
    expected = [
        [row["name"], row["architecture"], row["installed"], row["candidate"], row["eligibility"].capitalize()]
        for row in assessment["updates"]
    ]
    shown = browser.wait(UPDATES)
    if shown["observed"] != assessment["observedAt"] or sorted(shown["rows"]) != sorted(expected):
        sys.exit("The Ubuntu security updates in Inventory differ from this device's report")
    print("page Ubuntu observed:", shown["observed"])
    # The host independently checks the release version and security candidate for this fixture.
    for row in shown["rows"]:
        if row[0] == "jq":
            print("page Ubuntu update:", *row)


def devices(browser, *, ubuntu=False):
    found = api(browser, "GET", "/api/v1/devices")["items"]
    print("devices:", len(found))
    for device in found:
        path = f"/api/v1/devices/{device['id']}/inventory/homebrew"
        inventory = api(browser, "GET", path)
        history = api(browser, "GET", f"{path}/history")["items"]
        for name in ("id", "name", "platform"):
            print(f"{name}:", device[name])
        print("packages:", *sorted(item["token"] for item in inventory["items"]))
        print("observed:", milliseconds(inventory["collectedAt"]))
        print("observations:", *(milliseconds(entry["collectedAt"]) for entry in history))
        browser.open(f"/devices/{device['id']}?tab=software")
        software = browser.wait(SOFTWARE)
        print("page packages:", *software["packages"])
        print("page observed:", software["observed"])
        browser.open(f"/devices/{device['id']}?tab=inventory")
        facts = browser.wait(FACTS)
        for label in ("Memory", "Free storage"):
            if not any(character.isdigit() for character in facts.get(label, "")):
                sys.exit(f"No capacity shown for {label}")
        for name in FACT_NAMES:
            print(f"page {name}:", facts.get(name))
        if ubuntu:
            ubuntu_updates(browser, device["id"])


SIGN_IN = """const link = [...document.querySelectorAll('a, button')].find(
    (entry) => entry.textContent.includes('Sign in with organisation account'))
link?.click()
return link !== undefined"""


def signed_in(action):
    browser = Browser()
    try:
        browser.open("/")
        browser.wait(SIGN_IN)
        browser.wait(SIGNED_IN)
        action(browser)
    finally:
        browser.call("DELETE", "")


if __name__ == "__main__":
    signed_in({"token": token, "devices": devices, "ubuntu": lambda browser: devices(browser, ubuntu=True)}[sys.argv[1]])
