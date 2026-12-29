#!/usr/bin/env python3
import os
import sys
import subprocess
import datetime
from pathlib import Path
import time
import hashlib
import json
import plistlib
import zipfile
import re
import shlex
import shutil
import urllib.error
import urllib.request
from posix import getcwd

# REPO ROOT relative to script dir
ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / 'scripts/ci'
BUILD_SETTINGS_OUTFILE = "project-build-settings.txt"

# ----------------------------------------------------------
# helpers
# ----------------------------------------------------------

def run(cmd, check=True, cwd=None):
    wd = cwd if cwd is not None else ROOT
    print(f"$ {cmd}", flush=True, file=sys.stderr)
    subprocess.run(
        cmd,
        shell=True,
        cwd=wd,
        check=check,
        stdout=sys.stderr,
        stderr=sys.stderr,
    )
    print("", flush=True, file=sys.stderr)

def runAndGet(cmd, cwd=None):
    wd = cwd if cwd is not None else ROOT
    print(f"$ {cmd}", flush=True, file=sys.stderr)
    result = subprocess.run(
        cmd,
        shell=True,
        cwd=wd,
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
        text=True,
        check=True,
    )
    out = result.stdout.strip()
    print(out, flush=True, file=sys.stderr)
    print("", flush=True, file=sys.stderr)
    return out

def getenv(name, default=""):
    return os.environ.get(name, default)

# ----------------------------------------------------------
# SHARED
# ----------------------------------------------------------

def short_commit():
    return runAndGet("git rev-parse --short HEAD")

def count_new_commits(last_commit):
    if not last_commit or not last_commit.strip():
        return 0

    try:
        total = int(runAndGet("git rev-list --count HEAD"))
        if total == 1:
            head = runAndGet("git rev-parse HEAD")
            return 1 if head != last_commit else 0

        out = runAndGet(f"git rev-list --count {last_commit}..HEAD")
        return int(out)
    except Exception:
        return 0

# ----------------------------------------------------------
# PROJECT INFO
# ----------------------------------------------------------
def dump_project_settings(outdir=None):
    outfile = Path(outdir).resolve() / BUILD_SETTINGS_OUTFILE if outdir else BUILD_SETTINGS_OUTFILE
    run(f"xcodebuild -showBuildSettings 2>&1 > '{outfile}'")

def _extract_setting(cmd):
    out = runAndGet(cmd + " || true").strip()   # prevent grep failure from aborting
    return out if out else None

def _read_dumped_build_setting(name):
    return _extract_setting(
        f"cat '{BUILD_SETTINGS_OUTFILE}' "
        f"| grep '{name} = ' "
        "| tail -1 "
        "| sed -e 's/.*= //g'"
    )

def query_build_setting(name):
    return _extract_setting(
        f"xcodebuild -showBuildSettings 2>&1 "
        f"| grep '{name} = ' "
        "| tail -1 "
        "| sed -e 's/.*= //g'"
    )

def get_product_name():  return query_build_setting("PRODUCT_NAME")
def get_bundle_id():     return query_build_setting("PRODUCT_BUNDLE_IDENTIFIER")
def read_product_name(): return _read_dumped_build_setting("PRODUCT_NAME")
def read_bundle_id():    return _read_dumped_build_setting("PRODUCT_BUNDLE_IDENTIFIER")

def get_marketing_version():
    return runAndGet(f"grep MARKETING_VERSION {ROOT}/Build.xcconfig | sed -e 's/MARKETING_VERSION = //g'")

def set_marketing_version(version):
    # CFBundleVersion comes from CURRENT_PROJECT_VERSION and
    # must match the short version, or the package guard in
    # read_ipa_version rejects the built IPA.
    run(
        f"sed -E -i '' "
        f"-e 's/^MARKETING_VERSION = .*/MARKETING_VERSION = {version}/' "
        f"-e 's/^CURRENT_PROJECT_VERSION = .*/CURRENT_PROJECT_VERSION = {version}/' "
        f"{ROOT}/Build.xcconfig"
    )


def compute_normalized_version(marketing, build_num, short):
    # Ann's fork version stamp (2026-11-30): four
    # segments — upstream's three, plus the workflow
    # run number alone as the fourth, so every
    # nightly is distinguishable and her own source
    # can spot a newer build. The commit hash is no
    # longer part of the version string. (The first
    # cut packed the build date in front of the run
    # number; she found that too long and ordered
    # it dropped.)
    base = marketing.strip()
    return f"{base}.{int(build_num)}"

# ----------------------------------------------------------
# CLEAN
# ----------------------------------------------------------

def clean():
    run("make clean")

def clean_derived_data():
    run("rm -rf ~/Library/Developer/Xcode/DerivedData/*", check=False)

def clean_spm_cache():
    run("rm -rf ~/Library/Caches/org.swift.swiftpm/*", check=False)

# ----------------------------------------------------------
# BUILD
# ----------------------------------------------------------

def build():
    run("mkdir -p build/logs")
    run("rm -rf AltStore/Resources/Icons.xcassets/Modern/*")
    run(
        "set -o pipefail && "
        "NSUnbufferedIO=YES make -B build "
        "2>&1 | tee -a build/logs/build.log | xcbeautify --renderer github-actions"
    )
    run("make fakesign | tee -a build/logs/build.log")
    run("make ipa | tee -a build/logs/build.log")
    run("zip -r -9 ./SideStore.dSYMs.zip ./SideStore.xcarchive/dSYMs")

# ----------------------------------------------------------
# TESTS BUILD
# ----------------------------------------------------------

def tests_build():
    run("mkdir -p build/logs")
    run(
        "NSUnbufferedIO=YES make -B build-tests "
        "2>&1 | tee -a build/logs/tests-build.log | xcbeautify --renderer github-actions"
    )

# ----------------------------------------------------------
# TESTS RUN
# ----------------------------------------------------------

def is_sim_booted(model):
    out = runAndGet(f'xcrun simctl list devices "{model}"')
    return "Booted" in out

def boot_sim_async(model):
    log = ROOT / "build/logs/tests-run.log"
    log.parent.mkdir(parents=True, exist_ok=True)

    if is_sim_booted(model):
        run(f'echo "Simulator {model} already booted." | tee -a {log}')
        return

    run(f'echo "Booting simulator {model} asynchronously..." | tee -a {log}')

    with open(log, "a") as f:
        subprocess.Popen(
            ["xcrun", "simctl", "boot", model],
            cwd=ROOT,
            stdout=f,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

def boot_sim_sync(model):
    run("mkdir -p build/logs")

    for i in range(1, 7):
        if is_sim_booted(model):
            run('echo "Simulator booted." | tee -a build/logs/tests-run.log')
            return

        run(f'echo "Simulator not ready (attempt {i}/6), retrying in 10s..." | tee -a build/logs/tests-run.log')
        time.sleep(10)

    raise SystemExit("Simulator failed to boot")

def tests_run(model):
    run("mkdir -p build/logs")

    if not is_sim_booted(model):
        boot_sim_sync(model)

    run("make run-tests 2>&1 | tee -a build/logs/tests-run.log")
    run("zip -r -9 ./test-results.zip ./build/tests")

# ----------------------------------------------------------
# LOG ENCRYPTION
# ----------------------------------------------------------

def encrypt_logs(name):
    pwd = getenv("BUILD_LOG_ZIP_PASSWORD")
    cwd = getcwd()
    if not pwd or not pwd.strip():
        # No password (Codemagic): the zip stays a private CI
        # artifact only. Build logs are never uploaded to the
        # public release (see upload_release), encrypted or not.
        print("BUILD_LOG_ZIP_PASSWORD not set — log zip unencrypted, CI artifact only", file=sys.stderr)
        run(f'cd {cwd}/build/logs && zip -r {cwd}/{name}.zip *')
        return
    run(f'cd {cwd}/build/logs && zip -e -P "{pwd}" {cwd}/{name}.zip *')

# ----------------------------------------------------------
# RELEASE NOTES
# ----------------------------------------------------------

def release_notes(tag):
    run(
        f"python3 {SCRIPTS}/generate_release_notes.py "
        f"{tag} "
        f"--repo-root {ROOT} "
        f"--output-dir {ROOT}"
    )

def retrieve_release_notes(tag):
    return runAndGet(
        f"python3 {SCRIPTS}/generate_release_notes.py "
        f"--retrieve {tag} "
        f"--output-dir {ROOT}"
    )

# ----------------------------------------------------------
# RELEASE METADATA
# ----------------------------------------------------------
def generate_metadata(release_tag, short_commit, marketing_version, channel, bundle_id, ipa_name, last_successful_commit=None):
    ipa_path = ROOT / ipa_name
    metadata = 'source-metadata.json'

    if not ipa_path.exists():
        raise SystemExit(f"{ipa_path} missing")

    cmd = (
        f"python3 {SCRIPTS}/generate_source_metadata.py "
        f"--repo-root {ROOT} "
        f"--ipa {ipa_path} "
        f"--output-dir {ROOT} "
        f"--output-name {metadata} "
        f"--release-notes-dir {ROOT} "
        f"--release-tag {release_tag} "
        f"--marketing-version {marketing_version} "
        f"--short-commit {short_commit} "
        f"--release-channel {channel} "
        f"--bundle-id {bundle_id}"
    )

    if last_successful_commit:
        cmd += f" --last-successful-commit {last_successful_commit}"

    run(cmd)

def last_successful_commit(is_stable, tag=None):
    is_stable = str(is_stable).lower() in ("1", "true", "yes")

    try:
        if is_stable:
            prev_tag = runAndGet(
                r'git tag --sort=-v:refname '
                r'| grep -E "^[0-9]+\.[0-9]+\.[0-9]+$" '
                r'| sed -n "2p" || true'
            ).strip()

            if prev_tag:
                return runAndGet(f'git rev-parse "{prev_tag}^{{commit}}"')

            return None   # ← changed

        if tag:
            exists = subprocess.call(
                f'git rev-parse -q --verify "refs/tags/{tag}"',
                shell=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ) == 0

            if exists:
                return runAndGet(f'git rev-parse "{tag}^{{commit}}"')

    except Exception:
        pass

    return None

def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def versioned_asset_action(assets, asset_name, local_sha256):
    """Decide what to do about the versioned (immutable) IPA asset.

    Returns "upload" when no asset with that name exists yet and
    "skip" when the existing asset is byte-identical. Raises
    SystemExit when an asset with that name already exists with
    different content, or when its digest cannot be read: a
    versioned asset must never be overwritten, because source
    entries point at it by name and would silently start
    downloading a different package than the version they
    describe. This is also the guard that keeps a test build
    from replacing a published nightly package of the same
    version.
    """
    for asset in assets or []:
        if asset.get("name") != asset_name:
            continue
        digest = asset.get("digest") or ""
        if not digest:
            raise SystemExit(
                f"Release asset {asset_name} already exists but its "
                "digest is unavailable; refusing to overwrite a "
                "versioned asset without verifying its content."
            )
        remote_sha256 = digest.split(":", 1)[-1].strip().lower()
        if remote_sha256 != local_sha256.lower():
            raise SystemExit(
                f"Release asset {asset_name} already exists with "
                f"different content (remote sha256 {remote_sha256}, "
                f"local sha256 {local_sha256}); refusing to "
                "overwrite a versioned asset."
            )
        return "skip"
    return "upload"


KEEP_VERSIONED = 3


def stale_versioned_assets(asset_names, prefixes, protected=()):
    """Versioned package names beyond the newest KEEP_VERSIONED per kind.

    Only names shaped exactly ``<prefix>-<numeric version>.ipa``
    count; fixed names, feeds and logs never match. Protected
    names (pointed at by a non-nightly channel) are kept on top
    of the newest three (Ann, 2026-12-28).
    """
    stale = []
    for prefix in prefixes:
        pattern = re.compile(
            rf"^{re.escape(prefix)}-(\d+(?:\.\d+)*)\.ipa$"
        )
        versioned = []
        for name in asset_names:
            match = pattern.match(name)
            if match:
                version = tuple(
                    int(part) for part in match.group(1).split(".")
                )
                versioned.append((version, name))
        versioned.sort(reverse=True)
        stale.extend(
            name
            for _version, name in versioned[KEEP_VERSIONED:]
            if name not in protected
        )
    return stale


def existing_release_assets(release_tag):
    """Assets of an existing release, or None if it does not exist."""
    exists = subprocess.call(
        f"gh release view {shlex.quote(release_tag)}",
        shell=True,
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ) == 0
    if not exists:
        return None
    out = runAndGet(
        f"gh release view {shlex.quote(release_tag)} --json assets"
    )
    return json.loads(out).get("assets", [])


def read_ipa_version(ipa_path):
    """Version stamped inside the IPA; both keys must agree."""
    with zipfile.ZipFile(ipa_path) as archive:
        plist_names = [
            name
            for name in archive.namelist()
            if name.startswith("Payload/")
            and name.endswith(".app/Info.plist")
            and name.count("/") == 2
        ]
        if len(plist_names) != 1:
            raise SystemExit(
                f"{ipa_path}: expected one Payload/*.app/Info.plist, "
                f"found {len(plist_names)}"
            )
        info = plistlib.loads(archive.read(plist_names[0]))
    short_version = info.get("CFBundleShortVersionString")
    bundle_version = info.get("CFBundleVersion")
    if not short_version:
        raise SystemExit(f"{ipa_path}: CFBundleShortVersionString is missing")
    if bundle_version and bundle_version != short_version:
        raise SystemExit(
            f"{ipa_path}: CFBundleVersion {bundle_version!r} does not "
            f"match CFBundleShortVersionString {short_version!r}"
        )
    return short_version


def _gh_capture(args):
    env = dict(os.environ)
    if not env.get("GH_TOKEN") and env.get("GITHUB_TOKEN"):
        env["GH_TOKEN"] = env["GITHUB_TOKEN"]
    return subprocess.run(
        ["gh"] + args, cwd=ROOT, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True, env=env,
    )


def fetch_previous_feed(release_tag, output_path):
    """Download the published apps_sidestore.json, if it exists.

    Returns "downloaded" or "missing". "missing" is only for a
    release or asset that genuinely does not exist yet (first
    channeled build). Network, rate-limit and parse failures
    retry, then stop the build: regenerating the feed without
    the previous one would drop the published stable / alpha
    channels for good.
    """
    repo = getenv("GITHUB_REPOSITORY", "vaeann/SideStore")
    output_path = Path(output_path)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    last_error = ""
    for attempt in range(1, 4):
        result = _gh_capture([
            "api", f"repos/{repo}/releases/tags/{release_tag}",
            "--jq", "[.assets[].name]",
        ])
        if result.returncode == 0:
            try:
                asset_names = json.loads(result.stdout)
            except Exception as error:
                last_error = f"unparseable release asset list: {error}"
            else:
                if "apps_sidestore.json" not in asset_names:
                    print("No published apps_sidestore.json yet; "
                          "first channeled build.", file=sys.stderr)
                    return "missing"
                download = _gh_capture([
                    "release", "download", release_tag,
                    "--pattern", "apps_sidestore.json",
                    "--dir", str(output_path.parent),
                    "--clobber",
                ])
                if download.returncode == 0 and output_path.exists():
                    try:
                        json.loads(output_path.read_text())["apps"][0]
                    except Exception as error:
                        last_error = f"downloaded feed unparseable: {error}"
                    else:
                        return "downloaded"
                else:
                    last_error = (download.stderr or "").strip()
        elif "HTTP 404" in result.stderr or "Not Found" in result.stderr:
            print(f"No {release_tag} release yet; first build.",
                  file=sys.stderr)
            return "missing"
        else:
            last_error = (result.stderr or "").strip()
        print(f"Fetching previous feed failed (attempt {attempt}/3): "
              f"{last_error}", file=sys.stderr)
        time.sleep(2 * attempt)
    raise SystemExit(
        "Could not fetch the published apps_sidestore.json after "
        f"retries ({last_error}); refusing to regenerate the feed "
        "without it and risk dropping published channels."
    )


# ----------------------------------------------------------
# NEXT BUILD NUMBER (Codemagic nightly)
# ----------------------------------------------------------

def parse_build_num(version):
    """Fourth segment of a clean x.y.z.N version, else stop.

    A (test) suffix or any other shape is refused: the nightly
    number sequence is shared with GitHub builds, so guessing
    here could reissue a published version.
    """
    match = re.fullmatch(r"\d+\.\d+\.\d+\.(\d+)", (version or "").strip())
    if not match:
        raise SystemExit(
            f"Cannot parse build number from version {version!r}; "
            "refusing to guess the next nightly number."
        )
    return int(match.group(1))


def feed_nightly_build_num(feed):
    try:
        app = feed["apps"][0]
    except Exception:
        raise SystemExit("Published feed has no apps[0]; refusing to "
                         "guess the next nightly number.")
    for channel in app.get("releaseChannels", []):
        if channel.get("track") == "nightly":
            releases = channel.get("releases") or []
            if releases:
                return parse_build_num(releases[0].get("version"))
    return parse_build_num(app.get("version"))


def asset_build_nums(asset_names):
    nums = []
    for name in asset_names or []:
        match = re.fullmatch(r"SideStore-\d+\.\d+\.\d+\.(\d+)\.ipa", name or "")
        if match:
            nums.append(int(match.group(1)))
    return nums


# Test builds 148-161 were handed out without updating the
# feed, so the feed still says 147. Never reissue a number
# below the last test build (Ann, 2026-12-27).
BUILD_NUM_FLOOR = 161


def compute_next_build_num(feed, asset_names):
    # The feed is the published truth; versioned assets guard
    # against a feed that lagged behind an uploaded package.
    current = max([feed_nightly_build_num(feed), BUILD_NUM_FLOOR]
                  + asset_build_nums(asset_names))
    return current + 1


def _fetch_json(url):
    headers = {"Accept": "application/vnd.github+json",
               "User-Agent": "vaeann-sidestore-ci"}
    token = getenv("GITHUB_TOKEN") or getenv("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    last_error = ""
    for attempt in range(1, 4):
        try:
            request = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read().decode("utf-8"))
        except Exception as error:
            last_error = str(error)
            print(f"Fetching {url} failed (attempt {attempt}/3): "
                  f"{last_error}", file=sys.stderr)
            # The published feed is public: a bad or expired
            # token must not break reading it. Drop the
            # Authorization header and retry unauthenticated;
            # publishing still fails later if the token is bad.
            if "401" in last_error and "Authorization" in headers:
                del headers["Authorization"]
                print("Retrying without Authorization (public read)",
                      file=sys.stderr)
            time.sleep(2 * attempt)
    raise SystemExit(
        f"Could not fetch {url} after retries ({last_error}); "
        "refusing to build a nightly without knowing the current "
        "published version."
    )


def next_build_num(feed_file=None, assets_file=None):
    """Next shared nightly number: published current + 1.

    Online (Codemagic nightly): reads the published
    apps_sidestore.json from the nightly release and the
    release's versioned asset names. With file arguments it
    reads local JSON instead (tests).
    """
    if feed_file:
        feed = json.loads(Path(feed_file).read_text(encoding="utf-8"))
        asset_names = []
        if assets_file:
            asset_names = json.loads(
                Path(assets_file).read_text(encoding="utf-8"))
        return compute_next_build_num(feed, asset_names)
    repo = getenv("GITHUB_REPOSITORY", "vaeann/SideStore")
    feed = _fetch_json(
        f"https://github.com/{repo}/releases/download/nightly/"
        "apps_sidestore.json"
    )
    release = _fetch_json(
        f"https://api.github.com/repos/{repo}/releases/tags/nightly"
    )
    asset_names = [a.get("name") for a in release.get("assets", [])]
    return compute_next_build_num(feed, asset_names)


def move_release_tag(release_tag, commit_sha, repo):
    """Point the rolling tag at this build's commit.

    On GitHub Actions the checkout can push the tag. On
    Codemagic it cannot, so with a token present the ref is
    moved through the API instead (never print the token).
    """
    token = getenv("GITHUB_TOKEN") or getenv("GH_TOKEN")
    if not token:
        run(f'git tag -f "{release_tag}" "{commit_sha}"')
        run(f'git push origin "refs/tags/{release_tag}" --force')
        return
    headers = {"Accept": "application/vnd.github+json",
               "Authorization": f"Bearer {token}",
               "User-Agent": "vaeann-sidestore-ci"}
    ref_url = f"https://api.github.com/repos/{repo}/git/refs/tags/{release_tag}"
    body = json.dumps({"sha": commit_sha, "force": True}).encode()
    try:
        request = urllib.request.Request(
            ref_url, data=body, headers=headers, method="PATCH")
        with urllib.request.urlopen(request, timeout=30):
            pass
    except urllib.error.HTTPError as error:
        if error.code != 404:
            raise SystemExit(
                f"Moving tag {release_tag} via API failed: HTTP {error.code}")
        body = json.dumps(
            {"ref": f"refs/tags/{release_tag}", "sha": commit_sha}).encode()
        request = urllib.request.Request(
            f"https://api.github.com/repos/{repo}/git/refs",
            data=body, headers=headers, method="POST")
        with urllib.request.urlopen(request, timeout=30):
            pass


def prune_old_versioned(release_tag):
    """Delete nightly versioned packages older than the newest three.

    Called only after the feed has been updated and verified
    (nightly.yml / codemagic.yaml), never before: pruning first
    could delete the package the still-published feed points at.
    Every channel in the published feed (nightly included) has
    its pointed-at package protected on top of the newest
    three. Every failure only warns: the publish itself has
    already succeeded, and the next run prunes again.
    """
    try:
        feed_path = ROOT / ".prev-feed-prune" / "apps_sidestore.json"
        protected = set()
        if fetch_previous_feed(release_tag, feed_path) == "downloaded":
            app = json.loads(feed_path.read_text())["apps"][0]
            for channel in app.get("releaseChannels", []):
                for entry in channel.get("releases") or []:
                    url = entry.get("downloadURL", "")
                    if f"/releases/download/{release_tag}/" in url:
                        protected.add(
                            url.rsplit("/", 1)[-1].replace("%2B", "+")
                        )
        assets = existing_release_assets(release_tag) or []
    except (Exception, SystemExit) as error:
        print(f"warning: skipping old-package pruning ({error})",
              file=sys.stderr)
        return
    names = [asset.get("name", "") for asset in assets]
    for name in stale_versioned_assets(names, ["SideStore"], protected):
        result = _gh_capture(
            ["release", "delete-asset", release_tag, name, "--yes"]
        )
        if result.returncode == 0:
            print(f"Pruned old nightly package {name}", file=sys.stderr)
        else:
            print(
                f"warning: could not prune {name} "
                f"({result.stderr.strip()})",
                file=sys.stderr,
            )


def verify_uploaded_assets(release_tag, expected_sha256):
    """Re-read the release and check uploaded packages by digest.

    expected_sha256 maps asset name to the local sha256. The
    feed is only updated after this passes, so the source never
    points at a package whose uploaded bytes differ from the
    one that was verified locally. Digest may lag the upload
    briefly, so retry before giving up.
    """
    last = ""
    for attempt in range(1, 4):
        assets = existing_release_assets(release_tag) or []
        by_name = {a.get("name"): a for a in assets}
        problems = []
        for name, sha in expected_sha256.items():
            asset = by_name.get(name)
            if asset is None:
                problems.append(f"{name} missing from release")
                continue
            digest = (asset.get("digest") or "").split(":", 1)[-1].strip().lower()
            if not digest:
                problems.append(f"{name} digest unavailable")
            elif digest != sha.lower():
                problems.append(f"{name} digest {digest} != local {sha}")
        if not problems:
            print("Uploaded packages verified by sha256: "
                  + ", ".join(sorted(expected_sha256)), file=sys.stderr)
            return
        last = "; ".join(problems)
        print(f"Verifying uploaded packages (attempt {attempt}/3): {last}",
              file=sys.stderr)
        time.sleep(2 * attempt)
    raise SystemExit(
        f"Uploaded package verification failed ({last}); refusing "
        "to update the source feed to point at unverified bytes."
    )


def verify_published_feed(release_tag, expected_version, ipa_path):
    """Read the published feed back and check it after publishing.

    The nightly entry must describe exactly the package just
    uploaded (version, versioned download URL, size, sha256)
    and the stable channel must still be present. Anything else
    means the publish left the source in a wrong state and must
    be loud, not silent.
    """
    ipa_path = Path(ipa_path)
    feed_path = ROOT / ".verify-feed" / "apps_sidestore.json"
    if fetch_previous_feed(release_tag, feed_path) != "downloaded":
        raise SystemExit("Published feed missing right after upload; "
                         "publish did not land.")
    app = json.loads(feed_path.read_text())["apps"][0]
    channels = {c.get("track"): c for c in app.get("releaseChannels", [])}
    nightly = (channels.get("nightly", {}).get("releases") or [{}])[0]
    expected_url = (
        f"https://github.com/vaeann/SideStore/releases/download/"
        f"{release_tag}/SideStore-{expected_version}.ipa"
    )
    problems = []
    if app.get("version") != expected_version:
        problems.append(f"app version {app.get('version')} != {expected_version}")
    if nightly.get("version") != expected_version:
        problems.append(
            f"nightly version {nightly.get('version')} != {expected_version}")
    if nightly.get("downloadURL") != expected_url:
        problems.append(f"nightly downloadURL {nightly.get('downloadURL')} "
                        f"!= {expected_url}")
    if nightly.get("sha256") != sha256_file(ipa_path):
        problems.append("nightly sha256 does not match the uploaded IPA")
    if nightly.get("size") != ipa_path.stat().st_size:
        problems.append("nightly size does not match the uploaded IPA")
    stable = channels.get("stable", {}).get("releases") or []
    if not stable:
        problems.append("stable channel missing from published feed")
    if problems:
        raise SystemExit("Published feed self-check failed: "
                         + "; ".join(problems))
    print(f"Published feed verified: nightly {expected_version}, "
          f"stable {stable[0].get('version')}", file=sys.stderr)


def upload_release(release_name, release_tag, commit_sha, repo, upstream_tag_recommended, is_stable=False):
    is_stable = str(is_stable).lower() in ("1", "true", "yes")
    draft = False
    prerelease = True
    latest = False

    if is_stable:
        prerelease = False
        latest = True

    # Codemagic supplies GITHUB_TOKEN; gh reads GH_TOKEN.
    token = getenv("GH_TOKEN") or getenv("GITHUB_TOKEN")
    if token:
        os.environ["GH_TOKEN"] = token

    metadata_path = ROOT / "source-metadata.json"

    if not metadata_path.exists():
        raise SystemExit("source-metadata.json missing")

    meta = json.loads(metadata_path.read_text())

    marketing_version = meta.get("version_ipa")
    build_datetime = meta.get("version_date")

    # Verify the package first: the source entries generated from
    # this metadata carry its size and sha256 and point at the
    # versioned asset name, so the file on disk must be exactly
    # the package the metadata describes before anything uploads.
    ipa_path = ROOT / "SideStore.ipa"
    if not ipa_path.is_file():
        raise SystemExit("SideStore.ipa missing")
    local_sha256 = sha256_file(ipa_path)
    if meta.get("sha256") and meta["sha256"].lower() != local_sha256:
        raise SystemExit(
            "SideStore.ipa sha256 does not match source-metadata.json; "
            "refusing to upload a package the source would misdescribe."
        )
    if meta.get("size") and int(meta["size"]) != ipa_path.stat().st_size:
        raise SystemExit(
            "SideStore.ipa size does not match source-metadata.json; "
            "refusing to upload a package the source would misdescribe."
        )
    ipa_version = read_ipa_version(ipa_path)
    if ipa_version != marketing_version:
        raise SystemExit(
            f"SideStore.ipa internal version {ipa_version} does not "
            f"match source-metadata.json version {marketing_version}; "
            "refusing to upload a misnamed package."
        )
    versioned_name = f"SideStore-{marketing_version}.ipa"
    assets = existing_release_assets(release_tag)
    versioned_action = versioned_asset_action(
        assets, versioned_name, local_sha256
    )

    # Publish-time version recheck (nightly): an older run that
    # finishes after a newer one published must not downgrade
    # the release or the feed. Checked before touching the
    # release at all. Re-running the exact published version is
    # allowed only when its package is already there identical
    # (idempotent rerun); anything older stops here.
    if release_tag == "nightly" and not is_stable:
        guard_path = ROOT / ".prev-feed-guard" / "apps_sidestore.json"
        if fetch_previous_feed(release_tag, guard_path) == "downloaded":
            online_num = feed_nightly_build_num(
                json.loads(guard_path.read_text()))
            new_num = parse_build_num(marketing_version)
            if new_num < online_num or (
                new_num == online_num and versioned_action != "skip"
            ):
                raise SystemExit(
                    f"Refusing to publish nightly {marketing_version}: "
                    f"the published feed is already at build "
                    f"{online_num}. An older run finishing late must "
                    "not downgrade the source."
                )

    dt = datetime.datetime.fromisoformat(
        build_datetime.replace("Z", "+00:00")
    )
    built_time = dt.strftime("%a %b %d %H:%M:%S %Y")
    built_date = dt.strftime("%Y-%m-%d")

    release_notes = runAndGet(
        f"python3 {SCRIPTS}/generate_release_notes.py "
        f"--retrieve {release_tag} "
        f"--output-dir {ROOT}"
    )

    if is_stable:
        release_notes = re.sub(
            r'(?im)^[ \t]*#{1,6}[ \t]*what[’\']?s[ \t]+changed[ \t]*$',
            "## 更新内容：",
            release_notes,
            flags=re.IGNORECASE | re.MULTILINE,
        )

    upstream_block = ""
    if upstream_tag_recommended and upstream_tag_recommended.strip():
        tag = upstream_tag_recommended.strip()
        upstream_block = (
            f"如想提前体验新功能、同时降低遇到问题的概率，"
            f"可查看 [{repo} {tag}]"
            f"(https://github.com/{repo}/releases?q={tag}).\n\n"
        )

    header = getFormattedUploadMsg(
        release_name, commit_sha, repo, upstream_block,
        built_time, built_date, marketing_version, is_stable,
    )

    body = header + release_notes.lstrip() + "\n"

    body_file = ROOT / "release_body.md"
    body_file.write_text(body, encoding="utf-8")

    draft_flag = "--draft" if draft else ""
    prerelease_flag = "--prerelease" if prerelease else ""
    latest_flag = "--latest=true" if latest else ""

    # create release if it doesn't exist (existence was already
    # checked above for the versioned-asset guard)
    if assets is not None:
        run(
            f'gh release edit "{release_tag}" '
            f'--title "{release_name}" '
            f'--notes-file "{body_file}" '
            f'{draft_flag} {prerelease_flag} {latest_flag}'
        )
    else:
        run(
            f'gh release create "{release_tag}" '
            f'--title "{release_name}" '
            f'--notes-file "{body_file}" '
            f'{draft_flag} {prerelease_flag} {latest_flag}'
        )

    # Upload the versioned asset first and never with --clobber:
    # source entries point at SideStore-<version>.ipa, so that
    # name must keep serving this exact package while it lives
    # (pruning below keeps the newest three). The
    # guard above has already refused a same-name asset with
    # different content; an identical one is skipped. The fixed
    # SideStore.ipa name is only a rolling "latest" convenience
    # for manual downloads, so it (and the logs) may be replaced.
    if versioned_action == "upload":
        shutil.copyfile(ipa_path, ROOT / versioned_name)
        run(
            f"gh release upload {shlex.quote(release_tag)} "
            f"{shlex.quote(versioned_name)}"
        )
    else:
        print(
            f"{versioned_name} already published with identical "
            "content; skipping versioned upload.",
            file=sys.stderr,
        )

    # Build logs never go to the public release (Codemagic has
    # no zip password, so they would be plaintext; even
    # encrypted they do not belong in public). Logs stay in CI
    # artifacts only.
    run(
        f'gh release upload "{release_tag}" '
        f'SideStore.ipa SideStore.dSYMs.zip '
        f'--clobber'
    )

    # Verify the uploaded bytes by digest before anything
    # points at them (feed update happens after this returns).
    verify_uploaded_assets(release_tag, {
        versioned_name: local_sha256,
        "SideStore.ipa": local_sha256,
    })

    # One-time cleanup: releases published before this change
    # carry a public build-logs.zip; remove it on the next
    # publish. Failure only warns.
    if assets and any(a.get("name") == "build-logs.zip" for a in assets):
        result = _gh_capture(
            ["release", "delete-asset", release_tag,
             "build-logs.zip", "--yes"])
        if result.returncode == 0:
            print("Removed public build-logs.zip from release",
                  file=sys.stderr)
        else:
            print("warning: could not remove public build-logs.zip "
                  f"({result.stderr.strip()})", file=sys.stderr)

    move_release_tag(release_tag, commit_sha, repo)

    # Pruning old versioned packages is NOT done here: it runs
    # after the feed update + self-check (prune-old-versioned
    # in nightly.yml / codemagic.yaml), so it can never delete
    # the package the published feed still points at.


def getFormattedUploadMsg(release_name, commit_sha, repo, upstream_block, built_time, built_date, marketing_version, is_stable):
    experimental_header = ""
    if not is_stable:
        experimental_header = f"""
这是 ⚠️ **实验性** ⚠️ {release_name} 构建，基于提交 [{commit_sha}](https://github.com/{repo}/commit/{commit_sha}).

{release_name} 构建为**实验性版本，仅供开发者与测试用户使用，可能包含缺陷与未完成功能，使用风险自负。**

""".lstrip("\n")

    header = f"""
{experimental_header}{upstream_block}## 构建信息

构建时间（UTC）： `{built_time}`
构建日期（UTC）： `{built_date}`
提交： `{commit_sha}`
版本： `{marketing_version}`
""".lstrip("\n")
    return header

# ----------------------------------------------------------
# ENTRYPOINT
# ----------------------------------------------------------

COMMANDS = {
    # ----------------------------------------------------------
    # SHARED
    # ----------------------------------------------------------
    "commit-id"               : (short_commit,              0, ""),
    "count-new-commits"       : (count_new_commits,         1, "<last_successful_commit>"),

    # ----------------------------------------------------------
    # PROJECT INFO
    # ----------------------------------------------------------
    "get-marketing-version"   : (get_marketing_version,     0, ""),
    "set-marketing-version"   : (set_marketing_version,     1, "<normalized_version>"),
    "compute-normalized"      : (compute_normalized_version,3, "<marketing> <build_num> <short_commit>"),
    "get-product-name"        : (get_product_name,          0, ""),
    "get-bundle-id"           : (get_bundle_id,             0, ""),
    "dump-project-settings"   : (dump_project_settings,     0, ""),
    "read-product-name"       : (read_product_name,         0, ""),
    "read-bundle-id"          : (read_bundle_id,            0, ""),

    # ----------------------------------------------------------
    # CLEAN
    # ----------------------------------------------------------
    "clean"                   : (clean,                     0, ""),
    "clean-derived-data"      : (clean_derived_data,        0, ""),
    "clean-spm-cache"         : (clean_spm_cache,           0, ""),

    # ----------------------------------------------------------
    # BUILD
    # ----------------------------------------------------------
    "build"                   : (build,                     0, ""),

    # ----------------------------------------------------------
    # TESTS
    # ----------------------------------------------------------
    "tests-build"             : (tests_build,               0, ""),
    "tests-run"               : (tests_run,                 1, "<model>"),
    "boot-sim-async"          : (boot_sim_async,            1, "<model>"),
    "boot-sim-sync"           : (boot_sim_sync,             1, "<model>"),

    # ----------------------------------------------------------
    # LOG ENCRYPTION
    # ----------------------------------------------------------
    "encrypt-build"           : (lambda: encrypt_logs("build-logs"),        0, ""),
    "encrypt-tests-build"     : (lambda: encrypt_logs("tests-build-logs"),  0, ""),
    "encrypt-tests-run"       : (lambda: encrypt_logs("tests-run-logs"),    0, ""),

    # ----------------------------------------------------------
    # RELEASE
    # ----------------------------------------------------------
    "last-successful-commit"  : (last_successful_commit,     1, "<is_stable> [tag]"),
    "release-notes"           : (release_notes,              1, "<tag>"),
    "retrieve-release-notes"  : (retrieve_release_notes,     1, "<tag>"),
    "generate-metadata"       : (generate_metadata,          7,
                                 "<release_tag> <short_commit> <marketing_version> <channel> <bundle_id> <ipa_name> [last_successful_commit]"),
    "fetch-previous-feed"     : (fetch_previous_feed,        2,
                                 "<release_tag> <output_path>"),
    "next-build-num"          : (next_build_num,             0,
                                 "[feed_json] [asset_names_json]"),
    "prune-old-versioned"     : (prune_old_versioned,        1, "<release_tag>"),
    "verify-published-feed"   : (verify_published_feed,      3,
                                 "<release_tag> <expected_version> <ipa_path>"),
    "upload-release"          : (upload_release,             5,
                                 "<release_name> <release_tag> <commit_sha> <repo> <upstream_tag_recommended> [is_stable]"),}

def main():
    def usage():
        lines = ["Available commands:"]
        for name, (_, argc, arg_usage) in COMMANDS.items():
            suffix = f" {arg_usage}" if arg_usage else ""
            lines.append(f"  - {name}{suffix}")
        return "\n".join(lines)

    if len(sys.argv) < 2:
        raise SystemExit(usage())

    cmd = sys.argv[1]

    if cmd not in COMMANDS:
        raise SystemExit(
            f"Unknown command '{cmd}'.\n\n{usage()}"
        )

    func, argc, arg_usage = COMMANDS[cmd]

    if len(sys.argv) - 2 < argc:
        suffix = f" {arg_usage}" if arg_usage else ""
        raise SystemExit(f"Usage: workflow.py {cmd}{suffix}")

    args = sys.argv[2:]

    result = func(*args) if args else func()

    # ONLY real outputs go to stdout
    if result is not None:
        sys.stdout.write(str(result))
        sys.stdout.flush()

if __name__ == "__main__":
    main()
