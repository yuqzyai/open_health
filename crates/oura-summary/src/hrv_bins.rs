//! Full-day HRV bars — overnight firmware RMSSD plus daytime RMSSD from
//! quality-gated green-LED beats, bucketed onto the same local-clock slots as
//! [`crate::hourly_hr`].
//!
//! Overnight values are the ring's own `hrv_event.rmssd_ms` averages, placed with
//! `hrv_step_ds` spacing. Daytime values are computed here: consecutive
//! quality-gated IBIs from `green_ibi_quality_event` become one RMSSD when a run
//! is long enough and free of artifact jumps. Each slot reports the same
//! 5th–95th / median band as the heart-rate chart.

use std::collections::BTreeMap;
use std::path::Path;

use anyhow::{Context, Result};
use serde_json::{json, Value};

use crate::hourly_hr::{bucket_start, local_ymd_hour};
use crate::ring_time::RingClock;
use oura_store::storage::Store;

const MIN_RMSSD: f64 = 5.0;
const MAX_RMSSD: f64 = 300.0;
const MIN_IBI_MS: f64 = 300.0;
const MAX_IBI_MS: f64 = 2000.0;
/// Adjacent IBI jumps larger than this are treated as motion artifacts, not HRV.
const MAX_IBI_JUMP_MS: f64 = 280.0;
const MIN_RUN: usize = 5;
const HOUR: i64 = 3600;
const BINS: usize = MAX_RMSSD as usize + 1;

struct Bar {
    hist: Vec<u32>,
    min: f64,
    max: f64,
    count: u64,
    daytime: u64,
    overnight: u64,
}

impl Default for Bar {
    fn default() -> Self {
        Bar {
            hist: vec![0; BINS],
            min: f64::MAX,
            max: f64::MIN,
            count: 0,
            daytime: 0,
            overnight: 0,
        }
    }
}

impl Bar {
    fn add(&mut self, rmssd: f64, overnight: bool) {
        self.min = self.min.min(rmssd);
        self.max = self.max.max(rmssd);
        self.hist[(rmssd.round() as usize).min(BINS - 1)] += 1;
        self.count += 1;
        if overnight {
            self.overnight += 1;
        } else {
            self.daytime += 1;
        }
    }

    fn percentile(&self, p: f64) -> f64 {
        let rank = ((p / 100.0) * self.count as f64).ceil().max(1.0) as u64;
        let mut seen = 0u64;
        for (ms, n) in self.hist.iter().enumerate() {
            seen += *n as u64;
            if seen >= rank {
                return ms as f64;
            }
        }
        self.max
    }
}

/// HRV bars per local-clock slot of `minutes`, oldest first, under `bins`.
///
/// `minutes` must divide 60. Overnight samples come from `hrv_event`; daytime
/// samples are RMSSD computed from quality-gated `green_ibi_quality_event` beats.
pub fn hrv_bins(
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
        return Ok(json!({ "tz_offset": tz, "minutes": minutes, "bins": [], "latest": Value::Null }));
    }
    let clock = RingClock::from_events(&events);

    let mut bins: BTreeMap<i64, Bar> = BTreeMap::new();
    let mut latest: Option<(f64, f64)> = None; // (unix, rmssd)

    for (ds, tag, jstr, cu) in &events {
        let name = oura_protocol::events::event_name(*tag);
        let Ok(v) = serde_json::from_str::<Value>(jstr) else {
            continue;
        };
        match name {
            "hrv_event" => {
                let Some(values) = v["rmssd_ms"].as_array() else {
                    continue;
                };
                let step_ds = crate::hrv_step_ds(&v);
                for (sample_ds, rmssd) in crate::packed_series(*ds, values, step_ds) {
                    if !(MIN_RMSSD..=MAX_RMSSD).contains(&rmssd) {
                        continue;
                    }
                    let at = clock.unix_s(sample_ds, *cu);
                    bins.entry(bucket_start(at, tz, span))
                        .or_default()
                        .add(rmssd, true);
                    if latest.map_or(true, |(current, _)| at > current) {
                        latest = Some((at, rmssd));
                    }
                }
            }
            "green_ibi_quality_event" => {
                let Some(rmssd) = daytime_rmssd(&v) else {
                    continue;
                };
                if !(MIN_RMSSD..=MAX_RMSSD).contains(&rmssd) {
                    continue;
                }
                let at = clock.unix_s(*ds, *cu);
                bins.entry(bucket_start(at, tz, span))
                    .or_default()
                    .add(rmssd, false);
                if latest.map_or(true, |(current, _)| at > current) {
                    latest = Some((at, rmssd));
                }
            }
            _ => {}
        }
    }

    if days > 0 {
        if let Some(newest) = bins.keys().next_back().copied() {
            let cut = newest - days as i64 * 86_400;
            bins.retain(|start, _| *start >= cut);
        }
    }

    let out: Vec<Value> = bins
        .iter()
        .map(|(start, bar)| {
            let (ymd, hour) = local_ymd_hour(*start, tz);
            json!({
                "unix": start,
                "ymd": ymd,
                "hour": hour,
                "minute": (start + crate::offset_seconds(tz)).rem_euclid(HOUR) / 60,
                "low": bar.percentile(5.0),
                "high": bar.percentile(95.0),
                "median": bar.percentile(50.0),
                "min": bar.min,
                "max": bar.max,
                "count": bar.count,
                "daytime_count": bar.daytime,
                "overnight_count": bar.overnight,
            })
        })
        .collect();

    Ok(json!({
        "tz_offset": tz,
        "minutes": minutes,
        "bins": out,
        "latest": latest.map(|(at, rmssd)| json!({ "rmssd_ms": rmssd, "unix": at.round() as i64 })),
    }))
}

/// RMSSD from one daytime beat event. Quality-gated consecutive IBIs only;
/// artifact jumps split the run so a motion spike cannot inflate the value.
pub(crate) fn daytime_rmssd(v: &Value) -> Option<f64> {
    let samples = quality_ibis(v);
    let mut best: Option<f64> = None;
    let mut run: Vec<f64> = Vec::new();
    let flush = |run: &mut Vec<f64>, best: &mut Option<f64>| {
        if let Some(rmssd) = rmssd_ms(run) {
            *best = Some(best.map_or(rmssd, |prev| prev.max(rmssd)));
        }
        run.clear();
    };
    for sample in samples {
        match sample {
            Some(ibi) => {
                if let Some(&prev) = run.last() {
                    if (ibi - prev).abs() > MAX_IBI_JUMP_MS {
                        flush(&mut run, &mut best);
                    }
                }
                run.push(ibi);
            }
            None => flush(&mut run, &mut best),
        }
    }
    flush(&mut run, &mut best);
    best
}

fn quality_ibis(v: &Value) -> Vec<Option<f64>> {
    if let (Some(ibis), Some(quality)) = (v["ibi_ms"].as_array(), v["quality"].as_array()) {
        return ibis
            .iter()
            .zip(quality.iter())
            .map(|(ibi, q)| {
                let ibi = ibi.as_f64()?;
                let q = q.as_i64().or_else(|| q.as_u64().map(|n| n as i64))?;
                (q == 1 && (MIN_IBI_MS..=MAX_IBI_MS).contains(&ibi)).then_some(ibi)
            })
            .collect();
    }
    if let Some(ibis) = v["ibi_ms"].as_array() {
        return ibis
            .iter()
            .map(|ibi| {
                ibi.as_f64()
                    .filter(|v| (MIN_IBI_MS..=MAX_IBI_MS).contains(v))
            })
            .collect();
    }
    v["hr_bpm"]
        .as_array()
        .map(|bpms| {
            bpms.iter()
                .map(|bpm| {
                    let bpm = bpm.as_f64()?;
                    (bpm > 0.0).then_some(60_000.0 / bpm).filter(|ibi| {
                        (MIN_IBI_MS..=MAX_IBI_MS).contains(ibi)
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn rmssd_ms(ibis: &[f64]) -> Option<f64> {
    if ibis.len() < MIN_RUN {
        return None;
    }
    let mut sum = 0.0;
    for pair in ibis.windows(2) {
        let d = pair[1] - pair[0];
        sum += d * d;
    }
    Some((sum / (ibis.len() - 1) as f64).sqrt())
}

#[cfg(test)]
mod tests {
    use super::*;
    use oura_protocol::events::RingEvent;

    fn open_db(tag: &str) -> (std::path::PathBuf, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("oura-hrv-bins-{tag}-{}", std::process::id()));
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

    #[test]
    fn overnight_hrv_event_fills_slots_and_drops_implausible_rmssd() {
        let (_dir, db) = open_db("overnight");
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let anchor = (now - 6 * HOUR) / HOUR * HOUR;
        {
            let store = Store::open(db.to_str().unwrap()).unwrap();
            push(&store, 0x42, "time_sync", 0, json!({ "unix_time": anchor }));
            // Last sample at +1:10, so 40 and 55 walk back to +1:05 and +1:10.
            push(
                &store,
                0x5d,
                "hrv_event",
                42_000,
                json!({ "interval_min": 5, "rmssd_ms": [40, 55, 0, 400] }),
            );
        }
        let v = hrv_bins(&db, 0, 0, 5).unwrap();
        let bins = v["bins"].as_array().unwrap();
        assert_eq!(bins.len(), 2, "{v}");
        assert_eq!(bins[0]["overnight_count"], 1);
        assert_eq!(bins[0]["daytime_count"], 0);
        assert_eq!(bins[0]["median"], 40.0);
        assert_eq!(bins[1]["median"], 55.0);
        assert_eq!(v["latest"]["rmssd_ms"], 55.0);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn daytime_rmssd_uses_quality_gated_ibis() {
        let (_dir, db) = open_db("daytime");
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let anchor = (now - 6 * HOUR) / HOUR * HOUR;
        {
            let store = Store::open(db.to_str().unwrap()).unwrap();
            push(&store, 0x42, "time_sync", 0, json!({ "unix_time": anchor }));
            // Six still beats around 800 ms with small successive differences.
            push(
                &store,
                0x80,
                "green_ibi_quality_event",
                36_000,
                json!({
                    "ibi_ms": [800, 820, 790, 810, 805, 815],
                    "quality": [1, 1, 1, 1, 1, 1],
                    "hr_bpm": [75, 73, 76, 74, 75, 74]
                }),
            );
        }
        let v = hrv_bins(&db, 0, 0, 5).unwrap();
        let bins = v["bins"].as_array().unwrap();
        assert_eq!(bins.len(), 1, "{v}");
        assert_eq!(bins[0]["daytime_count"], 1);
        assert_eq!(bins[0]["overnight_count"], 0);
        let median = bins[0]["median"].as_f64().unwrap();
        assert!(median > 10.0 && median < 40.0, "{v}");
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn daytime_artifact_jump_does_not_inflate_rmssd() {
        // A 400 ms jump in the middle splits the run. Neither side has 5 beats,
        // so the event must not emit a fake high HRV.
        let jump = json!({
            "ibi_ms": [800, 810, 805, 1205, 800, 810],
            "quality": [1, 1, 1, 1, 1, 1]
        });
        assert!(daytime_rmssd(&jump).is_none());

        // The same jump with a long clean tail still yields the tail's RMSSD,
        // not a value dominated by the artifact.
        let recovered = json!({
            "ibi_ms": [800, 1200, 800, 820, 790, 810, 805, 815],
            "quality": [1, 1, 1, 1, 1, 1, 1, 1]
        });
        let rmssd = daytime_rmssd(&recovered).expect("clean tail");
        assert!(rmssd < 40.0, "artifact leaked into RMSSD: {rmssd}");
    }

    #[test]
    fn rejects_bin_sizes_that_do_not_divide_an_hour() {
        let missing = Path::new("/nonexistent/oura.db");
        assert!(hrv_bins(missing, 0, 0, 7).is_err());
        assert!(hrv_bins(missing, 0, 0, 0).is_err());
    }
}
