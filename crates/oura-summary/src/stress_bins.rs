//! Daytime stress / recovery buckets — 15-minute (or other hour-divisor) slots
//! comparing each slot's heart rate, daytime RMSSD, and motion against the
//! wearer's rolling personal baseline.
//!
//! Overnight `hrv_event` averages supply the 14-day resting HR and HRV medians.
//! Daytime values reuse the same quality-gated beats as [`crate::hrv_bins`]:
//! HR from `green_ibi_quality_event`, RMSSD from the artifact-filtered helper.
//! High-motion slots are tagged `activity` so a workout is never labelled
//! "stressed". Day 1, before a multi-day baseline exists, falls back to
//! physiological defaults (resting HR 62 bpm, RMSSD 40 ms).

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use anyhow::{Context, Result};
use serde_json::{json, Value};

use crate::hourly_hr::{bucket_start, local_ymd_hour};
use crate::hrv_bins::daytime_rmssd;
use crate::ring_time::RingClock;
use oura_store::storage::Store;

const MIN_BPM: f64 = 30.0;
const MAX_BPM: f64 = 240.0;
const MIN_RMSSD: f64 = 5.0;
const MAX_RMSSD: f64 = 300.0;
const HOUR: i64 = 3600;
const BASELINE_DAYS: i64 = 14;
/// Physiological fallbacks used on day 1, before a multi-day baseline exists.
const FALLBACK_RHR: f64 = 62.0;
const FALLBACK_HRV: f64 = 40.0;
/// Motion seconds in a slot at or above this count as activity, not stress.
const ACTIVITY_MOTION_S: f64 = 20.0;
const MIN_BASELINE_SAMPLES: usize = 6;
const MIN_BASELINE_DAYS: usize = 2;

#[derive(Default)]
struct Slot {
    hrs: Vec<f64>,
    hrvs: Vec<f64>,
    motion_s: f64,
}

fn median(values: &mut [f64]) -> Option<f64> {
    if values.is_empty() {
        return None;
    }
    values.sort_by(f64::total_cmp);
    let mid = values.len() / 2;
    Some(if values.len() % 2 == 0 {
        (values[mid - 1] + values[mid]) / 2.0
    } else {
        values[mid]
    })
}

fn quality_bpms(v: &Value) -> Vec<f64> {
    if let (Some(bpms), Some(quality)) = (v["hr_bpm"].as_array(), v["quality"].as_array()) {
        return bpms
            .iter()
            .zip(quality.iter())
            .filter_map(|(bpm, q)| {
                let bpm = bpm.as_f64()?;
                let q = q.as_i64().or_else(|| q.as_u64().map(|n| n as i64))?;
                (q == 1 && (MIN_BPM..=MAX_BPM).contains(&bpm)).then_some(bpm)
            })
            .collect();
    }
    v["hr_bpm"]
        .as_array()
        .map(|bpms| {
            bpms.iter()
                .filter_map(|bpm| bpm.as_f64().filter(|v| (MIN_BPM..=MAX_BPM).contains(v)))
                .collect()
        })
        .unwrap_or_default()
}

fn classify(
    hr: Option<f64>,
    hrv: Option<f64>,
    motion_s: f64,
    baseline_rhr: f64,
    baseline_hrv: f64,
) -> (&'static str, f64) {
    let hr_elev = hr
        .map(|h| ((h - baseline_rhr) / 25.0).clamp(0.0, 1.0))
        .unwrap_or(0.0);
    let hrv_drop = hrv
        .map(|v| ((baseline_hrv - v) / baseline_hrv.max(1.0)).clamp(0.0, 1.0))
        .unwrap_or(0.0);
    let score = match (hr, hrv) {
        (Some(_), Some(_)) => (hr_elev * 55.0 + hrv_drop * 45.0).clamp(0.0, 100.0),
        (Some(_), None) => (hr_elev * 100.0).clamp(0.0, 100.0),
        (None, Some(_)) => (hrv_drop * 100.0).clamp(0.0, 100.0),
        (None, None) => 0.0,
    };

    let workout_hr = hr.map(|h| h >= 100.0).unwrap_or(false);
    if motion_s >= ACTIVITY_MOTION_S || (workout_hr && motion_s >= 8.0) {
        return ("activity", score);
    }

    let hr_ok_restored = hr.map(|h| h <= baseline_rhr + 2.0).unwrap_or(true);
    let hrv_ok_restored = hrv.map(|v| v >= baseline_hrv * 0.95).unwrap_or(true);
    let state = if score < 22.0 && hr_ok_restored && hrv_ok_restored {
        "restored"
    } else if score < 45.0 {
        "relaxed"
    } else if score < 70.0 {
        "engaged"
    } else {
        "stressed"
    };
    (state, score)
}

/// Stress / recovery bars per local-clock slot of `minutes`, oldest first.
///
/// `minutes` must divide 60. `days` caps the window from the newest sample
/// (0 = everything). Each slot is classified as `restored`, `relaxed`,
/// `engaged`, `stressed`, or `activity`.
pub fn stress_bins(
    db: &Path,
    tz: impl Into<crate::OffsetHours>,
    days: u32,
    minutes: u32,
) -> Result<Value> {
    let tz = tz.into().0;
    if minutes == 0 || 60 % minutes != 0 {
        anyhow::bail!("bin size must divide an hour, got {minutes} minutes");
    }
    anyhow::ensure!(
        tz.is_finite() && (-24.0..=24.0).contains(&tz),
        "invalid UTC offset"
    );
    let span = minutes as i64 * 60;
    let store = Store::open_read_only(db).context("opening DB")?;
    let events = store.decoded_events().context("reading events")?;
    if events.is_empty() {
        return Ok(json!({
            "tz_offset": tz,
            "minutes": minutes,
            "bins": [],
            "latest": Value::Null,
            "totals": empty_totals(),
            "baseline": fallback_baseline_json(),
        }));
    }
    let clock = RingClock::from_events(&events);

    let mut slots: BTreeMap<i64, Slot> = BTreeMap::new();
    let mut overnight_hr: Vec<(f64, f64)> = Vec::new();
    let mut overnight_hrv: Vec<(f64, f64)> = Vec::new();

    for (ds, tag, jstr, cu) in &events {
        let name = oura_protocol::events::event_name(*tag);
        let Ok(v) = serde_json::from_str::<Value>(jstr) else {
            continue;
        };
        match name {
            "hrv_event" => {
                let step_ds = crate::hrv_step_ds(&v);
                if let Some(values) = v["hr_bpm"].as_array() {
                    for (sample_ds, bpm) in crate::packed_series(*ds, values, step_ds) {
                        if !(MIN_BPM..=MAX_BPM).contains(&bpm) {
                            continue;
                        }
                        let at = clock.unix_s(sample_ds, *cu);
                        overnight_hr.push((at, bpm));
                        slots
                            .entry(bucket_start(at, tz, span))
                            .or_default()
                            .hrs
                            .push(bpm);
                    }
                }
                if let Some(values) = v["rmssd_ms"].as_array() {
                    for (sample_ds, rmssd) in crate::packed_series(*ds, values, step_ds) {
                        if !(MIN_RMSSD..=MAX_RMSSD).contains(&rmssd) {
                            continue;
                        }
                        let at = clock.unix_s(sample_ds, *cu);
                        overnight_hrv.push((at, rmssd));
                        slots
                            .entry(bucket_start(at, tz, span))
                            .or_default()
                            .hrvs
                            .push(rmssd);
                    }
                }
            }
            "green_ibi_quality_event" => {
                let at = clock.unix_s(*ds, *cu);
                let slot = slots.entry(bucket_start(at, tz, span)).or_default();
                for bpm in quality_bpms(&v) {
                    slot.hrs.push(bpm);
                }
                if let Some(rmssd) = daytime_rmssd(&v) {
                    if (MIN_RMSSD..=MAX_RMSSD).contains(&rmssd) {
                        slot.hrvs.push(rmssd);
                    }
                }
            }
            "motion_event" => {
                if let Some(motion) = v["motion_seconds"].as_f64() {
                    if motion > 0.0 {
                        let at = clock.unix_s(*ds, *cu);
                        slots
                            .entry(bucket_start(at, tz, span))
                            .or_default()
                            .motion_s += motion;
                    }
                }
            }
            _ => {}
        }
    }

    if days > 0 {
        if let Some(newest) = slots.keys().next_back().copied() {
            let cut = newest - days as i64 * 86_400;
            slots.retain(|start, _| *start >= cut);
        }
    }

    let newest_unix = overnight_hr
        .iter()
        .chain(overnight_hrv.iter())
        .map(|(at, _)| *at)
        .fold(0.0_f64, f64::max);
    let baseline_cut = if newest_unix > 0.0 {
        newest_unix - BASELINE_DAYS as f64 * 86_400.0
    } else {
        0.0
    };

    let mut hr_hist: Vec<f64> = overnight_hr
        .iter()
        .filter(|(at, _)| *at >= baseline_cut)
        .map(|(_, v)| *v)
        .collect();
    let mut hrv_hist: Vec<f64> = overnight_hrv
        .iter()
        .filter(|(at, _)| *at >= baseline_cut)
        .map(|(_, v)| *v)
        .collect();
    let mut hr_days = BTreeSet::new();
    for (at, _) in overnight_hr.iter().filter(|(at, _)| *at >= baseline_cut) {
        hr_days.insert((*at as i64).div_euclid(86_400));
    }
    let personal = hr_hist.len() >= MIN_BASELINE_SAMPLES
        && hrv_hist.len() >= MIN_BASELINE_SAMPLES
        && hr_days.len() >= MIN_BASELINE_DAYS;
    let (baseline_rhr, baseline_hrv, source) = if personal {
        (
            median(&mut hr_hist).unwrap_or(FALLBACK_RHR),
            median(&mut hrv_hist).unwrap_or(FALLBACK_HRV),
            "personal",
        )
    } else {
        (FALLBACK_RHR, FALLBACK_HRV, "fallback")
    };

    let mut totals = Totals::default();
    let mut latest: Option<Value> = None;
    let mut out = Vec::new();
    for (start, slot) in &slots {
        let mut hrs = slot.hrs.clone();
        let mut hrvs = slot.hrvs.clone();
        let hr = median(&mut hrs);
        let hrv = median(&mut hrvs);
        if hr.is_none() && hrv.is_none() && slot.motion_s < ACTIVITY_MOTION_S {
            continue;
        }
        let (state, score) = classify(hr, hrv, slot.motion_s, baseline_rhr, baseline_hrv);
        totals.add(state, minutes);
        let (ymd, hour) = local_ymd_hour(*start, tz);
        let row = json!({
            "unix": start,
            "ymd": ymd,
            "hour": hour,
            "minute": (start + crate::offset_seconds(tz)).rem_euclid(HOUR) / 60,
            "hr": hr.map(|v| (v * 10.0).round() / 10.0),
            "hrv_ms": hrv.map(|v| (v * 10.0).round() / 10.0),
            "motion_s": (slot.motion_s * 10.0).round() / 10.0,
            "score": (score * 10.0).round() / 10.0,
            "state": state,
        });
        latest = Some(json!({
            "unix": start,
            "state": state,
            "score": (score * 10.0).round() / 10.0,
            "hr": hr.map(|v| (v * 10.0).round() / 10.0),
            "hrv_ms": hrv.map(|v| (v * 10.0).round() / 10.0),
        }));
        out.push(row);
    }

    Ok(json!({
        "tz_offset": tz,
        "minutes": minutes,
        "bins": out,
        "latest": latest.unwrap_or(Value::Null),
        "totals": totals.to_json(),
        "baseline": {
            "rhr": (baseline_rhr * 10.0).round() / 10.0,
            "hrv_ms": (baseline_hrv * 10.0).round() / 10.0,
            "source": source,
        },
    }))
}

#[derive(Default)]
struct Totals {
    restored: u32,
    relaxed: u32,
    engaged: u32,
    stressed: u32,
    activity: u32,
}

impl Totals {
    fn add(&mut self, state: &str, minutes: u32) {
        match state {
            "restored" => self.restored += minutes,
            "relaxed" => self.relaxed += minutes,
            "engaged" => self.engaged += minutes,
            "stressed" => self.stressed += minutes,
            "activity" => self.activity += minutes,
            _ => {}
        }
    }

    fn to_json(&self) -> Value {
        json!({
            "restored_min": self.restored,
            "relaxed_min": self.relaxed,
            "engaged_min": self.engaged,
            "stressed_min": self.stressed,
            "activity_min": self.activity,
        })
    }
}

fn empty_totals() -> Value {
    Totals::default().to_json()
}

fn fallback_baseline_json() -> Value {
    json!({
        "rhr": FALLBACK_RHR,
        "hrv_ms": FALLBACK_HRV,
        "source": "fallback",
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use oura_protocol::events::RingEvent;
    use oura_store::storage::Store;
    use serde_json::json;

    const HOUR: i64 = 3600;

    fn open_db(tag: &str) -> (std::path::PathBuf, std::path::PathBuf) {
        let dir =
            std::env::temp_dir().join(format!("oura-stress-bins-{tag}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("oura.db");
        let _ = std::fs::remove_file(&db);
        (dir, db)
    }

    fn push(store: &Store, tag: u8, name: &'static str, ds: i64, decoded: Value) {
        store
            .insert_event(
                "S1",
                &RingEvent {
                    tag,
                    name,
                    timestamp: ds as u32,
                    body: vec![0],
                    decoded: Some(decoded),
                },
            )
            .unwrap();
    }

    fn now_anchor() -> i64 {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        (now - 6 * HOUR) / HOUR * HOUR
    }

    fn overnight(store: &Store, ds: i64, hr: i64, rmssd: i64) {
        push(
            store,
            0x5d,
            "hrv_event",
            ds,
            json!({ "interval_min": 5, "hr_bpm": [hr, hr, hr], "rmssd_ms": [rmssd, rmssd, rmssd] }),
        );
    }

    fn daytime_hr(store: &Store, ds: i64, bpm: i64) {
        let ibi = 60_000 / bpm;
        // Moderate successive differences → daytime RMSSD around 35 ms.
        push(
            store,
            0x80,
            "green_ibi_quality_event",
            ds,
            json!({
                "ibi_ms": [ibi, ibi + 35, ibi, ibi + 40, ibi + 5, ibi + 38],
                "quality": [1, 1, 1, 1, 1, 1],
                "hr_bpm": [bpm, bpm, bpm, bpm, bpm, bpm]
            }),
        );
    }

    fn daytime_hrv_quiet(store: &Store, ds: i64) {
        // Still beats with large successive differences → high RMSSD.
        push(
            store,
            0x80,
            "green_ibi_quality_event",
            ds,
            json!({
                "ibi_ms": [980, 1035, 970, 1028, 975, 1032],
                "quality": [1, 1, 1, 1, 1, 1],
                "hr_bpm": [61, 58, 62, 58, 61, 58]
            }),
        );
    }

    fn daytime_hrv_suppressed(store: &Store, ds: i64, bpm: i64) {
        let ibi = 60_000 / bpm;
        push(
            store,
            0x80,
            "green_ibi_quality_event",
            ds,
            json!({
                "ibi_ms": [ibi, ibi + 1, ibi, ibi + 1, ibi, ibi],
                "quality": [1, 1, 1, 1, 1, 1],
                "hr_bpm": [bpm, bpm, bpm, bpm, bpm, bpm]
            }),
        );
    }

    #[test]
    fn rejects_bin_sizes_that_do_not_divide_an_hour() {
        let missing = Path::new("/nonexistent/oura.db");
        assert!(stress_bins(missing, 0, 0, 7).is_err());
        assert!(stress_bins(missing, 0, 0, 0).is_err());
    }

    #[test]
    fn day_one_fallback_classifies_without_a_multi_day_baseline() {
        let (_dir, db) = open_db("day1");
        let anchor = now_anchor();
        {
            let store = Store::open(db.to_str().unwrap()).unwrap();
            push(&store, 0x42, "time_sync", 0, json!({ "unix_time": anchor }));
            daytime_hr(&store, 36_000, 72);
        }
        let v = stress_bins(&db, 0, 1, 15).unwrap();
        assert_eq!(v["baseline"]["source"], "fallback", "{v}");
        let bins = v["bins"].as_array().unwrap();
        assert!(!bins.is_empty(), "day-1 still emits slots: {v}");
        let state = bins[0]["state"].as_str().unwrap();
        assert!(
            matches!(state, "restored" | "relaxed" | "engaged" | "stressed"),
            "{v}"
        );
        let score = bins[0]["score"].as_f64().unwrap();
        assert!((0.0..=100.0).contains(&score), "{v}");
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn personal_baseline_marks_elevated_hr_and_suppressed_hrv_as_stressed() {
        let (_dir, db) = open_db("baseline");
        let anchor = now_anchor();
        {
            let store = Store::open(db.to_str().unwrap()).unwrap();
            push(&store, 0x42, "time_sync", 0, json!({ "unix_time": anchor }));
            // Several overnight nights of calm resting HR / HRV so a 14-day
            // median exists before the daytime slot under test.
            for day in 1..=8 {
                overnight(&store, day * 86_400 * 10, 54, 55);
            }
            // Daytime: high HR + flat IBIs (low RMSSD) against that baseline.
            daytime_hrv_suppressed(&store, 9 * 86_400 * 10, 92);
        }
        let v = stress_bins(&db, 0, 14, 15).unwrap();
        assert_eq!(v["baseline"]["source"], "personal", "{v}");
        let rhr = v["baseline"]["rhr"].as_f64().unwrap();
        assert!(rhr < 60.0, "overnight median should sit near 54: {v}");
        let bins = v["bins"].as_array().unwrap();
        let last = bins.last().expect("daytime slot");
        assert_eq!(last["state"], "stressed", "{v}");
        assert!(last["score"].as_f64().unwrap() >= 70.0, "{v}");
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn classifies_restored_relaxed_engaged_and_tags_high_motion_as_activity() {
        let (_dir, db) = open_db("states");
        let anchor = now_anchor();
        {
            let store = Store::open(db.to_str().unwrap()).unwrap();
            push(&store, 0x42, "time_sync", 0, json!({ "unix_time": anchor }));
            for day in 1..=6 {
                overnight(&store, day * 86_400 * 10, 58, 48);
            }
            // Restored: quiet HR, high daytime RMSSD, no motion.
            daytime_hrv_quiet(&store, 7 * 86_400 * 10);
            // Relaxed: near-baseline HR.
            daytime_hr(&store, 7 * 86_400 * 10 + 9_000, 60);
            // Engaged: moderately elevated HR.
            daytime_hr(&store, 7 * 86_400 * 10 + 18_000, 78);
            // High motion + high HR must be activity, not stressed.
            daytime_hr(&store, 7 * 86_400 * 10 + 27_000, 110);
            push(
                &store,
                0x47,
                "motion_event",
                7 * 86_400 * 10 + 27_000,
                json!({ "motion_seconds": 28 }),
            );
        }
        let v = stress_bins(&db, 0, 14, 15).unwrap();
        let bins = v["bins"].as_array().unwrap();
        let states: Vec<&str> = bins.iter().filter_map(|b| b["state"].as_str()).collect();
        assert!(states.contains(&"restored"), "{v}");
        assert!(
            states.contains(&"relaxed") || states.contains(&"engaged"),
            "{v}"
        );
        assert!(states.contains(&"activity"), "{v}");
        assert!(
            !bins
                .iter()
                .any(|b| b["state"] == "stressed" && b["hr"].as_f64() == Some(110.0)),
            "workout HR must not be labelled stressed: {v}"
        );
        let totals = &v["totals"];
        assert!(totals["activity_min"].as_i64().unwrap() >= 15, "{v}");
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn classify_unit_covers_baseline_comparison_and_activity() {
        let (state, score) = classify(Some(54.0), Some(58.0), 0.0, 58.0, 48.0);
        assert_eq!(state, "restored");
        assert!(score < 22.0);

        let (state, _) = classify(Some(60.0), Some(36.0), 0.0, 58.0, 48.0);
        assert!(matches!(state, "relaxed" | "engaged"), "{state}");

        let (state, score) = classify(Some(92.0), Some(8.0), 0.0, 54.0, 55.0);
        assert_eq!(state, "stressed");
        assert!(score >= 70.0);

        let (state, _) = classify(Some(110.0), Some(8.0), 28.0, 54.0, 55.0);
        assert_eq!(state, "activity");
    }
}
