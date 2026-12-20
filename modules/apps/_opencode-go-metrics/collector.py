"""OpenCode Go quota, prices and per-model limits into a .prom file.

See modules/apps/opencode-go-metrics.nix for what reads it and
README.md beside this file for the hand-kept capability data.
"""

import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import UTC, datetime, timedelta

OUT = os.environ["TEXTFILE_OUT"]
CAPABILITY_FILE = os.environ["CAPABILITY_FILE"]
ALIASES_FILE = os.environ["ALIASES_FILE"]
BASE_URL = os.environ.get("OPENCODE_GO_URL", "https://opencode.ai/inference/go/v1")
TIMEOUT = 20

# Each window's limit as a share of the monthly allowance, from the
# OpenCode Go docs. `percent` in /usage is a share of the window's own
# limit (checked against the API: one spend of 1.2% of a model's
# monthly limit read rolling 6, weekly 2, monthly 1), so the dashboard
# needs these to turn a window's percent into allowance left.
WINDOW_SHARE = {"rolling": 0.2, "weekly": 0.5, "monthly": 1.0}

# capability.json tier names, as the number the tier gauge carries.
TIER_RANK = {"fast": 1, "workhorse": 2, "strong": 3, "frontier": 4}

# How far ahead to look for a model's next price change. Multiplier
# rules key on UTC weekday and time of day, so a week covers every
# state a rule can reach.
SCHEDULE_HORIZON_MINUTES = 7 * 24 * 60

# utc_hours operators in a price-multiplier rule. Zero-padded "HH:MM"
# strings order the same as the times they name.
HOUR_OPS = {
    "gte": lambda now, v: now >= v,
    "gt": lambda now, v: now > v,
    "lt": lambda now, v: now < v,
    "lte": lambda now, v: now <= v,
}

rows = {}
source_up = {}


def warn(msg):
    print(f"opencode-go-metrics: {msg!s}", file=sys.stderr)


def emit(metric, help_text, labels, value):
    rows.setdefault(metric, (help_text, []))[1].append((labels, value))


def label_str(labels):
    def esc(v):
        return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")

    if not labels:
        return ""
    return (
        "{" + ",".join(f'{k!s}="{esc(v)!s}"' for k, v in sorted(labels.items())) + "}"
    )


def read_key():
    """The Go API key, read fresh each run so a rotation needs no restart."""
    path = os.environ.get("OPENCODE_API_KEY_FILE")
    if path:
        with open(path) as fh:
            return fh.read().strip()
    key = os.environ.get("OPENCODE_API_KEY", "").strip()
    if not key:
        raise RuntimeError("set OPENCODE_API_KEY_FILE or OPENCODE_API_KEY")
    return key


def get(path, key):
    req = urllib.request.Request(
        BASE_URL + path,
        headers={
            "Authorization": f"Bearer {key!s}",
            "Accept": "application/json",
            # Cloudflare in front of opencode.ai refuses urllib's default
            # User-Agent (error 1010).
            "User-Agent": "opencode-go-metrics/1",
        },
    )
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        return json.loads(resp.read().decode())


def fetch(source, path, key):
    """GET one source, recording opencode_go_source_up; None on failure."""
    if key is None:
        source_up[source] = 0
        return None
    try:
        body = get(path, key)
    except urllib.error.HTTPError as e:
        # 401: bad key. 403 EntitlementError: no Go subscription.
        detail = e.read().decode(errors="replace")[:200]
        warn(f"{source!s}: HTTP {e.code!s} {detail!s}")
        body = None
    except (OSError, ValueError) as e:
        warn(f"{source!s}: {e!s}")
        body = None
    source_up[source] = 0 if body is None else 1
    return body


def parse_time(text):
    return datetime.fromisoformat(text).timestamp()


def usage_metrics(body):
    windows = body["usage"]
    for window, share in WINDOW_SHARE.items():
        w = windows.get(window)
        if w is None:
            warn(f"usage: no {window!s} window in the response")
            continue
        labels = {"window": window}
        emit(
            "opencode_go_usage_percent",
            "Share of this window's own limit used, 0-100, from /usage.",
            labels,
            w["percent"],
        )
        emit(
            "opencode_go_rate_limited",
            "1 while /usage reports this window as rate-limited.",
            labels,
            1 if w["status"] == "rate-limited" else 0,
        )
        emit(
            "opencode_go_resets_at_seconds",
            "When this window resets, as Unix time.",
            labels,
            parse_time(w["resetsAt"]),
        )
        emit(
            "opencode_go_window_share",
            "This window's limit as a share of the monthly allowance.",
            labels,
            share,
        )


def condition_holds(cond, now):
    """Evaluate one /v1/models price-multiplier `when` clause at `now`.

    Every key of a clause must hold. Raises ValueError on a key or
    operator this collector does not know, so a new rule shape drops
    the model's multiplier instead of reporting a wrong one.
    """
    for key, arg in cond.items():
        if key == "any":
            ok = any(condition_holds(c, now) for c in arg)
        elif key == "all":
            ok = all(condition_holds(c, now) for c in arg)
        elif key == "utc_days":
            day = now.strftime("%a").lower()
            if set(arg) != {"in"}:
                raise ValueError(f"utc_days operator {sorted(arg)!s}")
            ok = day in arg["in"]
        elif key == "utc_hours":
            if not set(arg) <= set(HOUR_OPS):
                raise ValueError(f"utc_hours operator {sorted(arg)!s}")
            hhmm = now.strftime("%H:%M")
            ok = all(HOUR_OPS[op](hhmm, v) for op, v in arg.items())
        else:
            raise ValueError(f"condition {key!s}")
        if not ok:
            return False
    return True


def price_multiplier(cost, now):
    """Product of every multiplier rule in force at `now`; 1 when none is."""
    factor = 1.0
    for rule in cost.get("multipliers") or []:
        if condition_holds(rule["when"], now):
            factor *= rule["factor"]
    return factor


def multiplier_schedule(cost, now):
    """Look one week ahead from `now`, a minute at a time.

    Rules have minute resolution, so no change falls between samples.
    Returns ((time, factor) of the next change or None, lowest factor,
    highest factor), counting the current factor in both bounds.
    """
    start = now.replace(second=0, microsecond=0)
    current = price_multiplier(cost, now)
    lowest = highest = current
    next_change = None
    for minute in range(1, SCHEDULE_HORIZON_MINUTES + 1):
        t = start + timedelta(minutes=minute)
        factor = price_multiplier(cost, t)
        lowest, highest = min(lowest, factor), max(highest, factor)
        if next_change is None and factor != current:
            next_change = (t, factor)
    return next_change, lowest, highest


def price_metrics(model, cost, now):
    text = cost.get("text") or {}
    inp = text.get("input") or {}
    out = text.get("output") or {}
    cache = inp.get("cache") or {}
    prices = [
        ({"kind": "input"}, inp.get("price")),
        ({"kind": "output"}, out.get("price")),
        ({"kind": "cache_read"}, cache.get("read")),
    ]
    write = cache.get("write")
    if isinstance(write, dict):
        # Priced per cache lifetime ("5m", "1h", "30m", "12h").
        prices += [({"kind": "cache_write", "ttl": ttl}, p) for ttl, p in write.items()]
    else:
        prices.append(({"kind": "cache_write"}, write))
    for labels, price in prices:
        if price is None:
            continue
        emit(
            "opencode_go_model_price_dollars_per_mtok",
            "List price per million text tokens, before any multiplier, from /v1/models.",
            {"model": model, **labels},
            price,
        )
    try:
        factor = price_multiplier(cost, now)
    except (KeyError, TypeError, ValueError) as e:
        warn(
            f"models: {model!s}: unknown price-multiplier rule ({e!s}); multiplier omitted"
        )
        return
    emit(
        "opencode_go_model_price_multiplier",
        "Multiplier on this model's list price right now (peak-hour pricing); 1 when no rule applies.",
        {"model": model},
        factor,
    )
    if not cost.get("multipliers"):
        return
    # The rules evaluated once above, so these cannot raise.
    next_change, lowest, highest = multiplier_schedule(cost, now)
    labels = {"model": model}
    emit(
        "opencode_go_model_price_multiplier_offpeak",
        "Lowest multiplier on this model's list price over the coming week; only for models with time-of-day pricing.",
        labels,
        lowest,
    )
    emit(
        "opencode_go_model_price_multiplier_peak",
        "Highest multiplier on this model's list price over the coming week; only for models with time-of-day pricing.",
        labels,
        highest,
    )
    if next_change is not None:
        at, factor_after = next_change
        emit(
            "opencode_go_model_price_multiplier_next_change_seconds",
            "When this model's price multiplier next changes, as Unix time.",
            labels,
            at.timestamp(),
        )
        emit(
            "opencode_go_model_price_multiplier_next",
            "This model's price multiplier after its next change.",
            labels,
            factor_after,
        )


def model_metrics(body, now):
    models = {}
    for m in body["data"]:
        mid = m["id"]
        models[mid] = m
        emit(
            "opencode_go_model_info",
            "One series per model /v1/models lists, carrying its display name and type.",
            {"model": mid, "name": m.get("name", mid), "type": m.get("type", "")},
            1,
        )
        limit = ((m.get("go") or {}).get("monthly_usage") or {}).get("go")
        if limit:
            emit(
                "opencode_go_model_monthly_limit_dollars",
                "This model's monthly list-price dollar limit on the Go plan, from /v1/models.",
                {"model": mid},
                limit,
            )
        if m.get("cost"):
            price_metrics(mid, m["cost"], now)
    return models


def capability_metrics(listed):
    """Join the hand-kept capability data onto the models /v1/models lists.

    `listed` is None when /v1/models failed: availability is then
    unknown and left out rather than reported as 0.
    """
    with open(CAPABILITY_FILE) as fh:
        capability = json.load(fh)
    with open(ALIASES_FILE) as fh:
        aliases = json.load(fh)["models"]

    for model, entry in sorted(capability["models"].items()):
        if listed is not None:
            emit(
                "opencode_go_model_available",
                "1 if /v1/models lists this capability.json model, 0 if it no longer does.",
                {"model": model},
                1 if model in listed else 0,
            )
        tier = entry.get("tier")
        if tier is not None:
            emit(
                "opencode_go_model_capability_tier",
                "Capability tier from capability.json: 1 fast, 2 workhorse, 3 strong, 4 frontier.",
                {"model": model, "tier": tier, "basis": entry["basis"]},
                TIER_RANK[tier],
            )

    for source, scores in sorted(capability["scores"].items()):
        by_name = scores["models"]
        for model, names in sorted(aliases.items()):
            name = names.get(source)
            if name is None:
                continue
            if name not in by_name:
                warn(
                    f"aliases.json maps {model!s} to {name!r}, which {source!s} has no score for"
                )
                continue
            for metric, value in sorted(by_name[name].items()):
                emit(
                    "opencode_go_model_capability_score",
                    "A published benchmark score for this model, from capability.json.",
                    {"model": model, "source": source, "metric": metric},
                    value,
                )

    if listed is not None:
        for model in sorted(set(listed) - set(capability["models"])):
            warn(f"{model!s} is listed by /v1/models but missing from capability.json")
        for model in sorted(set(aliases) - set(capability["models"])):
            warn(f"aliases.json names {model!s}, which capability.json does not")


def previous_success():
    """Last fully successful run, as the previous .prom recorded it.

    Read back from the file this run replaces, so the collector keeps
    no state of its own. 0 (never) when there is none, for example
    after a reboot rolls the textfile directory back.
    """
    prefix = "opencode_go_last_success_timestamp_seconds "
    try:
        with open(OUT) as fh:
            for line in fh:
                if line.startswith(prefix):
                    return float(line[len(prefix) :])
    except (OSError, ValueError):
        pass
    return 0.0


def write_prom():
    # Atomic write via tempfile + rename, so node_exporter never reads
    # a half-written file.
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(OUT), prefix=".opencode-go.prom.")
    with os.fdopen(fd, "w") as fh:
        for metric in sorted(rows):
            help_text, samples = rows[metric]
            fh.write(f"# HELP {metric!s} {help_text!s}\n")
            fh.write(f"# TYPE {metric!s} gauge\n")
            for labels, value in samples:
                fh.write(f"{metric!s}{label_str(labels)!s} {float(value)!r}\n")
    os.chmod(tmp, 0o644)
    os.rename(tmp, OUT)


def main():
    now = datetime.now(UTC)
    last_success = previous_success()

    key_error = None
    try:
        key = read_key()
    except (OSError, RuntimeError) as e:
        key, key_error = None, e
        warn(f"cannot read the API key: {e!s}")

    # A response in an unexpected shape counts as the source being down.
    # Its series may be partly written; source_up 0 says not to trust them.
    usage = fetch("usage", "/usage", key)
    if usage is not None:
        try:
            usage_metrics(usage)
        except (KeyError, TypeError, ValueError) as e:
            warn(f"usage: unexpected response shape ({e!r})")
            source_up["usage"] = 0

    listed = None
    models = fetch("models", "/models", key)
    if models is not None:
        try:
            listed = model_metrics(models, now)
        except (KeyError, TypeError, ValueError) as e:
            warn(f"models: unexpected response shape ({e!r})")
            source_up["models"] = 0

    capability_metrics(listed)

    if all(source_up.values()):
        last_success = time.time()
    for source, up in sorted(source_up.items()):
        emit(
            "opencode_go_source_up",
            "1 if this source answered on the last run.",
            {"source": source},
            up,
        )
    emit(
        "opencode_go_last_success_timestamp_seconds",
        "Unix time of the last run in which every source answered; 0 if none has since the textfile directory was last emptied.",
        {},
        last_success,
    )
    write_prom()

    # An unreadable key is configuration, not a flaky upstream: fail
    # the unit as well, after publishing source_up 0.
    if key_error is not None:
        sys.exit(1)


main()
