#!/usr/bin/env python3
"""What a Claude Code session has used so far, in US dollars at Claude's list prices.

Usage: session_cost.py <transcript.jsonl>
Prints a plain number, or nothing when it can't be worked out.

Claude Code writes its own running total into the transcript only now and then, and a
short session can end without one. So: its last total, plus the replies since, priced
from their recorded token counts. A reply from a model that isn't listed below leaves
the whole cost out: a missing figure is visible in Koliseum, a wrong one isn't.
This is usage, not a bill.
"""
import glob
import json
import sys

# Dollars per million tokens: input, output, cache read. Writing to the cache costs
# 1.25 times the input price for 5 minutes and twice the input price for an hour.
PRICES = {
    "claude-fable-5-2": (8, 40, 0.2),
    "claude-opus-5-6": (4, 20, 0.2),
    "claude-opus-5-5": (4, 20, 0.2),
    "claude-sonnet-5-6": (2, 10, 0.1),
    "claude-sonnet-5-5": (2, 10, 0.1),
    "claude-haiku-5-5": (0.1, 0.5, 0.01),
}
# A request with a longer prompt than this costs that many times as much.
LONG = {"claude-haiku-5-5": (100_000, 5)}


def entries(path):
    with open(path, encoding="utf-8", errors="replace") as lines:
        for line in lines:
            # Transcripts reach 100 MB; only these lines are worth parsing.
            if '"usage"' not in line and '"cost-state"' not in line:
                continue
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if isinstance(entry, dict):
                yield entry


def price(message):
    use = message["usage"]
    cost_in, cost_out, cost_read = PRICES[message["model"]]
    written = use.get("cache_creation_input_tokens") or 0
    hour = (use.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0
    fresh, read = use.get("input_tokens") or 0, use.get("cache_read_input_tokens") or 0
    limit, times = LONG.get(message["model"], (float("inf"), 1))
    return (fresh * cost_in + (use.get("output_tokens") or 0) * cost_out + read * cost_read
            + hour * cost_in * 2 + (written - hour) * cost_in * 1.25) / 1e6 \
        * (times if fresh + read + written > limit else 1)


def session_cost(path):
    total, since, replies = 0.0, "", {}

    def note(entry):
        message = entry.get("message")
        if entry.get("type") == "assistant" and isinstance(message, dict) \
                and message.get("usage") and message.get("model") != "<synthetic>":
            # A reply is written once per part, each time with its count so far.
            replies[message.get("id")] = message
            return entry.get("timestamp") or ""
        return ""

    latest = ""
    for entry in entries(path):
        if entry.get("type") == "cost-state":
            if entry.get("hasUnknownModelCost"):
                return None
            total, since = float(entry["totalCostUSD"]), latest
            replies.clear()
        else:
            latest = max(latest, note(entry))
    # Subagents write their own files. Their earlier replies are in the total already.
    for helper in glob.glob(glob.escape(path[: -len(".jsonl")]) + "/subagents/*.jsonl"):
        for entry in entries(helper):
            if (entry.get("timestamp") or "") > since:
                note(entry)
    if any(m.get("model") not in PRICES for m in replies.values()):
        return None
    return total + sum(price(m) for m in replies.values())


if __name__ == "__main__":
    try:
        cost = session_cost(sys.argv[1])
    except (IndexError, OSError, KeyError, TypeError, ValueError):
        cost = None
    if cost:
        print(f"{cost:.4f}")
