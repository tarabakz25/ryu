"""Compare two recorded-case JSONL files (`ryu record` vs `ryu-mac record`).

Spans must agree on ordinary, pool (text, value, words) and slots; values are
compared with a tolerance because the two sides print f32 differently.

    uv run --project python python python/compare_records.py A.jsonl B.jsonl
"""

import json
import sys

TOLERANCE = 1e-4


def words(items):
    return [(w["surface"], w.get("reading", ""), w["value"]) for w in items]


def same_words(a, b):
    return len(a) == len(b) and all(
        x[0] == y[0] and x[1] == y[1] and abs(x[2] - y[2]) <= TOLERANCE for x, y in zip(a, b)
    )


def span_differences(a, b):
    found = []
    if a["ordinary"] != b["ordinary"]:
        found.append("ordinary")
    pa, pb = a["pool"], b["pool"]
    if len(pa) != len(pb) or any(
        x["text"] != y["text"]
        or abs(x["value"] - y["value"]) > TOLERANCE
        or not same_words(words(x["words"]), words(y["words"]))
        for x, y in zip(pa, pb)
    ):
        found.append("pool")
    sa, sb = a["slots"], b["slots"]
    if len(sa) != len(sb) or any(not same_words(words(x), words(y)) for x, y in zip(sa, sb)):
        found.append("slots")
    return found


def load(path):
    with open(path, encoding="utf-8") as f:
        return {case["id"]: case for case in map(json.loads, filter(str.strip, f))}


def main():
    left, right = load(sys.argv[1]), load(sys.argv[2])
    if left.keys() != right.keys():
        print(f"case ids differ: {len(left.keys() - right.keys())} only left, "
              f"{len(right.keys() - left.keys())} only right")
    mismatched = 0
    for case_id in sorted(left.keys() & right.keys()):
        differences = span_differences(left[case_id]["spans"][0], right[case_id]["spans"][0])
        if differences:
            mismatched += 1
            if mismatched <= 10:
                print(case_id, left[case_id]["reading"], differences)
    total = len(left.keys() & right.keys())
    print(f"{total - mismatched}/{total} cases identical")
    sys.exit(1 if mismatched else 0)


if __name__ == "__main__":
    main()
