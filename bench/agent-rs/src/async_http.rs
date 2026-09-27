//! Cancellation-aware native HTTP for interactive work. Batch/fleet retain
//! their existing ureq transport and pooling behavior.
use super::{control, Attempt, Request, Response, Shared, SseState, SSE_IDLE};
use std::sync::Arc;
use std::time::Duration;

pub struct Http {
    runtime: tokio::runtime::Runtime,
    client: reqwest::Client,
}
impl Http {
    pub fn new() -> Result<Arc<Self>, String> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| format!("interactive async runtime: {e}"))?;
        let client = reqwest::Client::builder()
            .http1_only()
            .pool_max_idle_per_host(0)
            .timeout(Duration::from_secs(180))
            .build()
            .map_err(|e| format!("interactive HTTP client: {e}"))?;
        Ok(Arc::new(Self { runtime, client }))
    }
    pub fn attempt(&self, shared: &Shared, body: &Request) -> Attempt {
        let control = shared
            .control
            .as_ref()
            .expect("interactive request control");
        if control.is_cancelled() {
            return Attempt::Fatal(control::CANCELLED.into());
        }
        self.runtime.block_on(async {
            let result = tokio::select! {
                biased;
                _ = control.notify.notified() => Attempt::Fatal(control::CANCELLED.into()),
                result = self.send(shared, body) => result,
            };
            if control.is_cancelled() {
                // Drive Hyper's dropped-request cleanup before returning from
                // this current-thread runtime, so the socket closes promptly.
                tokio::time::sleep(Duration::from_millis(20)).await;
                return Attempt::Fatal(control::CANCELLED.into());
            }
            result
        })
    }
    async fn send(&self, shared: &Shared, body: &Request<'_>) -> Attempt {
        let bytes = match serde_json::to_vec(body) {
            Ok(bytes) => bytes,
            Err(e) => return Attempt::Fatal(format!("request encode: {e}")),
        };
        let mut response = match self
            .client
            .post(&shared.url)
            .header("Authorization", format!("Bearer {}", shared.key))
            .header("Content-Type", "application/json")
            // A canceled response must close its socket, not leave a pooled
            // request alive to drain provider output after the turn returns.
            .header("Connection", "close")
            .body(bytes)
            .send()
            .await
        {
            Ok(response) => response,
            Err(e) => return Attempt::RetryReason(format!("transport: {e}")),
        };
        let status = response.status().as_u16();
        if status == 429 || status >= 500 {
            return Attempt::Retry;
        }
        if status >= 400 {
            let text = response.text().await.unwrap_or_default();
            return Attempt::Fatal(format!(
                "failed: http {status}: {}",
                super::trunc(&text, 200)
            ));
        }
        let parsed = if body.stream == Some(true) {
            let mut state = SseState::new(shared.live, shared.events.clone());
            state.theme = shared.theme.clone();
            let mut pending = Vec::new();
            let mut stopped = false;
            loop {
                let chunk = match tokio::time::timeout(SSE_IDLE, response.chunk()).await {
                    Ok(Ok(Some(chunk))) => chunk,
                    Ok(Ok(None)) => break,
                    Ok(Err(e)) => return Attempt::RetryReason(format!("stream: {e}")),
                    Err(_) => return Attempt::RetryReason("decode: stream stalled".into()),
                };
                if state.last_progress.elapsed() > SSE_IDLE {
                    return Attempt::RetryReason("decode: stream stalled".into());
                }
                pending.extend_from_slice(&chunk);
                if pending.len() > 8 * 1024 * 1024 {
                    return Attempt::Fatal("SSE event exceeds 8 MiB".into());
                }
                let mut consumed = 0;
                while let Some(relative) = pending[consumed..].iter().position(|&b| b == b'\n') {
                    let end = consumed + relative;
                    let line = match std::str::from_utf8(&pending[consumed..end]) {
                        Ok(line) => line.trim_end_matches('\r'),
                        Err(_) => return Attempt::RetryReason("decode: SSE is not UTF-8".into()),
                    };
                    consumed = end + 1;
                    match state.line(line) {
                        Ok(true) => {
                            stopped = true;
                            break;
                        }
                        Ok(false) => {}
                        Err(e) => return Attempt::RetryReason(e),
                    }
                }
                pending.drain(..consumed);
                if stopped {
                    break;
                }
            }
            if !stopped && !pending.is_empty() {
                match std::str::from_utf8(&pending)
                    .map_err(|e| format!("decode: {e}"))
                    .and_then(|line| state.line(line).map(|_| ()))
                {
                    Ok(()) => {}
                    Err(e) => return Attempt::RetryReason(e),
                }
            }
            state.finish()
        } else {
            match response.bytes().await {
                Ok(bytes) => {
                    serde_json::from_slice::<Response>(&bytes).map_err(|e| format!("decode: {e}"))
                }
                Err(e) => Err(format!("response read: {e}")),
            }
        };
        match parsed {
            Ok(r) if r.is_rate_limited() => Attempt::Retry,
            Ok(r) => Attempt::Done(r),
            Err(e) => Attempt::RetryReason(e),
        }
    }
}
