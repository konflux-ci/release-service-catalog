"""Review release-service-utils digest bumps in catalog pull requests."""

import html
import json
import logging
import os
import re
import subprocess
from collections import defaultdict
from datetime import datetime
from decimal import Decimal
from functools import cache
from pathlib import Path
from time import monotonic
from urllib.request import urlopen

IMAGE = "quay.io/konflux-ci/release-service-utils"
SOURCE = "konflux-ci/release-service-utils"
IMAGE_PIN = re.compile(r"(?<![\w./-])" + re.escape(IMAGE) + r"@(sha256:[0-9a-f]{64})\b")
HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")
GIT_SHA = re.compile(r"[0-9a-f]{40}")
REVERT_SUBJECT = re.compile(r'revert(?:\([^()\s]+\))?:|Revert ".+"$')
CREATED_LABEL = "org.opencontainers.image.created"
REVISION_LABEL = "org.opencontainers.image.revision"
TIMESTAMP = re.compile(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)")
COMMENT_MARKER = "<!-- utils-image-bump -->"
COMMAND_ERRORS = (OSError, subprocess.SubprocessError, ValueError)
LOGGER = logging.getLogger(__name__)


def command_json(*args, payload=None):
    """Run a CLI command and decode its JSON response when it has a body."""
    response = subprocess.run(
        args, input=payload, text=True, stdout=subprocess.PIPE, check=True, timeout=30
    ).stdout
    return json.loads(response) if response else None


def image_bumps(patch):
    """Yield digest replacements and their new line numbers from a GitHub patch."""
    old_lines = []
    new_lines = []
    block = 0
    new_line = None
    for line in patch.splitlines():
        hunk = HUNK.match(line)
        if hunk:
            yield from paired_bumps(changed_pins(old_lines), changed_pins(new_lines))
            old_lines.clear()
            new_lines.clear()
            new_line = int(hunk[1])
        elif new_line is None:
            continue
        elif line.startswith(" "):
            # Context can complete a wrapped pin while still separating independent edits.
            old_lines.append((line[1:], None, None))
            new_lines.append((line[1:], None, None))
            new_line += 1
            block += 1
        elif line.startswith("-"):
            old_lines.append((line[1:], block, None))
        elif line.startswith("+"):
            new_lines.append((line[1:], block, new_line))
            new_line += 1
    yield from paired_bumps(changed_pins(old_lines), changed_pins(new_lines))


def changed_pins(lines):
    """Join YAML continuations and retain the last changed physical line of each pin."""
    pins = defaultdict(list)
    logical_line = ""
    changed_block = None
    anchor = None
    for text, block, line_number in lines:
        if not logical_line:
            changed_block = None
            anchor = None
        logical_line += text.lstrip()
        if block is not None:
            changed_block, anchor = block, line_number
        if IMAGE in logical_line and logical_line.endswith("\\"):
            # YAML double-quoted scalars discard the escaped newline and indentation.
            logical_line = logical_line[:-1]
            continue
        image_pin = IMAGE_PIN.search(logical_line)
        if image_pin and changed_block is not None:
            suffix = logical_line[image_pin.end():].split("#", 1)[0].rstrip()
            key = (changed_block, logical_line[:image_pin.start(1)], suffix)
            pins[key].append((image_pin[1], anchor))
        logical_line = ""
    return pins


def paired_bumps(removed, added):
    """Pair removed and added pins in order within each group of matching lines."""
    for key, old_digests in removed.items():
        new_pins = added[key]
        # Unequal counts leave it unclear which removed pin was replaced.
        if len(old_digests) != len(new_pins):
            continue
        for (old_digest, _), (new_digest, line) in zip(old_digests, new_pins):
            if old_digest != new_digest:
                yield old_digest, new_digest, line


def image_labels(digest):
    """Inspect a pinned image once and return its labels, or None on inspection failure."""
    try:
        image = command_json("skopeo", "inspect", "--no-tags", f"docker://{IMAGE}@{digest}")
        return image.get("Labels") or {}
    except COMMAND_ERRORS as error:
        LOGGER.warning("Could not inspect utils image %s: %s", digest, error)
        return None


def image_created(digest, labels):
    """Return the original creation label and a sortable timestamp, or None.

    The timestamp pairs a timezone-aware datetime with the fractional second
    so comparisons preserve the precision of the label.
    """
    if labels is None:
        return None
    try:
        label = labels.get(CREATED_LABEL)
        timestamp = TIMESTAMP.fullmatch(label or "")
        if timestamp:
            seconds, fraction, offset = timestamp.groups()
            # Preserve sub-microsecond precision in OCI timestamps.
            return label, (datetime.fromisoformat(seconds + offset), Decimal(fraction or "0"))
    except (TypeError, ValueError):
        pass
    LOGGER.warning("Missing or invalid %s label for %s", CREATED_LABEL, digest)
    return None


def source_revisions(labels_by_digest):
    """Resolve source SHAs from image labels, falling back to tags for unresolved digests."""
    revisions = {}
    for digest, labels in labels_by_digest.items():
        revision = (labels or {}).get(REVISION_LABEL)
        if isinstance(revision, str) and GIT_SHA.fullmatch(revision.lower()):
            revisions[digest] = revision.lower()

    # Inspect already supplied these SHAs. Only scan tags for unresolved images.
    unresolved = labels_by_digest.keys() - revisions.keys()
    if unresolved:
        revisions.update(tag_revisions(unresolved))
    return revisions


def tag_revisions(digests):
    """Map unresolved image digests to full Git SHA tags when the match is unique."""
    matches = defaultdict(set)
    try:
        tags = command_json("skopeo", "list-tags", f"docker://{IMAGE}")["Tags"] or []
        # The release publishes full SHAs alongside short SHAs and other tags.
        sha_tags = {tag for tag in tags if GIT_SHA.fullmatch(tag)}
        if not sha_tags:
            return {}
        # Quay returns tag-to-digest mappings in pages, saving an inspect per SHA tag.
        page = 1
        deadline = monotonic() + 60
        while monotonic() < deadline:
            url = f"https://quay.io/api/v1/repository/{SOURCE}/tag/"
            query = f"onlyActiveTags=true&limit=100&page={page}"
            with urlopen(f"{url}?{query}", timeout=10) as response:
                tag_page = json.load(response)
            for tag in tag_page["tags"]:
                digest = tag["manifest_digest"]
                if digest in digests and tag["name"] in sha_tags:
                    matches[digest].add(tag["name"])
            if not tag_page["has_additional"]:
                break
            page += 1
        else:
            LOGGER.warning("Timed out looking up utils Git SHA tags")
            return {}
    except COMMAND_ERRORS + (KeyError, TypeError) as error:
        LOGGER.warning("Could not resolve utils Git SHA tags: %s", error)
        return {}
    return {digest: next(iter(shas)) for digest, shas in matches.items() if len(shas) == 1}


def compare_revisions(old_sha, new_sha, per_page):
    """Compare the current image's source commit to the proposed image's commit."""
    try:
        return command_json(
            "gh", "api", f"repos/{SOURCE}/compare/{old_sha}...{new_sha}?per_page={per_page}"
        )
    except COMMAND_ERRORS as error:
        LOGGER.warning("Could not compare utils revisions %s and %s: %s",
                       old_sha, new_sha, error)
        return None


def commit_summary(old_sha, new_sha):
    """Return up to five commit subjects and a count of any remaining commits."""
    comparison = compare_revisions(old_sha, new_sha, per_page=5)
    if not comparison:
        return []
    # The API uses the merge base. Use the exact endpoint diff link for divergent SHAs.
    if comparison["status"] != "ahead":
        return []
    lines = []
    for commit in comparison["commits"]:
        subject = commit["commit"]["message"].partition("\n")[0]
        # Keep commit text from triggering GitHub mentions in the review comment.
        subject = html.escape(subject).replace("@", "&#64;")
        lines.append(f"- `{commit['sha'][:12]}` <code>{subject}</code>")
    remaining = comparison["total_commits"] - len(lines)
    if remaining:
        lines.append(f"- {remaining} more commits in the comparison")
    return lines


def image_is_older(old_created, new_created):
    """Compare image age only when both creation timestamps are valid."""
    return bool(old_created and new_created and new_created[1] < old_created[1])


def review_body(old_digest, new_digest, created, revisions):
    """Return the inline comment body and whether the replacement is older.

    The age check uses the creation labels independently of the Git SHA lookup.
    """
    old_created = created[old_digest]
    new_created = created[new_digest]
    is_older = image_is_older(old_created, new_created)
    old_sha = revisions.get(old_digest)
    new_sha = revisions.get(new_digest)
    lines = [COMMENT_MARKER, "**Release service utils image bump**"]
    if old_sha and new_sha:
        if old_sha == new_sha:
            lines.append(f"Both images were built from `{old_sha}`.")
        else:
            compare_url = f"https://github.com/{SOURCE}/compare/{old_sha}..{new_sha}"
            lines.append(f"[Compare utils changes (`{old_sha[:12]}` → `{new_sha[:12]}`)]"
                         f"({compare_url})")
            summary = commit_summary(old_sha, new_sha)
            if summary:
                lines.append("\n".join(summary))
    else:
        lines.append("Source comparison unavailable. Could not resolve both Git SHA tags.")
    if old_created and new_created:
        lines.append(f"Image creation time: `{old_created[0]}` → `{new_created[0]}`.")
        if is_older:
            lines.append("**The replacement image is older than the current image.**")
    else:
        lines.append("Image age check skipped. Both creation timestamps are required.")
    return "\n\n".join(lines), is_older


def find_bumps(endpoint):
    """Return one diff location for each digest pair replaced in an existing file."""
    # A catalog-wide bump can repeat the same pair across many files. Use the first line.
    bumps = {}
    for page in command_json("gh", "api", "--paginate", "--slurp", f"{endpoint}/files"):
        for changed_file in page:
            if changed_file["status"] not in {"modified", "renamed"}:
                continue
            for old_digest, new_digest, line in image_bumps(changed_file.get("patch", "")):
                bumps.setdefault((old_digest, new_digest), (changed_file["filename"], line))
    return bumps


def is_revert_commit(repository, head):
    """Check the PR head commit subject for the catalog's conventional revert prefix."""
    try:
        commit = command_json("gh", "api", f"repos/{repository}/commits/{head}")
        subject = commit["commit"]["message"].partition("\n")[0]
    except COMMAND_ERRORS + (KeyError,) as error:
        LOGGER.warning("Could not verify whether the PR head is a revert: %s", error)
        return False
    return bool(REVERT_SUBJECT.match(subject))


def clean_up_comments(repository, head, comment_pages):
    """Delete superseded workflow comments and return current comments for deduplication."""
    posted = set()
    for page in comment_pages:
        for comment in page:
            body = comment["body"]
            if (
                (comment.get("user") or {}).get("login") != "github-actions[bot]"
                or not body.startswith(COMMENT_MARKER + "\n")
            ):
                continue
            if comment["original_commit_id"] == head:
                posted.add((comment["path"], comment.get("original_line"), body))
                continue

            comment_id = comment["id"]
            try:
                command_json(
                    "gh", "api", "--method", "DELETE",
                    f"repos/{repository}/pulls/comments/{comment_id}",
                )
            except COMMAND_ERRORS as error:
                LOGGER.warning("Could not delete superseded utils comment %s: %s",
                               comment_id, error)
    return posted


def git_output(*args):
    """Read Git objects from the checkout without running external diff drivers."""
    return subprocess.check_output(["git", *args], text=True, errors="surrogateescape")


def merge_group_bumps(base, head):
    """Yield existing image pin replacements across the exact merge queue snapshot."""
    fields = iter(git_output("diff", "--name-status", "-z", "--diff-filter=MR",
                             "--find-renames", base, head).rstrip("\0").split("\0"))
    for status in fields:
        if not status:
            break
        old_path = next(fields)
        path = next(fields) if status.startswith("R") else old_path
        diff = git_output("diff", "--no-ext-diff", "--no-textconv",
                          f"{base}:{old_path}", f"{head}:{path}")
        for old_digest, new_digest, line in image_bumps(diff):
            yield old_digest, new_digest, path, line


def merge_group_revert(head, path, line):
    """Check the commit that introduced this line rather than the synthetic queue head."""
    try:
        blame = git_output("blame", "--line-porcelain", "-L", f"{line},{line}",
                           head, "--", path)
        summary = next(text[8:] for text in blame.splitlines() if text.startswith("summary "))
    except (OSError, subprocess.SubprocessError, StopIteration) as error:
        LOGGER.warning("Could not identify the commit for %r:%d: %s", path, line, error)
        return False
    return bool(REVERT_SUBJECT.match(summary))


def check_bumps(bumps, allows_downgrade):
    """Check every replacement and return failure if any downgrade is disallowed."""
    digests = {digest for old, new, _, _ in bumps for digest in (old, new)}
    labels_by_digest = {digest: image_labels(digest) for digest in digests}
    created = {digest: image_created(digest, labels)
               for digest, labels in labels_by_digest.items()}
    revisions = source_revisions(labels_by_digest)

    @cache
    def ancestry_problem(old_sha, new_sha):
        # Equal source SHAs already establish ancestry, even across different image builds.
        if old_sha == new_sha:
            return None
        comparison = compare_revisions(old_sha, new_sha, per_page=1)
        if comparison is None:
            return None
        status = comparison.get("status")
        if status in {"behind", "diverged"}:
            return f"utils source {new_sha} is {status} relative to {old_sha}"
        if status not in {"ahead", "identical"}:
            LOGGER.warning("Could not determine utils ancestry for %s → %s", old_sha, new_sha)
        return None

    failed = False
    for old, new, path, line in bumps:
        problems = []
        if image_is_older(created[old], created[new]):
            problems.append(f"image {new} was created before {old}")
        old_sha, new_sha = revisions.get(old), revisions.get(new)
        if old_sha and new_sha:
            problem = ancestry_problem(old_sha, new_sha)
            if problem:
                problems.append(problem)
        else:
            LOGGER.warning("Skipping utils ancestry check at %r:%d due to missing SHAs",
                           path, line)
        if not problems:
            continue

        details = ", ".join(problems)
        if allows_downgrade(path, line):
            LOGGER.info("Revert allows replacement at %r:%d (%s)", path, line, details)
        else:
            LOGGER.error("Disallowed utils image replacement at %r:%d (%s)",
                         path, line, details)
            failed = True
    return int(failed)


def main():
    """Check image age and ancestry or update inline PR comments."""
    logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    if "merge_group" in event:
        group = event["merge_group"]
        head = group["head_sha"]
        bumps = list(merge_group_bumps(group["base_sha"], head))
        return check_bumps(bumps, lambda path, line: merge_group_revert(head, path, line))

    pr = event["pull_request"]
    head = pr["head"]["sha"]
    repository = os.environ["GITHUB_REPOSITORY"]
    endpoint = f"repos/{repository}/pulls/{pr['number']}"
    # A newer push may have superseded this event while the run was queued.
    if command_json("gh", "api", endpoint)["head"]["sha"] != head:
        return 0

    bumps = find_bumps(endpoint)
    if os.environ["GITHUB_EVENT_NAME"] == "pull_request":
        replacements = [(old, new, path, line) for (old, new), (path, line) in bumps.items()]
        revert = cache(lambda: is_revert_commit(repository, head))
        return check_bumps(replacements, lambda _path, _line: revert())

    digests = {digest for pair in bumps for digest in pair}
    labels_by_digest = {digest: image_labels(digest) for digest in digests}
    created = {digest: image_created(digest, labels)
               for digest, labels in labels_by_digest.items()}
    revisions = source_revisions(labels_by_digest)
    reviews = []
    is_revert = None
    for (old_digest, new_digest), (path, line) in bumps.items():
        body, is_older = review_body(old_digest, new_digest, created, revisions)
        if is_older:
            # Only look up the commit for a confirmed downgrade, once per run.
            if is_revert is None:
                is_revert = is_revert_commit(repository, head)
            if is_revert:
                body += "\n\nDowngrade allowed because the PR head is a revert commit."
        reviews.append((path, line, body))

    try:
        existing = command_json("gh", "api", "--paginate", "--slurp", f"{endpoint}/comments")
        # Verify the head after listing comments so a canceled run cannot remove newer reviews.
        if command_json("gh", "api", endpoint)["head"]["sha"] != head:
            return 0
        posted = clean_up_comments(repository, head, existing)
        for path, line, body in reviews:
            if (path, line, body) in posted:
                continue
            # GitHub uses RIGHT for the added line on the PR head side of the diff.
            payload = json.dumps({
                "body": body, "commit_id": head, "path": path, "line": line, "side": "RIGHT",
            })
            command_json("gh", "api", "--method", "POST", f"{endpoint}/comments",
                         "--input", "-", payload=payload)
    except COMMAND_ERRORS as error:
        LOGGER.warning("Could not update utils image reviews: %s", error)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
