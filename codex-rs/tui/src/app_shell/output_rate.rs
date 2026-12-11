//! Estimate the live decode rate from arriving output. Measure completed requests
//! separately: their provider counts include reasoning that may never be streamed.
use codex_protocol::output_tokens::estimate_tokens;
use std::time::Duration;
use std::time::Instant;

const SAMPLE_INTERVAL: Duration = Duration::from_millis(100);
const SMOOTHING_SECONDS: f64 = 1.5;

#[derive(Default)]
pub(super) struct OutputRate {
    live: StreamRate,
    request: Option<ModelRequest>,
    completed_time: Duration,
    witnessed_start: bool,
    partial: bool,
    outstanding_reports: usize,
    closed_output_tokens: i64,
}

struct ModelRequest {
    start: Instant,
    end: Option<Instant>,
    reported: Option<i64>,
}

impl OutputRate {
    pub(super) fn observe_turn_start(&mut self) {
        self.witnessed_start = true;
    }

    pub(super) fn invalidate_timing(&mut self) {
        self.partial = true;
    }

    pub(super) fn begin_request(&mut self, now: Instant) {
        if let Some(request) = self.request.take()
            && let Some(end) = request.end
        {
            self.completed_time += end.saturating_duration_since(request.start);
            if let Some(output) = request.reported {
                self.closed_output_tokens = self.closed_output_tokens.saturating_add(output);
            } else {
                self.outstanding_reports += 1;
            }
        }
        // A superseded request without a completion can be a transport retry.
        self.request = Some(ModelRequest {
            start: now,
            end: None,
            reported: None,
        });
        self.live.begin_stream();
    }

    pub(super) fn end_request(&mut self, now: Instant) {
        if let Some(request) = &mut self.request {
            request.end.get_or_insert(now);
        } else {
            self.invalidate_timing();
        }
    }

    pub(super) fn record_usage(&mut self, now: Instant, output_tokens: i64) {
        // Usage travels through the turn event queue. A fast follow-up can
        // deliver its request-start notification before the previous report.
        if self.outstanding_reports > 0 {
            self.outstanding_reports -= 1;
            self.closed_output_tokens = self.closed_output_tokens.saturating_add(output_tokens);
            return;
        }
        let Some(request) = &mut self.request else {
            self.invalidate_timing();
            return;
        };
        if request.reported.replace(output_tokens).is_some() {
            self.invalidate_timing();
            return;
        }
        let end = *request.end.get_or_insert(now);
        let duration = end.saturating_duration_since(request.start);
        // A provider can return an entire reasoning response without streaming
        // any measurable intervals. Its count (including reasoning) is then
        // the first direct observation of output over this request.
        if self.live.rate.is_none() && output_tokens > 0 && duration >= SAMPLE_INTERVAL {
            self.live.rate = Some(output_tokens as f64 / duration.as_secs_f64());
        }
    }

    pub(super) fn record_message_usage(&mut self, now: Instant, output_tokens: i64) {
        if let Some(request) = &mut self.request
            && request.reported.is_some()
        {
            request.reported = Some(output_tokens);
            return;
        }
        if self.outstanding_reports > 0 {
            self.invalidate_timing();
        }
        self.record_usage(now, output_tokens);
    }

    pub(super) fn message_output(&self) -> i64 {
        self.closed_output_tokens.saturating_add(
            self.request
                .as_ref()
                .and_then(|request| request.reported)
                .unwrap_or_default(),
        )
    }

    pub(super) fn model_time(&self, now: Instant, turn_output: i64) -> Option<Duration> {
        let request = self.request.as_ref()?;
        if !self.witnessed_start || self.partial {
            return None;
        }
        if self.closed_output_tokens == turn_output
            && request.reported.is_none()
            && self.outstanding_reports == 0
        {
            // Cancellation can leave one unbilled request in flight.
            return Some(self.completed_time);
        }
        if let Some(output) = request.reported
            && self.outstanding_reports == 0
            && self.closed_output_tokens.saturating_add(output) != turn_output
        {
            return None;
        }
        Some(
            self.completed_time
                + request
                    .end
                    .unwrap_or(now)
                    .saturating_duration_since(request.start),
        )
    }

    pub(super) fn begin_reasoning(&mut self) {
        // Reasoning and answer text can alternate inside one uninterrupted request.
        self.live.previous = '\0';
    }

    pub(super) fn record(&mut self, now: Instant, text: &str) {
        let tokens = estimate_tokens(text, &mut self.live.previous);
        self.add_tokens(now, tokens);
    }

    pub(super) fn add_tokens(&mut self, now: Instant, tokens: f64) {
        if tokens > 0.0 && tokens.is_finite() {
            let at = self
                .request
                .as_ref()
                .and_then(|request| request.end)
                .unwrap_or(now);
            self.live.add(at, tokens);
        }
    }

    pub(super) fn tokens_per_second(&self) -> Option<u64> {
        self.live.rate.map(|rate| rate.round() as u64)
    }
}

#[derive(Default)]
struct StreamRate {
    rate: Option<f64>,
    first_packet: Option<Instant>,
    last_packet: Option<Instant>,
    pending_tokens: f64,
    pending_time: Duration,
    last_sample_gain: f64,
    previous: char,
}

impl StreamRate {
    fn begin_stream(&mut self) {
        self.first_packet = None;
        self.last_packet = None;
        self.previous = '\0';
        // Short, timed intervals on either side of a tool call can share one sample.
    }

    fn add(&mut self, now: Instant, tokens: f64) {
        let last = self.last_packet.replace(now);
        let Some(elapsed) = last.map(|at| now.saturating_duration_since(at)) else {
            self.first_packet = Some(now);
            return;
        };
        // A plugin or server-side tool can pause output without a request boundary.
        // Leave out the quiet gap and the entire buffered first packet back.
        if elapsed > Duration::from_secs(3) {
            self.first_packet = Some(now);
            return;
        }
        if self.first_packet == Some(now) {
            return;
        }
        if elapsed.is_zero()
            && self.pending_time.is_zero()
            && let Some(rate) = &mut self.rate
        {
            *rate += self.last_sample_gain * tokens;
            return;
        }
        self.pending_tokens += tokens;
        self.pending_time += elapsed;
        if self.pending_time < SAMPLE_INTERVAL {
            return;
        }
        let seconds = std::mem::take(&mut self.pending_time).as_secs_f64();
        let sample = std::mem::take(&mut self.pending_tokens) / seconds;
        let weight = -(-seconds / SMOOTHING_SECONDS).exp_m1();
        self.last_sample_gain = if self.rate.is_none() { 1.0 } else { weight } / seconds;
        self.rate = Some(
            self.rate
                .map_or(sample, |rate| rate + weight * (sample - rate)),
        );
    }
}
