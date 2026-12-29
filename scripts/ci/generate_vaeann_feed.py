#!/usr/bin/env python3
"""Generate Ann's standalone SideStore source feed (apps_sidestore.json).

The standalone build's built-in source points at this feed in the
vaeann/SideStore nightly release, so the standalone SideStore can
update itself. The feed is rebuilt from the committed template
(scripts/ci/apps_sidestore.json) plus the just-built IPA: version
and size come from the IPA itself, so the feed always describes
the package sitting next to it in the release.

Usage:
    generate_vaeann_feed.py --ipa SideStore.ipa \
        --template scripts/ci/apps_sidestore.json \
        --output apps_sidestore.json --commit <short-sha> \
        [--previous <previously published apps_sidestore.json>]

Channels: the nightly channel is rebuilt from the just-built IPA
on every run. The stable / alpha channels only change on an
explicit promotion, so they are carried over from the previously
published feed when one is supplied (the committed template is
the fallback for the first channeled build).
"""

import argparse
import hashlib
import json
import os
import plistlib
import sys
import zipfile
from datetime import datetime, timezone


def read_ipa_version(ipa_path):
    with zipfile.ZipFile(ipa_path) as zf:
        plist_name = next(
            name
            for name in zf.namelist()
            if name.startswith("Payload/")
            and name.endswith(".app/Info.plist")
            and name.count("/") == 2
        )
        info = plistlib.loads(zf.read(plist_name))
    return info["CFBundleShortVersionString"]


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def preserved_channels(previous_app, template_app):
    """Pick the non-nightly channels that survive a regeneration.

    The previously published feed is the live truth and wins; the
    committed template is the fallback (first channeled build, or
    the previous feed could not be read). A stable entry whose
    downloadURL still points into the rolling nightly release is
    a leftover mirror from before the channels were separated,
    not a promotion, and is ignored: a real promotion always
    points at a permanent per-version package: either a
    per-version release, or the versioned asset name inside
    the nightly release. Only the rolling fixed-name nightly
    asset is overwritten by the next build.
    """
    picked = {}
    for source in (previous_app, template_app):
        if not source:
            continue
        for channel in source.get("releaseChannels", []):
            track = channel.get("track")
            if not track or track == "nightly" or track in picked:
                continue
            releases = channel.get("releases") or []
            if not releases:
                continue
            first = releases[0]
            if track == "stable" and (
                first.get("version") == "0.0.0"
                or first.get("downloadURL", "").endswith(
                    "/releases/download/nightly/SideStore.ipa"
                )
            ):
                continue
            picked[track] = channel
    ordered = [picked[t] for t in ("stable", "alpha") if t in picked]
    ordered.extend(
        channel
        for track, channel in picked.items()
        if track not in ("stable", "alpha")
    )
    return ordered


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ipa", required=True)
    parser.add_argument("--template", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--commit", default="")
    parser.add_argument("--previous", default="")
    args = parser.parse_args()

    with open(args.template, "r", encoding="utf-8") as f:
        feed = json.load(f)

    previous_app = None
    if args.previous:
        # A supplied previous feed must be readable. Falling back
        # to the template here would silently drop the published
        # stable / alpha channels, and the next regeneration
        # could no longer carry them over. The workflow only
        # passes --previous when the asset really exists; a
        # missing or unparseable file means the fetch failed.
        if not os.path.exists(args.previous):
            raise SystemExit(
                f"Previous feed {args.previous} was supplied but does "
                "not exist; refusing to regenerate without it and "
                "risk dropping published channels."
            )
        try:
            with open(args.previous, "r", encoding="utf-8") as f:
                previous_app = json.load(f)["apps"][0]
        except Exception as error:
            raise SystemExit(
                f"Previous feed {args.previous} could not be parsed "
                f"({error}); refusing to regenerate without it and "
                "risk dropping published channels."
            )

    version = read_ipa_version(args.ipa)
    size = os.path.getsize(args.ipa)
    sha256 = sha256_file(args.ipa)
    # The feed must point at the versioned asset name, never the
    # rolling SideStore.ipa: the fixed name is overwritten by the
    # next build (and must never be overwritten by a test build),
    # so a feed entry naming it can end up describing one version
    # while downloading another. The versioned asset is uploaded
    # before this feed (see nightly.yml), and upload_release
    # refuses to replace it with different content.
    download_url = (
        "https://github.com/vaeann/SideStore/releases/download/nightly/"
        f"SideStore-{version}.ipa"
    )
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    note = (
        f"构建自提交 {args.commit}：当前已发布的独立版版本。"
        if args.commit
        else "当前已发布的独立版版本。"
    )

    app = feed["apps"][0]
    app["version"] = version
    app["versionDate"] = now
    app["versionDescription"] = note
    app["size"] = size
    app["sha256"] = sha256
    app["downloadURL"] = download_url

    version_entry = {
        "version": version,
        "date": now,
        "localizedDescription": note,
        "downloadURL": download_url,
        "size": size,
        "sha256": sha256,
    }
    app["versions"] = [version_entry]
    nightly_channel = {"track": "nightly", "releases": [dict(version_entry)]}
    carried = preserved_channels(previous_app, app)
    if previous_app is not None:
        # Intercept channel loss before writing: every real
        # (non-placeholder) channel in the published feed must
        # survive into the regenerated one.
        expected = {
            channel["track"]
            for channel in preserved_channels(previous_app, None)
        }
        missing = expected - {channel["track"] for channel in carried}
        if missing:
            raise SystemExit(
                "Regenerated feed would drop published channel(s) "
                + ", ".join(sorted(missing))
                + "; refusing to write it."
            )
    # Downgrade guard: an older run finishing late must not
    # rewrite the feed back to its version.
    if previous_app is not None:
        for channel in previous_app.get("releaseChannels", []):
            if channel.get("track") != "nightly":
                continue
            releases = channel.get("releases") or []
            if not releases:
                continue
            try:
                online_num = int(
                    str(releases[0].get("version", "")).rsplit(".", 1)[1])
                new_num = int(version.rsplit(".", 1)[1])
            except (ValueError, IndexError):
                raise SystemExit(
                    "Cannot parse nightly build numbers for the "
                    "downgrade check; refusing to rewrite the feed.")
            if new_num < online_num:
                raise SystemExit(
                    f"Refusing to regenerate feed at {version}: "
                    f"published nightly is already build "
                    f"{online_num}.")
    # Stable must survive every regeneration. It comes from the
    # published feed, or from the seed committed in the template
    # (scripts/ci/apps_sidestore.json) if the feed is gone. If
    # neither has it, stop instead of silently publishing a
    # feed with no stable channel.
    if "stable" not in {channel["track"] for channel in carried}:
        raise SystemExit(
            "No stable channel in the published feed or the "
            "committed template seed; refusing to publish a feed "
            "without stable. Restore the stable entry (promotion "
            "or seed) first.")
    # Seed freshness is a warning only: the published feed wins,
    # but after a promotion the template seed should be updated
    # or a lost feed would resurrect the older stable.
    seed_stable = [c for c in preserved_channels(None, app)
                   if c["track"] == "stable"]
    prev_stable = [c for c in preserved_channels(previous_app, None)
                   if c["track"] == "stable"]
    if seed_stable and prev_stable:
        seed_v = (seed_stable[0].get("releases") or [{}])[0].get("version")
        prev_v = (prev_stable[0].get("releases") or [{}])[0].get("version")
        if seed_v != prev_v:
            print(f"warning: template stable seed is {seed_v} but "
                  f"published stable is {prev_v}; update the seed "
                  "in scripts/ci/apps_sidestore.json after a "
                  "promotion.", file=sys.stderr)
    app["releaseChannels"] = [nightly_channel] + carried

    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(feed, f, ensure_ascii=False, indent=2)

    print(f"Wrote {args.output}: SideStore {version}, {size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
