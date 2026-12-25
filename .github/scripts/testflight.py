"""Request a clean Xcode Cloud archive and optionally deliver its IPA to TestFlight."""
import json
import os
import re
import runpy
import shutil
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

APP_ID = "6839698189"
VERIFY = runpy.run_path("ci_scripts/verify-archive.py")


def require(ok, message):
    if not ok:
        raise SystemExit(message)


class Connect:
    def __init__(self, key_path):
        self.auth = ["--api-key", os.environ["ASC_KEY_ID"], "--api-issuer", os.environ["ASC_ISSUER_ID"],
                     "--p8-file-path", str(key_path)]
        self.renew = 0

    def api(self, path, body=None):
        if time.monotonic() >= self.renew:
            result = subprocess.run(["xcrun", "altool", "--generate-jwt", *self.auth],
                                    capture_output=True, timeout=60)
            match = re.search(rb"(?m)^([\w-]+\.[\w-]+\.[\w-]+)\s*$", result.stdout + result.stderr)
            require(result.returncode == 0 and match, "altool could not sign an App Store Connect token")
            self.token = match[1].decode()
            self.renew = time.monotonic() + 210
        request = urllib.request.Request(
            "https://api.appstoreconnect.apple.com/v1/" + path,
            data=json.dumps(body).encode() if body else None,
            headers={"Authorization": "Bearer " + self.token, "Content-Type": "application/json"})
        for attempt in range(3):
            try:
                with urllib.request.urlopen(request, timeout=60) as response:
                    return json.load(response)
            except urllib.error.HTTPError as exc:
                if body or exc.code not in (429, 500, 502, 503, 504) or attempt == 2:
                    raise SystemExit(f"App Store Connect {path.split('/')[0]} returned HTTP {exc.code}")
            except urllib.error.URLError:
                if body or attempt == 2:
                    raise SystemExit("Could not reach App Store Connect")
            time.sleep(10 * (attempt + 1))


def archive(client):
    workflow = os.environ["ARCHIVE_WORKFLOW_ID"]
    ref = os.environ["MASTER_REF_ID"]
    config = client.api("ciWorkflows/" + workflow)["data"]["attributes"]
    actions = config["actions"]
    require(config["isEnabled"] and len(actions) == 1 and actions[0]["actionType"] == "ARCHIVE"
            and actions[0]["scheme"] == "Wharf" and actions[0]["platform"] == "IOS"
            and not actions[0].get("buildDistributionAudience"),
            "Expected Wharf Archive Check without automatic distribution")
    branch = client.api("scmGitReferences/" + ref)["data"]["attributes"]
    require(branch["canonicalName"] == "refs/heads/master" and not branch["isDeleted"], "Expected master")
    run = client.api("ciBuildRuns", {"data": {
        "type": "ciBuildRuns", "attributes": {"clean": True},
        "relationships": {"workflow": {"data": {"type": "ciWorkflows", "id": workflow}},
                          "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": ref}}}
    }})["data"]
    route = "ciBuildRuns/" + run["id"]
    previous = None
    while True:
        info = run["attributes"]
        if info["executionProgress"] != previous:
            previous = info["executionProgress"]
            print(f"Xcode Cloud build {info['number']}: {previous}")
        if previous == "COMPLETE":
            break
        time.sleep(20)
        run = client.api(route)["data"]
    require(info["completionStatus"] == "SUCCEEDED", f"Archive ended with {info['completionStatus']}")
    require(info["sourceCommit"]["commitSha"] == os.environ["GITHUB_SHA"],
            "The archive commit differs from this dispatch. Run again from the latest master.")
    actions = client.api(route + "/actions")["data"]
    require(len(actions) == 1 and actions[0]["attributes"]["actionType"] == "ARCHIVE", "Unexpected build actions")
    return actions[0]["id"], str(info["number"])


def download(client, action, version, ipa):
    files = client.api(f"ciBuildActions/{action}/artifacts")["data"]
    exports = [f for f in files if f["attributes"]["fileType"] == "ARCHIVE_EXPORT"
               and f["attributes"]["fileName"] == f"Wharf {version} app-store.zip"]
    require(len(exports) == 1, "Expected one App Store export")
    meta = client.api("ciArtifacts/" + exports[0]["id"])["data"]["attributes"]
    # Download using only Apple's short-lived URL. Never log it or forward the API token.
    outer = ipa.with_suffix(".zip")
    try:
        with urllib.request.urlopen(meta["downloadUrl"], timeout=120) as response, outer.open("wb") as dest:
            shutil.copyfileobj(response, dest)
    except OSError:
        raise SystemExit("Could not download the Xcode Cloud export")
    require(outer.stat().st_size == meta["fileSize"], "Incomplete Xcode Cloud artifact")
    with zipfile.ZipFile(outer) as z:
        files = [item for item in z.infolist() if item.filename.endswith(".ipa")]
        require(len(files) == 1 and Path(files[0].filename).name == "Wharf.ipa", "Unexpected IPA")
        with z.open(files[0]) as src, ipa.open("xb") as out:
            shutil.copyfileobj(src, out)


def process(client, ipa, version, build, upload):
    VERIFY["verify_export"](ipa, version, build, [VERIFY["SHARE"], VERIFY["LYRICS"]])
    print(f"Verified Wharf {version} ({build}) and both extensions")
    operation = "--upload-package" if upload else "--validate-app"
    print("Uploading to TestFlight" if upload else "Validating with Apple without uploading to TestFlight")
    delivery = subprocess.run(["xcrun", "altool", operation, str(ipa), *client.auth],
                              capture_output=True, timeout=900)
    if delivery.returncode:
        codes = sorted(set(re.findall(rb"ITMS-[0-9]+", delivery.stdout + delivery.stderr)))
        raise SystemExit(f"Apple rejected {operation} (exit {delivery.returncode}, {codes}). Check App Store Connect.")
    print("Apple accepted the upload." if upload else "Apple validation succeeded.")
    if not upload:
        return
    query = urllib.parse.urlencode({"filter[app]": APP_ID, "filter[version]": build,
                                    "filter[preReleaseVersion.version]": version,
                                    "filter[preReleaseVersion.platform]": "IOS", "include": "buildBetaDetail"})
    for _ in range(60):
        result = client.api("builds?" + query)
        if result["data"]:
            state = result["data"][0]["attributes"]["processingState"]
            require(state in ("PROCESSING", "VALID"), f"Apple processing failed: {state}")
            if state == "VALID":
                detail = next((x["attributes"] for x in result.get("included", [])
                               if x["type"] == "buildBetaDetails"), {})
                if detail.get("internalBuildState") == "IN_BETA_TESTING":
                    print(f"Wharf {version} ({build}) is in internal TestFlight testing.")
                    return
        time.sleep(20)
    raise SystemExit("Upload accepted. Check processing and internal group status before retrying.")


def main():
    os.umask(0o077)
    require(os.environ["GITHUB_REF"] == "refs/heads/master", "Dispatch only from master")
    project = Path("Wharf.xcodeproj/project.pbxproj").read_text()
    version = VERIFY["setting"](project, "MARKETING_VERSION", r"[0-9]+(?:\.[0-9]+){1,2}")
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as temp:
        key = Path(temp) / "AuthKey.p8"
        key.write_text(os.environ.pop("ASC_PRIVATE_KEY").strip() + "\n")
        client = Connect(key)
        action, build = archive(client)
        ipa = Path(temp) / "Wharf.ipa"
        download(client, action, version, ipa)
        process(client, ipa, version, build, os.environ["UPLOAD"] == "true")


if __name__ == "__main__":
    main()
