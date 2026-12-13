#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyjwt>=2.8", "cryptography>=42", "requests>=2.31"]
# ///
"""Fill in a macOS app's App Store Connect listing through the ASC REST API.

Reads the bundle id from Resources/Info.plist (or ASC_BUNDLE_ID) and the listing text from
Marketing/listing.json (see the app-store-submit skill for the schema).

    Tools/asc.py status                 show app, version, builds, what's filled in
    Tools/asc.py metadata               description, keywords, URLs, category, age rating
    Tools/asc.py screenshots [files…]   replace the desktop screenshot set (default: Marketing/screenshot-*.png)
    Tools/asc.py build [1.0] [7]        attach a processed build to the version (latest if omitted)
    Tools/asc.py price                  set the app to free in all territories
    Tools/asc.py review-info            copy contact info into App Review details
    Tools/asc.py submit                 create the review submission and submit it
    Tools/asc.py profiles               enable iCloud on the App ID and fetch fresh provisioning profiles into Resources/
    Tools/asc.py all                    metadata + screenshots + build + price + review-info (no submit)

Add --ios to any command to work on the iPhone/iPad version of the same app record instead of the macOS one:
text from Marketing/listing-ios.json (only the keys that differ from listing.json), review notes from
Marketing/review-notes-ios.md, screenshots from Marketing/ios/iphone-*.png (6.9") and Marketing/ios/ipad-*.png (13").
`Tools/asc.py --ios add-version 1.4` adds the iOS platform (or a new iOS version) to the app.

Auth: ASC_KEY_ID / ASC_ISSUER_ID env vars, key at ~/.appstoreconnect/private_keys/AuthKey_<id>.p8
"""
import hashlib
import json
import os
import sys
import time
from pathlib import Path

import jwt
import requests

API = "https://api.appstoreconnect.apple.com/v1"
ROOT = Path.cwd()


def _bundle_id():
    if os.environ.get("ASC_BUNDLE_ID"):
        return os.environ["ASC_BUNDLE_ID"]
    import plistlib
    for p in (ROOT / "Resources/Info.plist", ROOT / "Info.plist"):
        if p.exists():
            return plistlib.loads(p.read_bytes())["CFBundleIdentifier"]
    die("set ASC_BUNDLE_ID or run from a project with Resources/Info.plist")


IOS = "--ios" in sys.argv
if IOS:
    sys.argv.remove("--ios")
PLATFORM = "IOS" if IOS else "MAC_OS"
# Territories the app is withdrawn from (see cmd_price).
NOT_SOLD_IN = {"CHN"}


def _listing():
    p = ROOT / "Marketing/listing.json"
    if not p.exists():
        die("Marketing/listing.json not found (keys: description, promotionalText, keywords, supportUrl, "
            "marketingUrl, subtitle, privacyPolicyUrl, primaryCategory, secondaryCategory, copyright, reviewNotes)")
    listing = json.loads(p.read_text())
    if IOS and (ROOT / "Marketing/listing-ios.json").exists():
        listing.update(json.loads((ROOT / "Marketing/listing-ios.json").read_text()))
    return listing


BUNDLE_ID = _bundle_id()
L = _listing()
LISTING = {k: L.get(k) for k in ("description", "promotionalText", "keywords", "supportUrl", "marketingUrl", "whatsNew")}
SUBTITLE = L.get("subtitle", "")
PRIVACY_URL = L.get("privacyPolicyUrl", "")
PRIMARY_CATEGORY = L.get("primaryCategory", "UTILITIES")
SECONDARY_CATEGORY = L.get("secondaryCategory")
COPYRIGHT = L.get("copyright", "")
REVIEW_NOTES = L.get("reviewNotes", "")


# ----------------------------------------------------------------------------- client
class ASC:
    def __init__(self):
        key_id = os.environ.get("ASC_KEY_ID") or die("set ASC_KEY_ID")
        issuer = os.environ.get("ASC_ISSUER_ID") or die("set ASC_ISSUER_ID")
        key_path = Path.home() / ".appstoreconnect/private_keys" / f"AuthKey_{key_id}.p8"
        self.key_id, self.issuer, self.key = key_id, issuer, key_path.read_text()
        self.session = requests.Session()
        self._token_exp = 0

    def _token(self):
        if time.time() > self._token_exp - 60:
            self._token_exp = int(time.time()) + 15 * 60
            self._jwt = jwt.encode(
                {"iss": self.issuer, "iat": int(time.time()), "exp": self._token_exp, "aud": "appstoreconnect-v1"},
                self.key, algorithm="ES256", headers={"kid": self.key_id},
            )
        return self._jwt

    def call(self, method, path, **kw):
        url = path if path.startswith("http") else API + path
        headers = {"Authorization": f"Bearer {self._token()}"}
        if "json" in kw:
            headers["Content-Type"] = "application/json"
        r = self.session.request(method, url, headers=headers, **kw)
        if r.status_code >= 400:
            try:
                errs = r.json().get("errors", [])
                msg = "; ".join(f"{e.get('title')}: {e.get('detail')}" for e in errs)
                # The reasons a version can't be submitted come as associated errors, one per missing item.
                for e in errs:
                    for where, items in ((e.get("meta") or {}).get("associatedErrors") or {}).items():
                        for item in items:
                            msg += f"\n  - {where}: {item.get('detail') or item.get('title')}"
            except ValueError:
                msg = r.text
            raise RuntimeError(f"{method} {path} → {r.status_code}: {msg}")
        return r.json() if r.content else {}

    def get(self, path, **params):
        return self.call("GET", path, params=params)

    def all(self, path, **params):
        params.setdefault("limit", 200)
        data = []
        page = self.get(path, **params)
        while True:
            data += page["data"]
            nxt = page.get("links", {}).get("next")
            if not nxt:
                return data
            page = self.call("GET", nxt)

    def post(self, path, type_, attributes=None, relationships=None):
        body = {"data": {"type": type_}}
        if attributes:
            body["data"]["attributes"] = attributes
        if relationships:
            body["data"]["relationships"] = {
                k: {"data": v} for k, v in relationships.items()
            }
        return self.call("POST", path, json=body)["data"]

    def patch(self, path, type_, id_, attributes=None, relationships=None):
        body = {"data": {"type": type_, "id": id_}}
        if attributes:
            body["data"]["attributes"] = attributes
        if relationships:
            body["data"]["relationships"] = {k: {"data": v} for k, v in relationships.items()}
        return self.call("PATCH", path, json=body).get("data")


def die(msg):
    print("error:", msg, file=sys.stderr)
    sys.exit(1)


def ref(type_, id_):
    return {"type": type_, "id": id_}


# ----------------------------------------------------------------------------- lookups
def find_app(asc):
    apps = asc.get("/apps", **{"filter[bundleId]": BUNDLE_ID})["data"]
    if not apps:
        die(f"no app with bundle id {BUNDLE_ID} in App Store Connect")
    return apps[0]


def editable_version(asc, app_id, required=True):
    """The version for the platform being worked on that can still be edited (Prepare for Submission / Rejected / …)."""
    versions = asc.get(f"/apps/{app_id}/appStoreVersions", **{"filter[platform]": PLATFORM})["data"]
    editable = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED",
                "WAITING_FOR_REVIEW", "INVALID_BINARY"}
    for v in versions:
        if v["attributes"]["appStoreState"] in editable:
            return v
    if not required:
        return None
    die(f"no editable {PLATFORM} version; create one in App Store Connect first (a released version is read-only — "
        "add a new version in App Store Connect to edit metadata or submit an update)")


def en_localization(asc, version_id):
    locs = asc.get(f"/appStoreVersions/{version_id}/appStoreVersionLocalizations")["data"]
    for loc in locs:
        if loc["attributes"]["locale"] == "en-US":
            return loc
    return asc.post("/appStoreVersionLocalizations", "appStoreVersionLocalizations",
                    {"locale": "en-US"}, {"appStoreVersion": ref("appStoreVersions", version_id)})


# ----------------------------------------------------------------------------- commands
def cmd_status(asc):
    app = find_app(asc)
    print(f"App: {app['attributes']['name']}  ({app['id']})")
    for v in asc.get(f"/apps/{app['id']}/appStoreVersions")["data"]:
        a = v["attributes"]
        print(f"  version {a['versionString']} [{a['platform']}] {a['appStoreState']}")
    print("Builds:")
    for platform in ("MAC_OS", "IOS"):
        for b in asc.get("/builds", **{"filter[app]": app["id"], "filter[preReleaseVersion.platform]": platform,
                                       "sort": "-uploadedDate", "limit": 5})["data"]:
            a = b["attributes"]
            print(f"  {a['version']} [{platform}]  {a['processingState']}  uploaded {a['uploadedDate']}")
    v = editable_version(asc, app["id"], required=False)
    if v is None:
        print(f"No editable {PLATFORM} version (the released version is read-only; add a new version to ship an update).")
        return
    loc = en_localization(asc, v["id"])
    filled = [k for k in ("description", "keywords", "supportUrl", "promotionalText") if loc["attributes"].get(k)]
    print(f"Editable version {v['attributes']['versionString']}: filled {filled or 'nothing'}")
    sets = asc.get(f"/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]
    for s in sets:
        shots = asc.get(f"/appScreenshotSets/{s['id']}/appScreenshots")["data"]
        print(f"  screenshots {s['attributes']['screenshotDisplayType']}: {len(shots)}")
    build = asc.get(f"/appStoreVersions/{v['id']}/build")["data"]
    print(f"  build attached: {build['attributes']['version'] if build else 'none'}")


def cmd_metadata(asc):
    app = find_app(asc)
    v = editable_version(asc, app["id"])
    loc = en_localization(asc, v["id"])
    attrs = {k: val for k, val in LISTING.items() if val is not None}
    asc.patch(f"/appStoreVersionLocalizations/{loc['id']}", "appStoreVersionLocalizations", loc["id"], attrs)
    asc.patch(f"/appStoreVersions/{v['id']}", "appStoreVersions", v["id"], {"copyright": COPYRIGHT})
    print("✓ description, keywords, URLs, copyright")
    asc.patch(f"/apps/{app['id']}", "apps", app["id"], {"contentRightsDeclaration": "DOES_NOT_USE_THIRD_PARTY_CONTENT"})
    print("✓ content rights: no third-party content")

    # App-level info: subtitle + categories live on the appInfo, not the version.
    infos = asc.get(f"/apps/{app['id']}/appInfos")["data"]
    info = next((i for i in infos if i["attributes"]["appStoreState"] in
                 ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED")), infos[0])
    for il in asc.get(f"/appInfos/{info['id']}/appInfoLocalizations")["data"]:
        if il["attributes"]["locale"] == "en-US":
            asc.patch(f"/appInfoLocalizations/{il['id']}", "appInfoLocalizations", il["id"],
                      {"subtitle": SUBTITLE, "privacyPolicyUrl": PRIVACY_URL})
    cats = {"primaryCategory": ref("appCategories", PRIMARY_CATEGORY)}
    if SECONDARY_CATEGORY:
        cats["secondaryCategory"] = ref("appCategories", SECONDARY_CATEGORY)
    asc.patch(f"/appInfos/{info['id']}", "appInfos", info["id"], relationships=cats)
    print("✓ subtitle, categories")

    # Age rating: nothing objectionable → 4+.
    decl = asc.get(f"/appInfos/{info['id']}/ageRatingDeclaration")["data"]
    levels = ["alcoholTobaccoOrDrugUseOrReferences", "contests", "gamblingSimulated", "horrorOrFearThemes",
              "matureOrSuggestiveThemes", "medicalOrTreatmentInformation", "profanityOrCrudeHumor",
              "sexualContentGraphicAndNudity", "sexualContentOrNudity", "violenceCartoonOrFantasy",
              "violenceRealistic", "violenceRealisticProlongedGraphicOrSadistic", "gunsOrOtherWeapons"]
    flags = ["gambling", "unrestrictedWebAccess", "lootBox", "messagingAndChat", "userGeneratedContent",
             "advertising", "parentalControls", "ageAssurance", "healthOrWellnessTopics", "socialMedia"]
    attrs = {**{k: "NONE" for k in levels}, **{k: False for k in flags}}
    asc.patch(f"/ageRatingDeclarations/{decl['id']}", "ageRatingDeclarations", decl["id"], attrs)
    print("✓ age rating (4+)")

    print("! App Privacy has no public API: App Store Connect → App Privacy → Get Started → "
          "\"No, we do not collect data\" → Publish")


def cmd_screenshots(asc, files):
    """Replaces the screenshot sets. macOS: one desktop set. iOS: the 6.9" iPhone set and the 13" iPad set,
    told apart by file name (iphone-*, ipad-*)."""
    files = [Path(f) for f in files]
    if IOS:
        files = files or sorted(ROOT.glob("Marketing/ios/*.png"))
        groups = {"APP_IPHONE_67": [f for f in files if f.name.startswith("iphone")],
                  "APP_IPAD_PRO_3GEN_129": [f for f in files if f.name.startswith("ipad")]}
    else:
        groups = {"APP_DESKTOP": files or sorted(ROOT.glob("Marketing/screenshot-*.png"))}
    app = find_app(asc)
    v = editable_version(asc, app["id"])
    loc = en_localization(asc, v["id"])
    sets = asc.get(f"/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]
    for display, group in groups.items():
        if not group:
            print(f"! no files for {display}")
            continue
        _upload_screenshots(asc, loc, sets, display, group)


def _upload_screenshots(asc, loc, sets, display, files):
    sset = next((s for s in sets if s["attributes"]["screenshotDisplayType"] == display), None)
    if sset:
        for old in asc.get(f"/appScreenshotSets/{sset['id']}/appScreenshots")["data"]:
            asc.call("DELETE", f"/appScreenshots/{old['id']}")
    else:
        sset = asc.post("/appScreenshotSets", "appScreenshotSets", {"screenshotDisplayType": display},
                        {"appStoreVersionLocalization": ref("appStoreVersionLocalizations", loc["id"])})
    for f in files:
        data = f.read_bytes()
        shot = asc.post("/appScreenshots", "appScreenshots", {"fileName": f.name, "fileSize": len(data)},
                        {"appScreenshotSet": ref("appScreenshotSets", sset["id"])})
        for op in shot["attributes"]["uploadOperations"]:
            chunk = data[op["offset"]: op["offset"] + op["length"]]
            headers = {h["name"]: h["value"] for h in op["requestHeaders"]}
            r = requests.request(op["method"], op["url"], headers=headers, data=chunk)
            r.raise_for_status()
        asc.patch(f"/appScreenshots/{shot['id']}", "appScreenshots", shot["id"],
                  {"uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()})
        print(f"✓ uploaded {f.name}")
    # Wait for Apple to accept them.
    for _ in range(30):
        states = [s["attributes"]["assetDeliveryState"]["state"]
                  for s in asc.get(f"/appScreenshotSets/{sset['id']}/appScreenshots")["data"]]
        if all(s == "COMPLETE" for s in states):
            print(f"✓ {display} screenshots processed")
            return
        if any(s == "FAILED" for s in states):
            die(f"screenshot processing failed: {states}")
        time.sleep(4)
    print("screenshots still processing; check later with `status`")


def cmd_add_version(asc, version):
    """Adds a version for the platform being worked on; the first iOS one adds the iOS platform to the app."""
    app = find_app(asc)
    if editable_version(asc, app["id"], required=False):
        die(f"there is already an editable {PLATFORM} version")
    asc.post("/appStoreVersions", "appStoreVersions", {"platform": PLATFORM, "versionString": version},
             {"app": ref("apps", app["id"])})
    print(f"✓ added {PLATFORM} version {version}")


def cmd_build(asc, version=None, build_number=None):
    app = find_app(asc)
    v = editable_version(asc, app["id"])
    params = {"filter[app]": app["id"], "sort": "-uploadedDate", "filter[processingState]": "VALID",
              "filter[preReleaseVersion.platform]": PLATFORM}
    if version:
        params["filter[preReleaseVersion.version]"] = version
    builds = asc.get("/builds", **params)["data"]
    if build_number:
        builds = [b for b in builds if b["attributes"]["version"] == str(build_number)]
    if not builds:
        pending = asc.get("/builds", **{"filter[app]": app["id"], "filter[preReleaseVersion.platform]": PLATFORM,
                                        "sort": "-uploadedDate", "limit": 3})["data"]
        states = [f"{b['attributes']['version']}:{b['attributes']['processingState']}" for b in pending]
        die(f"no processed build yet (recent: {states}). Try again in a few minutes.")
    build = builds[0]
    # The store version takes the name of the build it ships (an unreleased 1.0 becomes 1.2).
    marketing = asc.get(f"/builds/{build['id']}/preReleaseVersion")["data"]["attributes"]["version"]
    attributes = {"versionString": marketing} if marketing != v["attributes"]["versionString"] else None
    asc.patch(f"/appStoreVersions/{v['id']}", "appStoreVersions", v["id"], attributes=attributes,
              relationships={"build": ref("builds", build["id"])})
    print(f"✓ attached build {build['attributes']['version']} to {marketing}")


def cmd_price(asc):
    app = find_app(asc)
    points = asc.get(f"/apps/{app['id']}/appPricePoints", **{"filter[territory]": "USA", "limit": 5})["data"]
    free = next((p for p in points if float(p["attributes"]["customerPrice"]) == 0), None)
    if not free:
        die("could not find the free price point")
    body = {
        "data": {"type": "appPriceSchedules",
                 "relationships": {"app": {"data": ref("apps", app["id"])},
                                   "baseTerritory": {"data": ref("territories", "USA")},
                                   "manualPrices": {"data": [ref("appPrices", "${price-free}")]}}},
        "included": [{"type": "appPrices", "id": "${price-free}",
                      "attributes": {"startDate": None},
                      "relationships": {"appPricePoint": {"data": ref("appPricePoints", free["id"])}}}],
    }
    try:
        asc.call("POST", "/appPriceSchedules", json=body)
        print("✓ price: free")
    except RuntimeError as e:
        if "already" not in str(e).lower():
            raise
        print("✓ price already set")
    # Availability: every territory.
    territories = [ref("territories", t["id"]) for t in asc.all("/territories")]
    body = {"data": {"type": "appAvailabilities",
                     "attributes": {"availableInNewTerritories": True},
                     "relationships": {"app": {"data": ref("apps", app["id"])},
                                       "territoryAvailabilities": {"data": [ref("territoryAvailabilities", "${" + t["id"] + "}") for t in territories]}}},
            "included": [{"type": "territoryAvailabilities", "id": "${" + t["id"] + "}",
                          "attributes": {"available": True},
                          "relationships": {"territory": {"data": t}}} for t in territories]}
    try:
        asc.call("POST", "https://api.appstoreconnect.apple.com/v2/appAvailabilities", json=body)
        print(f"✓ available in {len(territories)} territories")
    except RuntimeError as error:
        # Availability belongs to the app, not the platform: set once, it covers every platform added later.
        if "already exists" not in str(error):
            raise
        print("✓ availability already set for the app")
    # China mainland asks for AI-content and security declarations that only the website can file.
    rows = asc.all(f"https://api.appstoreconnect.apple.com/v2/appAvailabilities/{app['id']}/territoryAvailabilities", include="territory")
    for row in rows:
        territory = row["relationships"]["territory"]["data"]["id"]
        if territory in NOT_SOLD_IN and row["attributes"]["available"]:
            asc.call("PATCH", f"/territoryAvailabilities/{row['id']}",
                     json={"data": {"type": "territoryAvailabilities", "id": row["id"], "attributes": {"available": False}}})
            print(f"✓ no longer available in {territory}")


def cmd_review_info(asc):
    app = find_app(asc)
    v = editable_version(asc, app["id"])
    # Reuse the contact details from another of the account's apps when possible.
    contact = None
    for other in asc.get("/apps")["data"]:
        if other["id"] == app["id"]:
            continue
        for ov in asc.get(f"/apps/{other['id']}/appStoreVersions", limit=5)["data"]:
            try:
                d = asc.get(f"/appStoreVersions/{ov['id']}/appStoreReviewDetail")["data"]
            except RuntimeError:
                continue
            if d and d["attributes"].get("contactEmail"):
                contact = {k: d["attributes"][k] for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")}
                break
        if contact:
            break
    if not contact:
        c = {k: os.environ.get(v) for k, v in (("contactFirstName", "REVIEW_FIRST_NAME"), ("contactLastName", "REVIEW_LAST_NAME"),
                                              ("contactPhone", "REVIEW_PHONE"), ("contactEmail", "REVIEW_EMAIL"))}
        if all(c.values()):
            contact = c
        else:
            die("no existing App Review contact found on another app; set REVIEW_FIRST_NAME/REVIEW_LAST_NAME/REVIEW_PHONE/REVIEW_EMAIL")
    notes = REVIEW_NOTES
    notes_file = ROOT / ("Marketing/review-notes-ios.md" if IOS else "Marketing/review-notes.md")
    if notes_file.exists():
        notes = notes_file.read_text()
    attrs = {**contact, "demoAccountRequired": False, "notes": notes[:4000]}
    existing = asc.get(f"/appStoreVersions/{v['id']}/appStoreReviewDetail")["data"]
    if existing:
        asc.patch(f"/appStoreReviewDetails/{existing['id']}", "appStoreReviewDetails", existing["id"], attrs)
    else:
        asc.post("/appStoreReviewDetails", "appStoreReviewDetails", attrs, {"appStoreVersion": ref("appStoreVersions", v["id"])})
    print(f"✓ review contact: {contact['contactFirstName']} {contact['contactLastName']} <{contact['contactEmail']}>")


def cmd_submit(asc):
    app = find_app(asc)
    v = editable_version(asc, app["id"])
    open_subs = asc.get("/reviewSubmissions", **{"filter[app]": app["id"], "filter[state]": "READY_FOR_REVIEW,UNRESOLVED_ISSUES",
                                                   "filter[platform]": PLATFORM})["data"]
    sub = open_subs[0] if open_subs else asc.post("/reviewSubmissions", "reviewSubmissions", {"platform": PLATFORM}, {"app": ref("apps", app["id"])})
    asc.post("/reviewSubmissionItems", "reviewSubmissionItems", relationships={
        "reviewSubmission": ref("reviewSubmissions", sub["id"]),
        "appStoreVersion": ref("appStoreVersions", v["id"]),
    })
    asc.patch(f"/reviewSubmissions/{sub['id']}", "reviewSubmissions", sub["id"], {"submitted": True})
    print(f"✓ submitted {v['attributes']['versionString']} for review")


def cmd_profiles(asc):
    """Turn on iCloud for the App ID and (re)create the three provisioning profiles in Resources/."""
    import base64, plistlib, subprocess
    name = BUNDLE_ID.split(".")[-1]
    bundle = next((b for b in asc.all("/bundleIds", **{"filter[identifier]": BUNDLE_ID})
                   if b["attributes"]["identifier"] == BUNDLE_ID), None) or die(f"bundle id {BUNDLE_ID} is not registered")
    caps = [c["attributes"]["capabilityType"] for c in asc.get(f"/bundleIds/{bundle['id']}/bundleIdCapabilities")["data"]]
    if "ICLOUD" not in caps:
        asc.post("/bundleIdCapabilities", "bundleIdCapabilities",
                 {"capabilityType": "ICLOUD", "settings": [{"key": "ICLOUD_VERSION", "options": [{"key": "XCODE_6"}]}]},
                 {"bundleId": ref("bundleIds", bundle["id"])})
        print("✓ iCloud capability enabled on the App ID")
    certs = asc.all("/certificates")
    udid = next((line.split(":")[1].strip() for line in subprocess.run(
        ["system_profiler", "SPHardwareDataType"], capture_output=True, text=True).stdout.splitlines()
        if "Provisioning UDID" in line), None)
    devices = [d for d in asc.all("/devices") if d["attributes"]["platform"] == "MAC_OS" and d["attributes"]["status"] == "ENABLED"]
    if udid and not any(d["attributes"]["udid"] == udid for d in devices):
        devices.append(asc.post("/devices", "devices", {"name": "This Mac", "platform": "MAC_OS", "udid": udid}))
        print("✓ registered this Mac as a development device")
    wanted = [
        ("Mac App Store", "MAC_APP_STORE", ("DISTRIBUTION", "MAC_APP_DISTRIBUTION"), f"Resources/{name}.provisionprofile", False),
        ("Developer ID", "MAC_APP_DIRECT", ("DEVELOPER_ID_APPLICATION", "DEVELOPER_ID_APPLICATION_G2"), f"Resources/{name}-devid.provisionprofile", False),
        ("Development", "MAC_APP_DEVELOPMENT", ("DEVELOPMENT", "MAC_APP_DEVELOPMENT"), f"Resources/{name}-dev.provisionprofile", True),
    ]
    existing = asc.all("/profiles")
    for label, kind, cert_types, path, with_devices in wanted:
        title = f"{name} {label}"
        for old in existing:
            if old["attributes"]["name"] == title:
                asc.call("DELETE", f"/profiles/{old['id']}")
        rel = {"bundleId": ref("bundleIds", bundle["id"]),
               "certificates": [ref("certificates", c["id"]) for c in certs if c["attributes"]["certificateType"] in cert_types]}
        if not rel["certificates"]:
            print(f"! {label}: no certificate of type {'/'.join(cert_types)}; skipped")
            continue
        if with_devices:
            rel["devices"] = [ref("devices", d["id"]) for d in devices]
        made = asc.post("/profiles", "profiles", {"name": title, "profileType": kind}, rel)
        content = base64.b64decode(made["attributes"]["profileContent"])
        Path(path).write_bytes(content)
        decoded = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True).stdout
        granted = plistlib.loads(decoded)["Entitlements"].get("com.apple.developer.icloud-container-identifiers", [])
        print(f"✓ {path}  iCloud containers: {', '.join(granted) if granted else 'none (create the container and assign it to the App ID)'}")


def main():
    args = sys.argv[1:] or ["status"]
    asc = ASC()
    cmd, rest = args[0], args[1:]
    if cmd == "status":
        cmd_status(asc)
    elif cmd == "metadata":
        cmd_metadata(asc)
    elif cmd == "screenshots":
        cmd_screenshots(asc, rest)
    elif cmd == "build":
        cmd_build(asc, *rest)
    elif cmd == "price":
        cmd_price(asc)
    elif cmd == "review-info":
        cmd_review_info(asc)
    elif cmd == "submit":
        cmd_submit(asc)
    elif cmd == "add-version":
        cmd_add_version(asc, *rest)
    elif cmd == "profiles":
        cmd_profiles(asc)
    elif cmd == "all":
        cmd_metadata(asc)
        cmd_screenshots(asc, [])
        cmd_price(asc)
        cmd_review_info(asc)
        cmd_build(asc)
    else:
        die(__doc__)


if __name__ == "__main__":
    main()
