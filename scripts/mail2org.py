#!/usr/bin/env python3
"""Fetch emails from IMAP folders (e.g. To-Org) and append them as Org TODOs to inbox.org.

Zero third-party dependencies (Python 3 standard library only).
Passwords are read from macOS Keychain via `security find-generic-password`.
"""

from __future__ import annotations

import argparse
import email
import email.policy
import email.utils
import fcntl
import getpass
import hashlib
import html.parser
import imaplib
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any
from urllib.parse import quote


DEFAULT_CONFIG_PATH = Path.home() / ".config" / "mail2org" / "accounts.json"
DEFAULT_STATE_PATH = Path.home() / ".config" / "mail2org" / "seen_ids.json"
MAX_SEEN_IDS = 5000


class _HTMLTextExtractor(html.parser.HTMLParser):
    """Minimal stdlib HTML-to-plain-text extractor for HTML-only emails."""

    def __init__(self) -> None:
        super().__init__()
        self._skip_depth = 0
        self._chunks: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag in ("script", "style"):
            self._skip_depth += 1
        elif tag in ("br", "p", "div", "li", "tr"):
            self._chunks.append("\n")

    def handle_endtag(self, tag: str) -> None:
        if tag in ("script", "style") and self._skip_depth > 0:
            self._skip_depth -= 1
        elif tag in ("p", "div", "li", "tr"):
            self._chunks.append("\n")

    def handle_data(self, data: str) -> None:
        if self._skip_depth == 0:
            self._chunks.append(data)

    def get_text(self) -> str:
        return "".join(self._chunks)


def html_to_text(raw_html: str) -> str:
    parser = _HTMLTextExtractor()
    parser.feed(raw_html)
    parser.close()
    return parser.get_text()


def get_keychain_password(service: str, username: str) -> str:
    """Retrieve a password from macOS Keychain."""
    result = subprocess.run(
        ["security", "find-generic-password", "-s", service, "-a", username, "-w"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        err = result.stderr.strip() or f"exit code {result.returncode}"
        raise RuntimeError(
            f"Cannot read password from Keychain (service={service!r}, account={username!r}): {err}\n"
            f"Store it with: mail2org.py --set-password {service} {username}"
        )
    return result.stdout.rstrip("\r\n")


def set_keychain_password(service: str, username: str) -> None:
    """Interactively save or update a password in macOS Keychain."""
    password = getpass.getpass(f"App Password for {username} (service={service}): ")
    if not password:
        raise SystemExit("Aborted: empty password.")
    result = subprocess.run(
        ["security", "add-generic-password", "-U", "-s", service, "-a", username, "-w", password],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise SystemExit(f"Keychain error: {result.stderr.strip()}")
    print(f"Saved password in macOS Keychain (service={service}, account={username}).")


def clean_subject(raw_subject: str) -> str:
    """Normalize whitespace and strip redundant forward prefixes (Fwd:/Fw:/PD:)."""
    subject = " ".join((raw_subject or "").split()).strip()
    while True:
        updated = re.sub(r"^(?:fwd|fw|pd)\s*:\s*", "", subject, flags=re.IGNORECASE)
        if updated == subject:
            break
        subject = updated.strip()
    return subject or "(Bez tematu)"


def extract_body_preview(msg: email.message.EmailMessage, max_lines: int = 5, max_chars: int = 400) -> str:
    """Extract a short, Org-safe plain-text preview from an EmailMessage."""
    body_text = ""
    if msg.is_multipart():
        for part in msg.walk():
            if part.get_content_disposition() == "attachment":
                continue
            ctype = part.get_content_type()
            if ctype == "text/plain":
                try:
                    body_text = part.get_content()
                except Exception:
                    payload = part.get_payload(decode=True) or b""
                    body_text = payload.decode(part.get_content_charset() or "utf-8", errors="replace")
                break
        if not body_text:
            for part in msg.walk():
                if part.get_content_disposition() == "attachment":
                    continue
                if part.get_content_type() == "text/html":
                    try:
                        raw_html = part.get_content()
                    except Exception:
                        payload = part.get_payload(decode=True) or b""
                        raw_html = payload.decode(part.get_content_charset() or "utf-8", errors="replace")
                    body_text = html_to_text(raw_html)
                    break
    else:
        ctype = msg.get_content_type()
        try:
            content = msg.get_content()
        except Exception:
            payload = msg.get_payload(decode=True) or b""
            content = payload.decode(msg.get_content_charset() or "utf-8", errors="replace")
        body_text = html_to_text(content) if ctype == "text/html" else content

    preview_lines: list[str] = []
    total_chars = 0
    for raw_line in body_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line == "--":
            break
        if line.startswith(">"):
            continue
        # Prevent body text from being parsed as Org headings
        if re.match(r"^\*+\s", line):
            line = "," + line
        if total_chars + len(line) > max_chars and preview_lines:
            break
        if len(line) > max_chars:
            line = line[: max_chars - 1].rstrip() + "…"
        preview_lines.append(line)
        total_chars += len(line)
        if len(preview_lines) >= max_lines:
            break

    return "\n".join(preview_lines)


def format_mail_date(raw_date: str) -> str:
    """Format RFC 2822 Date header into a clean YYYY-MM-DD HH:MM string."""
    if not raw_date:
        return ""
    try:
        dt = email.utils.parsedate_to_datetime(raw_date)
        return dt.strftime("%Y-%m-%d %H:%M")
    except Exception:
        return " ".join(raw_date.split())


def compute_message_key(msg: email.message.EmailMessage, raw_bytes: bytes) -> str:
    """Return a stable deduplication key (Message-ID or SHA-256 fallback)."""
    msgid = (msg.get("Message-ID") or "").strip()
    if msgid:
        return msgid
    return "sha256:" + hashlib.sha256(raw_bytes).hexdigest()


def format_org_entry(
    msg: email.message.EmailMessage,
    account: dict[str, Any],
    preview_lines: int = 5,
) -> str:
    """Render an EmailMessage into a clean Org-mode TODO entry for inbox.org."""
    subject = clean_subject(str(msg.get("Subject", "")))
    sender = " ".join(str(msg.get("From", "")).split())
    mail_date = format_mail_date(str(msg.get("Date", "")))
    msgid = (msg.get("Message-ID") or "").strip()
    account_name = str(account.get("name", "mail"))

    extra_tags = account.get("tags", ["MAIL"])
    tag_str = ":" + ":".join(t.strip(":") for t in extra_tags if t.strip(":")) + ":" if extra_tags else ""

    lines = [f"* TODO {subject}" + (f" {tag_str}" if tag_str else "")]
    lines.append(":PROPERTIES:")
    if sender:
        lines.append(f":FROM: {sender}")
    if mail_date:
        lines.append(f":MAIL_DATE: {mail_date}")
    lines.append(f":ACCOUNT: {account_name}")
    if msgid:
        lines.append(f":MESSAGE_ID: {msgid}")
    lines.append(":END:")

    gmail_idx = account.get("gmail_account_index")
    if gmail_idx is not None and msgid:
        clean_id = msgid.strip("<>")
        gmail_url = f"https://mail.google.com/mail/u/{gmail_idx}/#search/rfc822msgid%3A{quote(clean_id, safe='')}"
        lines.append(f"[[{gmail_url}][Otwórz w Gmail]]")

    preview = extract_body_preview(msg, max_lines=preview_lines)
    if preview:
        lines.append(preview)

    return "\n".join(lines) + "\n"


def load_seen_ids(state_path: Path) -> list[str]:
    if not state_path.exists():
        return []
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        if isinstance(data, list):
            return [str(x) for x in data]
    except Exception:
        pass
    return []


def save_seen_ids(state_path: Path, seen_ids: list[str]) -> None:
    state_path.parent.mkdir(parents=True, exist_ok=True)
    trimmed = seen_ids[-MAX_SEEN_IDS:]
    tmp_path = state_path.with_suffix(".json.tmp")
    tmp_path.write_text(json.dumps(trimmed, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    tmp_path.replace(state_path)


def append_entries_to_inbox(inbox_path: Path, entries: list[str]) -> None:
    """Safely append Org entries to inbox.org using an exclusive file lock."""
    if not entries:
        return
    inbox_path.parent.mkdir(parents=True, exist_ok=True)
    with inbox_path.open("a+", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            fh.seek(0, 2)
            size = fh.tell()
            needs_leading_newline = False
            if size > 0:
                fh.seek(size - 1)
                needs_leading_newline = fh.read(1) != "\n"
            fh.seek(0, 2)
            if needs_leading_newline:
                fh.write("\n")
            for entry in entries:
                fh.write(entry)
            fh.flush()
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def _quote_mailbox(folder: str) -> str:
    escaped = folder.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def sync_account(
    account: dict[str, Any],
    seen_set: set[str],
    preview_lines: int,
    dry_run: bool,
    verbose: bool,
) -> tuple[list[str], list[str]]:
    """Fetch new emails from one IMAP account. Returns (org_entries, new_seen_keys)."""
    name = account["name"]
    host = account["imap_host"]
    port = int(account.get("imap_port", 993))
    username = account["username"]
    service = account.get("keychain_service", f"mail2org-{name}")
    folder = account.get("folder", "To-Org")
    after_action = account.get("after_action", "mark_read")
    archive_folder = account.get("archive_folder", "Archive")
    search_criteria = account.get("search_criteria", "ALL")

    password = get_keychain_password(service, username)

    entries: list[str] = []
    new_keys: list[str] = []

    with imaplib.IMAP4_SSL(host, port) as imap:
        imap.login(username, password)
        status, _ = imap.select(_quote_mailbox(folder), readonly=dry_run)
        if status != "OK":
            raise RuntimeError(f"[{name}] Cannot select IMAP folder {folder!r} (does it exist?)")

        status, data = imap.uid("search", None, search_criteria)
        if status != "OK":
            raise RuntimeError(f"[{name}] IMAP search failed in folder {folder!r}")

        uids = [u for u in (data[0] or b"").split() if u]
        if verbose:
            print(f"[{name}] Found {len(uids)} message(s) in {folder!r}.")

        need_expunge = False
        for uid in uids:
            status, msg_data = imap.uid("fetch", uid, "(BODY.PEEK[])")
            if status != "OK" or not msg_data:
                continue
            raw_bytes = None
            for part in msg_data:
                if isinstance(part, tuple) and len(part) >= 2 and isinstance(part[1], (bytes, bytearray)):
                    raw_bytes = bytes(part[1])
                    break
            if not raw_bytes:
                continue

            msg = email.message_from_bytes(raw_bytes, policy=email.policy.default)
            msg_key = compute_message_key(msg, raw_bytes)
            if msg_key in seen_set:
                if verbose:
                    print(f"[{name}] Skipping already seen: {clean_subject(str(msg.get('Subject', '')))}")
                continue

            entry = format_org_entry(msg, account, preview_lines=preview_lines)
            entries.append(entry)
            new_keys.append(msg_key)
            seen_set.add(msg_key)

            if dry_run:
                continue

            if after_action == "remove_from_folder":
                imap.uid("store", uid, "+FLAGS.SILENT", "(\\Seen \\Deleted)")
                need_expunge = True
            elif after_action == "move_to_archive":
                copy_status, _ = imap.uid("copy", uid, _quote_mailbox(archive_folder))
                if copy_status == "OK":
                    imap.uid("store", uid, "+FLAGS.SILENT", "(\\Seen \\Deleted)")
                    need_expunge = True
                else:
                    imap.uid("store", uid, "+FLAGS.SILENT", "(\\Seen)")
            else:
                # Default safe mode: mark as seen, leave in folder (deduped via seen_ids.json)
                imap.uid("store", uid, "+FLAGS.SILENT", "(\\Seen)")

        if need_expunge and not dry_run:
            imap.expunge()

    return entries, new_keys


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sync IMAP emails (To-Org) into Org inbox.org.")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG_PATH, help="Path to accounts.json")
    parser.add_argument("--state", type=Path, default=DEFAULT_STATE_PATH, help="Path to seen_ids.json")
    parser.add_argument("--account", help="Only sync the named account")
    parser.add_argument("--dry-run", action="store_true", help="Preview without writing or changing IMAP state")
    parser.add_argument("--verbose", action="store_true", help="Print progress details")
    parser.add_argument(
        "--set-password",
        nargs=2,
        metavar=("SERVICE", "USERNAME"),
        help="Store an IMAP App Password in macOS Keychain and exit",
    )
    args = parser.parse_args(argv)

    if args.set_password:
        set_keychain_password(args.set_password[0], args.set_password[1])
        return 0

    if not args.config.exists():
        print(
            f"Config file not found: {args.config}\n"
            f"Copy scripts/mail2org-accounts.example.json to {args.config} and fill in your accounts.",
            file=sys.stderr,
        )
        return 1

    config = json.loads(args.config.read_text(encoding="utf-8"))
    inbox_path = Path(config.get("inbox_file", "~/Library/CloudStorage/Dropbox/org/gtd/inbox.org")).expanduser()
    preview_lines = int(config.get("preview_lines", 5))
    accounts = config.get("accounts", [])
    if args.account:
        accounts = [a for a in accounts if a.get("name") == args.account]
        if not accounts:
            print(f"No account named {args.account!r} in {args.config}", file=sys.stderr)
            return 1

    seen_list = load_seen_ids(args.state)
    seen_set = set(seen_list)
    total_added = 0
    errors = 0

    for account in accounts:
        if account.get("enabled", True) is False:
            continue
        try:
            entries, new_keys = sync_account(
                account=account,
                seen_set=seen_set,
                preview_lines=preview_lines,
                dry_run=args.dry_run,
                verbose=args.verbose,
            )
            if args.dry_run:
                for entry in entries:
                    print("--- DRY RUN ENTRY ---")
                    print(entry.rstrip())
            else:
                if entries:
                    append_entries_to_inbox(inbox_path, entries)
                    seen_list.extend(new_keys)
                    save_seen_ids(args.state, seen_list)
            total_added += len(entries)
        except Exception as exc:
            errors += 1
            print(f"ERROR [{account.get('name', '?')}]: {exc}", file=sys.stderr)

    if args.dry_run:
        print(f"Dry run complete: {total_added} new email(s) would be added to {inbox_path}.")
    else:
        print(f"mail2org: added {total_added} new email(s) to {inbox_path}.")

    return 1 if errors and total_added == 0 else 0


if __name__ == "__main__":
    raise SystemExit(main())
