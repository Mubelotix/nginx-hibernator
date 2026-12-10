use crate::prelude::*;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;
use tokio::time::sleep;

const STOP_LEASE_MS: u64 = 35_000;

struct ProbeLeaseGuard(SharedStateRef);

impl Drop for ProbeLeaseGuard {
    fn drop(&mut self) {
        self.0.store_activity_probe_until_ms(0);
    }
}

pub fn touch_activity(service_name: &str, keep_alive_secs: u64) {
    let rt = runtime_for(service_name);
    rt.keep_alive_secs.store(keep_alive_secs, Ordering::Relaxed);
    rt.shared.store_last_activity_secs(now_secs());
}

pub(crate) fn spawn_idle_monitor(service_name: String, runtime: Arc<ServiceRuntime>) {
    let service_name_for_error = service_name.clone();
    let spawned = spawn_future_on_runtime(async move {
        loop {
            sleep(Duration::from_secs(1)).await;

            let keep_alive = runtime.keep_alive_secs.load(Ordering::Relaxed);
            if keep_alive == 0 {
                continue;
            }

            let last = runtime.shared.load_last_activity_secs();
            let idle = now_secs().saturating_sub(last);
            if idle >= keep_alive && runtime.state() == ServiceHealthState::Up {
                try_hibernate_service(&service_name, &runtime, last, idle).await;
            }
        }
    });

    if spawned.is_none() {
        elog!(
            "hibernator: failed to spawn idle monitor for {} on async runtime",
            service_name_for_error
        );
    }
}

async fn try_hibernate_service(
    service_name: &str,
    runtime: &ServiceRuntime,
    activity_before: u64,
    idle: u64,
) {
    let target = runtime.activity_check();
    let timeout_ms = runtime.activity_check_timeout_ms.load(Ordering::Relaxed).max(1);
    let lease_ms = if target.is_some() { timeout_ms.saturating_add(STOP_LEASE_MS) } else { STOP_LEASE_MS };

    let Some(_lease) = acquire_probe_lease(runtime.shared, lease_ms) else {
        return;
    };
    if runtime.state() != ServiceHealthState::Up || runtime.shared.load_last_activity_secs() != activity_before {
        return;
    }

    if let Some(target) = target {
        let outcome = check_activity(&target, timeout_ms).await;
        if runtime.state() != ServiceHealthState::Up || runtime.shared.load_last_activity_secs() != activity_before {
            return;
        }
        match outcome {
            ActivityCheckOutcome::Idle => {}
            ActivityCheckOutcome::Active => {
                log!("hibernator: keeping service {} alive due to inner activity", service_name);
                let _ = runtime.shared.compare_exchange_last_activity_secs(activity_before, now_secs().max(activity_before));
                return;
            }
            ActivityCheckOutcome::Error(err) => match runtime.activity_check_error_action() {
                ActivityCheckErrorAction::Stop => {
                    elog!("hibernator: activity check failed for service {}: {}; stopping anyway", service_name, err);
                }
                ActivityCheckErrorAction::KeepAlive => {
                    elog!("hibernator: activity check failed for service {}: {}; keeping service alive", service_name, err);
                    let _ = runtime.shared.compare_exchange_last_activity_secs(activity_before, now_secs().max(activity_before));
                    return;
                }
            },
        }
    }

    log!("hibernator: stopping service {} after {}s of idle time", service_name, idle);
    if request_service_action(ControllerAction::Stop, service_name).await {
        runtime.set_state(ServiceHealthState::Down);
    } else {
        elog!("hibernator: failed to stop service {}", service_name);
    }
}

fn acquire_probe_lease(shared: SharedStateRef, lease_ms: u64) -> Option<ProbeLeaseGuard> {
    let now = now_ms();
    let current = shared.load_activity_probe_until_ms();
    if now < current || !shared.compare_exchange_activity_probe_until_ms(current, now.saturating_add(lease_ms.max(1))) {
        return None;
    }
    Some(ProbeLeaseGuard(shared))
}
