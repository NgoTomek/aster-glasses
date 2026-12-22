"""Build tables for RESULTS.md from results/*.jsonl (no network, no key)."""
import json
import math
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
RES = HERE / "results"
sys.path.insert(0, str(HERE.parent.parent / "backend"))
import ai_backend  # noqa: E402


def pct(vals, q):
    vals = sorted(v for v in vals if v is not None)
    if not vals:
        return None
    k = (len(vals) - 1) * q
    lo, hi = math.floor(k), math.ceil(k)
    return round(vals[lo] + (vals[hi] - vals[lo]) * (k - lo))


def mp(vals):
    v = [x for x in vals if x is not None]
    return f"{pct(v, .5)} / {pct(v, .9)} (n={len(v)})" if v else "n/a (n=0)"


def words(s):
    return len(re.findall(r"[\w'£$%.-]+", s or ""))


def load(name):
    p = RES / name
    if not p.exists():
        return []
    return [json.loads(x) for x in p.read_text().splitlines() if x.strip()]


def short(m):
    return "mini" if m.endswith("mini") else "full"


def latency_table(calls):
    out = ["| Model | VAD | Audio | Calls | Turns | End of speech → first audible (median / p90) | VAD delay → `speech_stopped` | "
           "→ `response.created` | `response.created` → first audible | → `output_audio_buffer.started` | → `response.done` | Pass |",
           "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    groups = {}
    for c in calls:
        groups.setdefault((short(c["model"]), c["vad"], c["hfp8k"]), []).append(c)
    for (m, v, h), cs in groups.items():
        ts = [t for c in cs for t in c["turns"] if not t.get("barge")]
        rc2a = [t["first_audible_ms"] - t["response_created_ms"] for t in ts
                if t["first_audible_ms"] is not None and t["response_created_ms"] is not None]
        npass = sum(1 for c in cs if c["pass"].get("pass"))
        out.append(f"| {m} | {v} | {'hfp8k approx' if h else '24 kHz say'} | {len(cs)} | {len(ts)} | "
                   f"{mp([t['first_audible_ms'] for t in ts])} | {mp([t['vad_delay_ms'] for t in ts])} | "
                   f"{mp([t['response_created_ms'] for t in ts])} | {mp(rc2a)} | "
                   f"{mp([t['output_audio_buffer_started_ms'] for t in ts])} | {mp([t['response_done_ms'] for t in ts])} | "
                   f"{npass}/{len(cs)} |")
    return "\n".join(out)


def turn_table(calls):
    out = ["| Model | VAD | Audio | Step | User transcript (server) | Reply | Words | VAD | First audible |",
           "|---|---|---|---|---|---|---|---|---|"]
    for c in calls:
        for t in c["turns"]:
            out.append(f"| {short(c['model'])} | {c['vad']} | {'hfp8k' if c['hfp8k'] else '24k'} | {t['step']} | "
                       f"{t['user_transcript']!s:.60} | {t['assistant_transcript'].replace('|', '/')[:90]} | "
                       f"{words(t['assistant_transcript'])} | {t['vad_delay_ms']} | {t['first_audible_ms']} |")
    return "\n".join(out)


def setup_table(calls):
    rc = [c["timing"].get("realtime_call_ms") for c in calls]
    dc = [c["timing"].get("call_to_dc_open_ms") for c in calls]
    sc = [c["timing"].get("call_to_session_created_ms") for c in calls]
    hu = [c["timing"].get("hangup_ms") for c in calls]
    hang = {}
    for c in calls:
        hang[c.get("hangup")] = hang.get(c.get("hangup"), 0) + 1
    return ("| Step | median / p90 (n) |\n|---|---|\n"
            f"| `realtime_call` POST (SDP offer → answer) | {mp(rc)} |\n"
            f"| POST start → data channel open | {mp(dc)} |\n"
            f"| POST start → `session.created` | {mp(sc)} |\n"
            f"| `realtime_hangup` | {mp(hu)} |\n\n"
            f"Hangup results: {hang}")


def scenario_section(calls):
    out = []
    for c in calls:
        p = c["pass"]
        out.append(f"### {c['scenario']} ({short(c['model'])}, {c['vad']}{', hfp8k' if c['hfp8k'] else ''}): "
                   f"**{'PASS' if p.get('pass') else 'FAIL'}**\n")
        out.append(f"- Judge: {p.get('why')}")
        out.append(f"- Session {c['session_seconds']} s, ~${c['est_cost_usd']}, hangup `{c.get('hangup')}`")
        for t in c["turns"]:
            out.append(f"- Step {t['step']} said: \"{t['text']}\"; heard as \"{t['user_transcript']}\"")
            out.append(f"  - Reply ({words(t['assistant_transcript'])} words): \"{t['assistant_transcript']}\"")
            out.append(f"  - VAD {t['vad_delay_ms']} ms, created {t['response_created_ms']} ms, first audible "
                       f"{t['first_audible_ms']} ms, done {t['response_done_ms']} ms; tools {t['tools']}; responses "
                       f"{[(r['status'], r['calls']) for r in t['responses']]}")
            if t.get("barge"):
                out.append(f"  - Barge-in: {t['barge']}")
        for r in c["tools"]:
            line = f"- Tool `{r['name']}` at {r['t_ms']} ms: args `{json.dumps(r.get('args'))}`; decision {r.get('decision')}"
            if r["name"] == "show_card":
                line += f"; schema errors {r.get('schema_errors')}"
            out.append(line)
        out.append("")
    return "\n".join(out)


def card_lengths(calls):
    rows = ["| Scenario | Field | Value | Length | Limit |", "|---|---|---|---|---|"]
    props = ai_backend.SHOW_CARD_TOOL["parameters"]["properties"]
    for c in calls:
        for r in c["tools"]:
            if r["name"] != "show_card" or not isinstance(r.get("args"), dict):
                continue
            a = r["args"]
            rows.append(f"| {c['scenario']} | kind | {a.get('kind')} | | enum |")
            if "title" in a:
                rows.append(f"| {c['scenario']} | title | {a['title']} | {len(a['title'])} | {props['title']['maxLength']} |")
            for f in ("items", "lines"):
                for i, s in enumerate(a.get(f) or []):
                    rows.append(f"| {c['scenario']} | {f}[{i}] | {s} | {len(s)} | {props[f]['items']['maxLength']} |")
    return "\n".join(rows)


def rejudge(calls):
    """Re-apply the current voicebench.judge (stored "pass" fields keep the rule of their run day)."""
    try:
        import voicebench  # needs the bench venv (numpy)
    except ImportError:
        return calls
    out = []
    for c in calls:
        c = dict(c)
        c["pass_stored"] = c["pass"]
        c["pass"] = voicebench.judge(c["scenario"], c)
        out.append(c)
    return out


def name_heard(calls):
    """Turns whose server transcript has "Aster" as a word, out of turns whose script said "Aster"."""
    said = [t for c in calls for t in c["turns"] if re.search(r"\bAster\b", t["text"])]
    ok = [t for t in said if re.search(r"\baster\b", t["user_transcript"].lower())]
    wrong = sorted({w for t in said if t not in ok for w in [t["user_transcript"].split(",")[0]]})
    return f"{len(ok)}/{len(said)}" + (f" (heard as {', '.join(wrong)})" if wrong else "")


def over20(calls):
    ts = [t for c in calls for t in c["turns"] if not t.get("barge") and t["assistant_transcript"]]
    return f"{sum(1 for t in ts if words(t['assistant_transcript']) > 20)}/{len(ts)}"


def after_main():
    """'After tuning' tables: results/after-*.jsonl (prompt versions by instructions hash)."""
    before_a = [c for c in load("matrix-A.jsonl") if short(c["model"]) == "mini" and c["vad"] == "server300"]
    before_h = load("hfp8k-A.jsonl")
    v1_a = load("after-A.jsonl")
    ctrl = load("after-control-A-oldprompt.jsonl")
    v2_h = load("after-hfp8k-A.jsonl")
    sc = rejudge(load("after-scenarios.jsonl") + load("after-scenarios-v3.jsonl"))
    print("## After tuning: scenario A latency (mini, server300)\n")
    rows = [("before (earlier window, pre-tuning prompt)", "24 kHz", before_a), ("pre-tuning prompt, control in the after window", "24 kHz", ctrl),
            ("after, prompt v1", "24 kHz", v1_a), ("before (pre-tuning prompt)", "hfp8k approx", before_h),
            ("after, prompt v2", "hfp8k approx", v2_h)]
    print("| Run | Audio | End of speech → first audible | VAD delay | `response.created` → first audible | "
          "`realtime_call` POST | Replies > 20 words | \"Aster\" transcribed |")
    print("|---|---|---|---|---|---|---|---|")
    for label, audio, cs in rows:
        ts = [t for c in cs for t in c["turns"] if not t.get("barge")]
        rc2a = [t["first_audible_ms"] - t["response_created_ms"] for t in ts
                if t["first_audible_ms"] is not None and t["response_created_ms"] is not None]
        print(f"| {label} | {audio} | {mp([t['first_audible_ms'] for t in ts])} | {mp([t['vad_delay_ms'] for t in ts])} | "
              f"{mp(rc2a)} | {mp([c['timing'].get('realtime_call_ms') for c in cs])} | {over20(cs)} | {name_heard(cs)} |")
    print("\n## After tuning: scenarios (mini, server300, phone context block sent)\n")
    print(latency_table(sc))
    print("\n| Scenario | Prompt | Result (current rule) | Stored at run time | Spoken |")
    print("|---|---|---|---|---|")
    for c in sc:
        said = " / ".join(t["assistant_transcript"].replace("|", "/") for t in c["turns"] if t["assistant_transcript"])
        tools = [t["name"] for t in c["tools"]]
        print(f"| {c['scenario']} | {c.get('instructions_sha256')} | {'PASS' if c['pass'].get('pass') else 'FAIL'} | "
              f"{'PASS' if c['pass_stored'].get('pass') else 'FAIL'} | {said[:200]} {tools} |" if "pass_stored" in c else
              f"| {c['scenario']} | {c.get('instructions_sha256')} | {'PASS' if c['pass'].get('pass') else 'FAIL'} | n/a | {said[:200]} |")
    print("\n## After tuning: scenario detail\n")
    print(scenario_section(sc))
    print("## After tuning: show_card lengths\n")
    print(card_lengths(sc))
    print("\n## After tuning: per-turn A\n")
    print("Row order: the first six 24k rows are the pre-tuning control (same window), the next six are prompt v1 "
          "(`after-A`), then the v2 hfp8k rows.\n")
    print(turn_table(ctrl + v1_a + v2_h))
    allc = v1_a + ctrl + v2_h + sc
    print("\n## After tuning: setup\n")
    print(setup_table(allc))
    print(f"\nAfter-tuning calls={len(allc)} session_s={round(sum(c['session_seconds'] for c in allc), 2)} "
          f"cost=${round(sum(c['est_cost_usd'] for c in allc), 5)}")


def main():
    if "--after" in sys.argv:
        after_main()
        return
    a = load("matrix-A.jsonl")
    s = load("scenarios-BG.jsonl")
    h = load("hfp8k-A.jsonl")
    x = load("extra-D2-F.jsonl")
    allc = a + s + h + x
    print("## Latency, scenario A\n")
    print(latency_table(a + h))
    print("\n## Latency, scenarios B-G (mini, server500)\n")
    print(latency_table(s))
    print("\n## Latency, extra D2 + F repeat (mini, server500)\n")
    print(latency_table(x))
    print("\n## Setup\n")
    print(setup_table(allc))
    print("\n## Show_card lengths\n")
    print(card_lengths(allc))
    print("\n## Scenario detail\n")
    print(scenario_section(s + x))
    print("\n## Per-turn A\n")
    print(turn_table(a + h))
    print("\n## Totals\n")
    print(f"calls={len(allc)} session_s={round(sum(c['session_seconds'] for c in allc), 2)} "
          f"cost=${round(sum(c['est_cost_usd'] for c in allc), 5)}")


if __name__ == "__main__":
    main()
