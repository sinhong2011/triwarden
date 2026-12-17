#!/usr/bin/env python3
"""Fill a dev account with a large vault that trips every Watchtower check, for performance work (issue #296).

    python3 seed_watchtower.py http://127.0.0.1:28880 [--email bulk@chiikawarden.test] [--count 600]

Registers the account if needed (dev password, PBKDF2 600k) and imports `--count` logins plus some cards in one
request: weak passwords, reused-password groups, http:// sites, duplicate logins, sites with two-step login
available, passwords unchanged for years, and expiring cards, with strong unique logins in between. Every value
is synthetic. Run it again to add another batch.
"""
from __future__ import annotations

import argparse
import random
import secrets
import string
import sys
from datetime import datetime, timedelta, timezone

from seed import Server, enc

# Real domains so favicons and the 2fa.directory lookup behave as they do in a real vault.
TWO_FACTOR_SITES = ["github.com", "google.com", "amazon.com", "dropbox.com", "facebook.com", "twitter.com",
                    "slack.com", "discord.com", "reddit.com", "paypal.com", "stripe.com", "gitlab.com",
                    "linkedin.com", "microsoft.com", "apple.com", "atlassian.com", "digitalocean.com",
                    "cloudflare.com", "npmjs.com", "twitch.tv", "zoom.us", "notion.so", "figma.com", "heroku.com"]
PLAIN_SITES = [f"shop{i}.example.com" for i in range(60)] + [f"forum{i}.example.org" for i in range(60)] + \
              [f"service{i}.example.net" for i in range(60)]
WEAK = ["123456", "password", "qwerty", "letmein", "dragon", "monkey", "sunshine", "iloveyou", "abc123",
        "football", "Summer2020", "welcome1", "admin", "passw0rd", "hunter2"]


def strong() -> str:
    alphabet = string.ascii_letters + string.digits + "!@#$%^&*-_"
    return "".join(secrets.choice(alphabet) for _ in range(20))


def iso(d: datetime) -> str:
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("server")
    ap.add_argument("--ca")
    ap.add_argument("--email", default="bulk@chiikawarden.test")
    ap.add_argument("--count", type=int, default=600)
    ap.add_argument("--seed", type=int, default=296)
    args = ap.parse_args()
    rng = random.Random(args.seed)
    kdf = {"kdf": 0, "kdfIterations": 600_000}
    srv = Server(args.server, args.ca)
    srv.register(args.email, "Bulk", kdf)
    sess = srv.login(args.email, kdf)
    k = sess.user_key
    now = datetime.now(timezone.utc)

    def login(name, user, pw, uri, *, totp=None, old=False):
        login = {"username": enc(user, k), "password": enc(pw, k), "totp": enc(totp, k) if totp else None,
                 "uris": [{"uri": enc(uri, k), "match": None}]}
        body = {"type": 1, "name": enc(name, k), "notes": None, "favorite": False, "folderId": None,
                "organizationId": None, "login": login}
        if old:
            then = now - timedelta(days=rng.randint(3 * 365 + 30, 8 * 365))
            login["passwordRevisionDate"] = iso(then)
            body["passwordHistory"] = [{"password": enc(strong(), k), "lastUsedDate": iso(then)}]
        return body

    ciphers = []
    reuse_pool = [strong() for _ in range(40)]  # shared by groups of 2–7
    for i in range(args.count):
        roll = rng.random()
        user = f"user{i}@chiikawarden.test" if rng.random() < 0.7 else f"usagi{i % 37}"
        if roll < 0.18:   # weak
            site = rng.choice(PLAIN_SITES)
            ciphers.append(login(f"Weak {i} – {site}", user, rng.choice(WEAK) + str(i % 7), f"https://{site}"))
        elif roll < 0.40:  # reused across different sites
            site = rng.choice(PLAIN_SITES + TWO_FACTOR_SITES)
            ciphers.append(login(f"Reused {i} – {site}", user, reuse_pool[i % len(reuse_pool)], f"https://{site}"))
        elif roll < 0.48:  # http:// public site
            site = rng.choice(PLAIN_SITES)
            ciphers.append(login(f"Insecure {i} – {site}", user, strong(), f"http://{site}/login"))
        elif roll < 0.58:  # duplicates: same site and username, saved 2–3 times
            site = rng.choice(PLAIN_SITES)
            pw = strong()
            for copy in range(rng.randint(2, 3)):
                ciphers.append(login(f"Duplicate {i}.{copy} – {site}", f"dup{i}", pw if copy == 0 else strong(),
                                     f"https://www.{site}" if copy else f"https://{site}"))
        elif roll < 0.72:  # two-step login available, no code saved
            site = rng.choice(TWO_FACTOR_SITES)
            ciphers.append(login(f"{site.split('.')[0].title()} {i}", user, strong(), f"https://{site}"))
        elif roll < 0.85:  # unchanged for years
            site = rng.choice(PLAIN_SITES)
            ciphers.append(login(f"Old {i} – {site}", user, strong(), f"https://{site}", old=True))
        else:              # healthy
            site = rng.choice(PLAIN_SITES)
            ciphers.append(login(f"Healthy {i} – {site}", user, strong(), f"https://{site}",
                                 totp="JBSWY3DPEHPK3PXP" if rng.random() < 0.3 else None))
    for i in range(30):    # cards: expired, expiring soon, fine
        exp = now + timedelta(days=rng.randint(-400, 900))
        ciphers.append({"type": 3, "name": enc(f"Card {i}", k), "favorite": False, "folderId": None,
                        "organizationId": None,
                        "card": {"cardholderName": enc("Bulk Tester", k), "brand": enc("Visa", k),
                                 "number": enc("4111111111111111", k), "expMonth": enc(str(exp.month), k),
                                 "expYear": enc(str(exp.year), k), "code": enc("123", k)}})

    for start in range(0, len(ciphers), 500):  # servers cap one import's size
        batch = [sess.cipher(c) for c in ciphers[start:start + 500]]
        sess.req("POST", "api/ciphers/import", json={"ciphers": batch, "folders": [], "folderRelationships": []})
    print(f"  ✓ {args.email}: imported {len(ciphers)} items (vault now has {sess.cipher_count()})")


if __name__ == "__main__":
    sys.exit(main())
