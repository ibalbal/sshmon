#!/usr/bin/env python3
"""
Objective statistical analyzer for P2-04 Rework 1 B1 Metal Latency Probe.
Reads raw-*-frames.csv, raw-*-inputs.csv, and raw-*-environment.json and prints
exact observed values (ms and T) with zero fabrication or silent drops.
"""
import argparse
import csv
import glob
import json
import math
import os
import statistics
from collections import Counter, defaultdict


def pct(sorted_vals, p):
    if not sorted_vals:
        return None
    n = len(sorted_vals)
    if n == 1:
        return sorted_vals[0]
    idx = (p / 100.0) * (n - 1)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return sorted_vals[lo]
    frac = idx - lo
    return sorted_vals[lo] * (1.0 - frac) + sorted_vals[hi] * frac


def summarize_ms(vals, period_ms):
    if not vals:
        return {
            "n": 0, "min_ms": None, "p50_ms": None, "p95_ms": None, "p99_ms": None,
            "max_ms": None, "mean_ms": None,
            "p50_T": None, "p95_T": None, "p99_T": None, "max_T": None,
        }
    s = sorted(vals)
    p50 = pct(s, 50)
    p95 = pct(s, 95)
    p99 = pct(s, 99)
    return {
        "n": len(s),
        "min_ms": s[0],
        "p50_ms": p50,
        "p95_ms": p95,
        "p99_ms": p99,
        "max_ms": s[-1],
        "mean_ms": statistics.fmean(s),
        "p50_T": p50 / period_ms,
        "p95_T": p95 / period_ms,
        "p99_T": p99 / period_ms,
        "max_T": s[-1] / period_ms,
    }


def fmt_stat(st):
    if st["n"] == 0:
        return "n=0 (no valid samples)"
    return (
        f"n={st['n']} "
        f"P50={st['p50_ms']:.2f}ms ({st['p50_T']:.2f}T) "
        f"P95={st['p95_ms']:.2f}ms ({st['p95_T']:.2f}T) "
        f"P99={st['p99_ms']:.2f}ms ({st['p99_T']:.2f}T) "
        f"min={st['min_ms']:.2f}ms max={st['max_ms']:.2f}ms ({st['max_T']:.2f}T)"
    )


def fopt(val):
    if val is None or val == "":
        return None
    try:
        v = float(val)
        return v if math.isfinite(v) else None
    except ValueError:
        return None


def analyze_prefix(directory, prefix):
    frames_path = os.path.join(directory, f"{prefix}-frames.csv")
    inputs_path = os.path.join(directory, f"{prefix}-inputs.csv")
    trials_path = os.path.join(directory, f"{prefix}-trials.csv")
    env_path = os.path.join(directory, f"{prefix}-environment.json")

    if not os.path.exists(frames_path):
        print(f"[analyze] missing {frames_path}")
        return None

    env = {}
    if os.path.exists(env_path):
        with open(env_path, "r", encoding="utf-8") as f:
            env = json.load(f)

    nominal_T = env.get("display", {}).get("nominalPeriodMs", 16.666667)

    frames = []
    with open(frames_path, "r", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            frames.append(row)

    inputs = []
    if os.path.exists(inputs_path):
        with open(inputs_path, "r", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                inputs.append(row)

    trials = []
    if os.path.exists(trials_path):
        with open(trials_path, "r", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                trials.append(row)

    # Measure empirical display period T from consecutive non-zero presentedTime intervals in continuous workloads.
    cont_intervals = []
    by_cfg_wl = defaultdict(list)
    for r in frames:
        by_cfg_wl[(r["config_id"], r["workload"], int(r["trial"]))].append(r)

    for (cfg, wl, trial), rows in by_cfg_wl.items():
        if wl not in ("continuous", "direct_continuous"):
            continue
        rows.sort(key=lambda x: int(x["frame_index"]))
        nonzero_pts = [fopt(x["presented_time_s"]) for x in rows[10:-2] if fopt(x["presented_time_s"]) and fopt(x["presented_time_s"]) > 0]
        for a, b in zip(nonzero_pts, nonzero_pts[1:]):
            dt = (b - a) * 1000.0
            if 1.0 < dt < 50.0:
                cont_intervals.append(dt)

    if cont_intervals:
        measured_T = statistics.median(cont_intervals)
    else:
        measured_T = nominal_T

    print(f"\n==================== {prefix} ====================")
    print(f"Nominal T = {nominal_T:.4f} ms | Empirically measured steady-state T = {measured_T:.4f} ms ({1000.0/measured_T:.2f} Hz)")
    if env:
        w = env.get("initialWindowVerification", {})
        print(
            f"Window: policy={w.get('activationPolicyName')} active={w.get('appIsActive')} "
            f"key={w.get('windowIsKey')} main={w.get('windowIsMain')} visible={w.get('windowIsVisible')} "
            f"unobstructed={w.get('isUnobstructed')} overlaps={len(w.get('overlappingNormalWindows', []))} "
            f"locked={w.get('screenIsLocked')}"
        )
        for ov in w.get("overlappingNormalWindows", []):
            print(f"  overlap: {ov}")

    configs = []
    for r in frames:
        if r["config_id"] not in configs:
            configs.append(r["config_id"])

    summary_out = {
        "prefix": prefix,
        "nominal_T_ms": nominal_T,
        "measured_T_ms": measured_T,
        "measured_hz": 1000.0 / measured_T,
        "configs": {},
    }

    for cfg in configs:
        print(f"\n--- Config: {cfg} ---")
        cfg_frames = [r for r in frames if r["config_id"] == cfg]
        cfg_inputs = [r for r in inputs if r["config_id"] == cfg]
        n_cfg = len(cfg_frames)
        n_active = sum(1 for r in cfg_frames if r.get("app_active") == "1")
        n_key = sum(1 for r in cfg_frames if r.get("key_window") == "1")
        n_unocc = sum(1 for r in cfg_frames if r.get("window_occluded") == "0")
        n_unlk = sum(1 for r in cfg_frames if r.get("screen_locked") == "0")
        is_cold_only = n_cfg > 0 and all(r.get("workload") == "direct_cold_new_window" for r in cfg_frames)
        if n_active == n_cfg and n_key == n_cfg and n_unocc == n_cfg and n_unlk == n_cfg:
            fg_status = "OK (100%)"
        elif is_cold_only and n_active == n_cfg and n_key == n_cfg and n_unlk == n_cfg:
            fg_status = "OK (100% active/key/unlocked at create; unoccluded verified at present below)"
        else:
            fg_status = "WARNING: FOCUS/VISIBILITY LOSS"
        print(f"  [foreground_audit] frames={n_cfg} active={n_active}/{n_cfg} key={n_key}/{n_cfg} unoccluded={n_unocc}/{n_cfg} unlocked={n_unlk}/{n_cfg} -> {fg_status}")
        cfg_summary = {
            "foreground_audit": {
                "total_frames": n_cfg,
                "active_frames": n_active,
                "key_frames": n_key,
                "unoccluded_frames": n_unocc,
                "unlocked_frames": n_unlk,
                "all_foreground_unobstructed": (n_active == n_cfg and n_key == n_cfg and n_unocc == n_cfg and n_unlk == n_cfg),
            }
        }

        # 1. Continuous steady-state (exclude first 10 startup frames and final pause-boundary frame)
        for cont_wl in ("continuous", "direct_continuous"):
            cont_rows = sorted(
                [r for r in cfg_frames if r["workload"] == cont_wl],
                key=lambda x: int(x["frame_index"]),
            )
            if not cont_rows:
                continue
            steady = cont_rows[10:-1] if len(cont_rows) > 12 else cont_rows
            total_cont = len(cont_rows)
            nil_drawables = sum(1 for r in cont_rows if r["cmd_status"] == "nil_drawable")
            zeros_all = [r for r in cont_rows if r["is_zero_presented"] == "1"]
            zeros_steady = [r for r in steady if r["is_zero_presented"] == "1"]
            cb_to_pres = [fopt(r["cb_to_presented_ms"]) for r in steady if r["is_zero_presented"] == "0" and fopt(r["cb_to_presented_ms"]) is not None]
            cb_to_tpres = [fopt(r["cb_to_target_pres_ms"]) for r in steady if fopt(r["cb_to_target_pres_ms"]) is not None]
            commit_to_pres = [fopt(r["commit_to_presented_ms"]) for r in steady if r["is_zero_presented"] == "0" and fopt(r["commit_to_presented_ms"]) is not None]
            gpu_dur = [fopt(r["gpu_dur_ms"]) for r in steady if fopt(r["gpu_dur_ms"]) is not None]
            gpu_end_to_pres = [fopt(r["gpu_end_to_presented_ms"]) for r in steady if r["is_zero_presented"] == "0" and fopt(r["gpu_end_to_presented_ms"]) is not None]
            pres_minus_tpres = [fopt(r["presented_minus_target_pres_ms"]) for r in steady if r["is_zero_presented"] == "0" and fopt(r["presented_minus_target_pres_ms"]) is not None]
            acq_steady = [fopt(r["acquire_ms"]) for r in steady if fopt(r["acquire_ms"]) is not None]

            pts = [fopt(r["presented_time_s"]) for r in steady if r["is_zero_presented"] == "0" and fopt(r["presented_time_s"])]
            intervals = [(b - a) * 1000.0 for a, b in zip(pts, pts[1:])]

            lead_zeros = 0
            for r in cont_rows:
                if r["is_zero_presented"] == "1":
                    lead_zeros += 1
                else:
                    break
            first_ok = next((r for r in cont_rows if r["is_zero_presented"] == "0"), None)
            first_ev_to_pres = None
            if first_ok and fopt(cont_rows[0]["event_time_s"]) and fopt(first_ok["presented_time_s"]):
                first_ev_to_pres = (fopt(first_ok["presented_time_s"]) - fopt(cont_rows[0]["event_time_s"])) * 1000.0

            s_cb_pres = summarize_ms(cb_to_pres, measured_T)
            s_iv = summarize_ms(intervals, measured_T)
            s_gpu = summarize_ms(gpu_dur, measured_T)
            s_tpres = summarize_ms(cb_to_tpres, measured_T)
            s_pmt = summarize_ms(pres_minus_tpres, measured_T)
            s_acq = summarize_ms(acq_steady, measured_T)
            zero_cls = Counter(r["zero_classification"] for r in zeros_all)

            print(f"  [{cont_wl}] total={total_cont} steady={len(steady)} nil_drawables={nil_drawables} zeros_all={len(zeros_all)} (lead={lead_zeros}, steady_zeros={len(zeros_steady)}) classes={dict(zero_cls)}")
            print(f"    steady cb->presented:       {fmt_stat(s_cb_pres)}")
            if cb_to_tpres:
                print(f"    steady cb->targetPres:      {fmt_stat(s_tpres)}")
                print(f"    steady pres - targetPres:   {fmt_stat(s_pmt)}")
            print(f"    steady frame interval:      {fmt_stat(s_iv)}")
            print(f"    steady gpu duration:        {fmt_stat(s_gpu)}")
            if cont_wl == "direct_continuous" and acq_steady:
                print(f"    steady nextDrawable() acq:  {fmt_stat(s_acq)}")
            if first_ev_to_pres is not None:
                print(f"    unpause->first valid pres:  {first_ev_to_pres:.2f}ms ({first_ev_to_pres/measured_T:.2f}T) at frame_idx={first_ok['frame_index']}")

            cfg_summary[cont_wl] = {
                "total": total_cont,
                "steady_n": len(steady),
                "nil_drawables": nil_drawables,
                "zeros_all": len(zeros_all),
                "zeros_steady": len(zeros_steady),
                "leading_zeros": lead_zeros,
                "zero_classes": dict(zero_cls),
                "cb_to_presented": s_cb_pres,
                "cb_to_target_pres": s_tpres,
                "pres_minus_target_pres": s_pmt,
                "frame_interval": s_iv,
                "gpu_dur": s_gpu,
                "acquire_ms": s_acq if cont_wl == "direct_continuous" else None,
                "commit_to_presented": summarize_ms(commit_to_pres, measured_T),
                "gpu_end_to_presented": summarize_ms(gpu_end_to_pres, measured_T),
            }

        # 2. Input-based workloads
        workloads_order = [
            "idle_single_keepalive",
            "idle_single_pause_after",
            "idle_burst",
            "random_input_continuous",
            "random_input_ondemand",
            "direct_idle_single",
            "direct_idle_burst",
            "direct_random_input",
            "direct_random_input_continuous",
            "direct_cold_new_window",
        ]
        for wl in workloads_order:
            wl_inputs = [r for r in cfg_inputs if r["workload"] == wl]
            wl_frames = [r for r in cfg_frames if r["workload"] == wl]
            if not wl_inputs and not wl_frames:
                continue

            timeouts = sum(1 for r in wl_inputs if r["timed_out"] == "1")
            ev_to_pres = [fopt(r["event_to_presented_ms"]) for r in wl_inputs if r["timed_out"] == "0" and fopt(r["event_to_presented_ms"]) is not None]
            ev_to_cb = [fopt(r["event_to_first_cb_ms"]) for r in wl_inputs if fopt(r["event_to_first_cb_ms"]) is not None]
            drops_per_ev = [int(r["dropped_carrying_frames"]) for r in wl_inputs]
            total_frames = len(wl_frames)
            nil_drawables = sum(1 for r in wl_frames if r["cmd_status"] == "nil_drawable")
            zero_frames = [r for r in wl_frames if r["is_zero_presented"] == "1"]
            zero_cls = Counter(r["zero_classification"] for r in zero_frames)

            # Separate cb->presented of valid frames and presented_cb_minus_event of zero frames
            valid_cb_pres = [fopt(r["cb_to_presented_ms"]) for r in wl_frames if r["is_zero_presented"] == "0" and fopt(r["cb_to_presented_ms"]) is not None]
            zero_cb_wait = [fopt(r["presented_cb_minus_event_ms"]) for r in zero_frames if fopt(r["presented_cb_minus_event_ms"]) is not None]
            acquire_ms = [fopt(r["acquire_ms"]) for r in wl_frames if fopt(r["acquire_ms"]) is not None]

            s_ev_pres = summarize_ms(ev_to_pres, measured_T)
            s_ev_cb = summarize_ms(ev_to_cb, measured_T)
            s_cb_pres = summarize_ms(valid_cb_pres, measured_T)
            s_z_wait = summarize_ms(zero_cb_wait, measured_T)
            s_acq = summarize_ms(acquire_ms, measured_T)

            print(f"  [{wl}] events={len(wl_inputs)} ok={len(ev_to_pres)} timeouts={timeouts} total_frames={total_frames} nil_drawables={nil_drawables} zero_frames={len(zero_frames)} (drops/event avg={statistics.fmean(drops_per_ev) if drops_per_ev else 0:.2f}, max={max(drops_per_ev) if drops_per_ev else 0}) zero_classes={dict(zero_cls)}")
            print(f"    event->first_cb:            {fmt_stat(s_ev_cb)}")
            print(f"    event->first_valid_pres:    {fmt_stat(s_ev_pres)}")
            print(f"    valid frame cb->pres:       {fmt_stat(s_cb_pres)}")
            if zero_cb_wait:
                print(f"    zero-frame event->pres_cb:  {fmt_stat(s_z_wait)}")
            if wl.startswith("direct_") and acquire_ms:
                print(f"    nextDrawable() acquire:     {fmt_stat(s_acq)}")

            cfg_summary[wl] = {
                "events": len(wl_inputs),
                "ok": len(ev_to_pres),
                "timeouts": timeouts,
                "total_frames": total_frames,
                "nil_drawables": nil_drawables,
                "zero_frames": len(zero_frames),
                "zero_classes": dict(zero_cls),
                "drops_per_event_avg": statistics.fmean(drops_per_ev) if drops_per_ev else 0.0,
                "drops_per_event_max": max(drops_per_ev) if drops_per_ev else 0,
                "event_to_cb": s_ev_cb,
                "event_to_presented": s_ev_pres,
                "valid_cb_to_presented": s_cb_pres,
                "zero_event_to_pres_cb": s_z_wait,
                "acquire_ms": s_acq if wl.startswith("direct_") else None,
            }

        cfg_trials = [r for r in trials if r["config_id"] == cfg]
        if cfg_trials:
            n_t = len(cfg_trials)
            ok_t = [r for r in cfg_trials if r.get("timed_out") == "0" and fopt(r.get("cold_first_frame_ms")) is not None]
            t_to = sum(1 for r in cfg_trials if r.get("timed_out") == "1")
            t_drops = sum(int(r.get("dropped_frames", "0") or 0) for r in cfg_trials)
            t_nils = sum(int(r.get("nil_drawables", "0") or 0) for r in cfg_trials)
            t_wd = sum(int(r.get("watchdog_triggers", "0") or 0) for r in cfg_trials)
            t_act = sum(1 for r in cfg_trials if r.get("app_active") == "1")
            t_key = sum(1 for r in cfg_trials if r.get("key_window") == "1")
            t_unocc = sum(1 for r in cfg_trials if r.get("window_occluded") == "0")
            t_unlk = sum(1 for r in cfg_trials if r.get("screen_locked") == "0")
            t_pres_act = sum(1 for r in cfg_trials if r.get("app_active_at_present", r.get("app_active")) == "1")
            t_pres_key = sum(1 for r in cfg_trials if r.get("key_window_at_present", r.get("key_window")) == "1")
            t_pres_unocc = sum(1 for r in cfg_trials if r.get("window_occluded_at_present", r.get("window_occluded")) == "0")

            s_first = summarize_ms([fopt(r["cold_first_frame_ms"]) for r in ok_t if fopt(r["cold_first_frame_ms"]) is not None], measured_T)
            s_host = summarize_ms([fopt(r["host_nswindow_ms"]) for r in ok_t if fopt(r["host_nswindow_ms"]) is not None], measured_T)
            s_after = summarize_ms([fopt(r["after_window_to_presented_ms"]) for r in ok_t if fopt(r["after_window_to_presented_ms"]) is not None], measured_T)
            s_commit = summarize_ms([fopt(r["commit_to_presented_ms"]) for r in ok_t if fopt(r["commit_to_presented_ms"]) is not None], measured_T)

            print(f"  [cold_new_window_trials] issued={n_t} ok={len(ok_t)} timeouts={t_to} dropped={t_drops} nil_drawables={t_nils} watchdogs={t_wd} create_fg(act/key/unocc/unlk)={t_act}/{t_key}/{t_unocc}/{t_unlk} present_fg(act/key/unocc/unlk)={t_pres_act}/{t_pres_key}/{t_pres_unocc}/{t_unlk}")
            print(f"    probe_cold_first_frame:          {fmt_stat(s_first)}")
            print(f"    probe_cold_host_nswindow:        {fmt_stat(s_host)}")
            print(f"    probe_cold_after_window_to_pres: {fmt_stat(s_after)}")
            print(f"    probe_cold_commit_to_pres:       {fmt_stat(s_commit)}")
            cfg_summary["cold_new_window_trials"] = {
                "issued": n_t,
                "ok": len(ok_t),
                "timeouts": t_to,
                "dropped_frames": t_drops,
                "nil_drawables": t_nils,
                "watchdog_triggers": t_wd,
                "trial_foreground_audit": {
                    "total_trials": n_t,
                    "active_at_create": t_act,
                    "key_at_create": t_key,
                    "unoccluded_at_create": t_unocc,
                    "unlocked_trials": t_unlk,
                    "active_at_present": t_pres_act,
                    "key_at_present": t_pres_key,
                    "unoccluded_at_present": t_pres_unocc,
                    "all_foreground_unobstructed_at_present": (t_pres_act == n_t and t_pres_key == n_t and t_pres_unocc == n_t and t_unlk == n_t),
                },
                "probe_cold_first_frame": s_first,
                "probe_cold_host_nswindow": s_host,
                "probe_cold_after_window_to_pres": s_after,
                "probe_cold_commit_to_pres": s_commit,
            }

        summary_out["configs"][cfg] = cfg_summary
    return summary_out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--prefix", action="append", default=[])
    ap.add_argument("--json-out", default=None)
    args = ap.parse_args()

    prefixes = args.prefix
    if not prefixes:
        found = sorted(glob.glob(os.path.join(args.dir, "raw-*-frames.csv")))
        prefixes = [os.path.basename(p).replace("-frames.csv", "") for p in found]

    results = {}
    for pref in prefixes:
        res = analyze_prefix(args.dir, pref)
        if res:
            results[pref] = res

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(results, f, indent=2)
        print(f"\n[analyze] wrote JSON summary -> {args.json_out}")


if __name__ == "__main__":
    main()
