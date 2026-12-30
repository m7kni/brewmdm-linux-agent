"""Exercise the real Software tab, confirmation dialogs and operation detail in Chromium."""

import base64
import json
import secrets
import sys

sys.path.insert(0, "/proof")
from console import api, signed_in


def act(browser):
    action = sys.argv[1]
    if action in ("Policy", "Catalogue"):
        # Sign-in can finish while the dashboard is still loading. Start the
        # write from the loaded Admission page, with a known baseline.
        browser.open("/software/admission")
        browser.wait("""return [...document.querySelectorAll('h2')].some(
            heading => heading.textContent.trim() === 'Policy revisions')""")
        if api(browser, "GET", "/api/v1/policy")["policy"]["revision"] != 0:
            sys.exit("Expected an empty policy history before activation")
        section = {"admission": "open", "allowed": [], "required": [], "prohibited": []}
        formulae = section
        if action == "Catalogue":
            formulae = dict(section, admission="allowlist", allowed=["homebrew/core/tree"])
        key = base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode()
        result = api(browser, "POST", "/api/v1/policy/activate",
                     {"expectedRevision": 0, "formulae": formulae, "casks": section}, {"Idempotency-Key": key})
        if result["status"] != "activated" or result["receipt"]["revision"] != 1:
            sys.exit("Expected the first policy activation")
        current = api(browser, "GET", "/api/v1/policy")["policy"]
        if current["revision"] != 1 or current["id"] != result["receipt"]["policyId"]:
            sys.exit("The current policy does not match the activation receipt")
        return

    if action == "Reporting":
        devices = api(browser, "GET", "/api/v1/devices")["items"]
        reporter, = [row for row in devices if row["name"] == "Catalogue host"]
        detail = api(browser, "GET", f"/api/v1/devices/{reporter['id']}")
        if detail["linuxFormulaExecutor"] is not False or api(browser, "GET", "/api/v1/operations")["items"]:
            sys.exit("Reporting must not enable formula operations")
        return

    summary, = api(browser, "GET", "/api/v1/devices")["items"]
    device = api(browser, "GET", f"/api/v1/devices/{summary['id']}")
    if device["platform"] != "linux" or not device["linuxFormulaExecutor"]:
        sys.exit("Missing Linux formula reader")
    if action in ("Upgrade", "Remove", "Removed"):
        items = api(browser, "GET", f"/api/v1/devices/{device['id']}/inventory/homebrew")["items"]
        versions = [v for item in items if item["token"] == "tree" for v in item["installedVersions"]]
        if ((action == "Upgrade" and versions != ["2.2.1"])
                or (action == "Remove" and (len(set(versions)) != 2 or "2.2.1" not in versions))
                or (action == "Removed" and versions)):
            sys.exit("The console inventory does not match the expected kegs")
    if action in ("Cancelled", "Installed", "Running", "Upgraded", "Removed"):
        print(json.dumps(api(browser, "GET", "/api/v1/operations")["items"]))
        return

    browser.open(f"/devices/{device['id']}?tab=software")
    if action in ("Cancel", "Install"):
        browser.wait("""const input = document.querySelector('#linux-install-formula')
if (!input) return false
Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, 'homebrew/core/tree')
input.dispatchEvent(new Event('input', {bubbles: true}))
return true""")

    def confirm(label):
        for scope in ("", "[role=dialog] "):
            browser.wait(f"""const button = [...document.querySelectorAll('{scope}button')].find(
    el => el.textContent.trim() === '{label}' && !el.disabled)
if (!button) return false
button.click()
return true""")

    confirm(("Install" if action == "Cancel" else action) + " tree")
    browser.wait("return location.pathname.includes('/operations/')")
    if action == "Cancel":
        confirm("Cancel operation")
        browser.wait("return !document.querySelector('[role=dialog]')")


signed_in(act)
