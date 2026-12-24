//! Consumer acknowledgements and the encoded-frame budget shared by the reader,
//! connection worker, and UI queue. A frame is reserved once, even when an attach
//! response produces several callback deliveries and a blocking-call reply.
//!
//! Transport registers progress before issuing envelopes and retains its root
//! `FrameLease` until every sibling has been issued. Only the final logical lease
//! completion can acknowledge that frame. Cursor queues retain completed frames
//! behind an earlier unapplied frame, so out-of-order consumers cannot turn the
//! byte limit into an unbounded queue of deferred acknowledgements.

use crate::ClientEvent;
use reirin_protocol::RpcError;
use serde_json::Value;
use std::collections::VecDeque;
use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak, mpsc};
use std::time::Duration;

/// Maximum pending encoded UTF-8 frame bytes per [`crate::Client`] (64 MiB).
///
/// A frame counts once, including when it produces several deliveries. Its byte
/// reservation follows its envelopes through the callback and consumer/UI queue,
/// and is released only after application or abandonment. Completed sequenced
/// frames also retain their reservation while an earlier acknowledgement is
/// outstanding. This bounds encoded input, not the in-memory size of decoded
/// JSON or the consumer's resulting application state.
pub const MAX_PENDING_BYTES: usize = 64 * 1024 * 1024;

/// A callback event together with its pending-frame reservation.
///
/// Queue this envelope intact and call [`Self::apply`] where the event actually
/// reaches the reducer. Inspection does not acknowledge it. Dropping it without
/// application cancels its connection epoch, so later queued deliveries cannot
/// advance replay beyond the missing event. This type deliberately is not Clone.
pub struct ClientDelivery {
    event: ClientEvent,
    guard: DeliveryGuard,
}

impl ClientDelivery {
    /// Inspects the event without releasing bytes or advancing a replay cursor.
    pub fn event(&self) -> &ClientEvent {
        &self.event
    }

    /// Applies a current event and acknowledges it only after `apply` returns.
    ///
    /// Returns false, without invoking the closure, if the connection epoch was
    /// canceled. The library performs one epoch comparison before the closure,
    /// allocates nothing on this path, and holds no bookkeeping lock while the
    /// closure runs. Panicking or dropping without application cancels the epoch
    /// and never acknowledges this frame. Sibling envelopes from the same frame
    /// must all apply before its replay progress can commit.
    pub fn apply(self, apply: impl FnOnce(ClientEvent)) -> bool {
        self.guard.apply(self.event, apply)
    }
}

impl fmt::Debug for ClientDelivery {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ClientDelivery")
            .field("event", &self.event)
            .finish_non_exhaustive()
    }
}

/// A blocking RPC result that retains its encoded-frame reservation.
///
/// RPC errors are part of this envelope's result; connection failures and call
/// timeouts remain the outer [`crate::Error`]. Queue the envelope intact if its
/// result will be consumed later. Like [`ClientDelivery`], it is not Clone and
/// dropping it unapplied cancels the connection epoch without advancing replay.
pub struct ClientReply {
    result: Result<Value, RpcError>,
    guard: DeliveryGuard,
}

impl ClientReply {
    /// Inspects the RPC result without releasing its reservation.
    pub fn result(&self) -> &Result<Value, RpcError> {
        &self.result
    }

    /// Consumes a current result, acknowledging only after the closure returns.
    ///
    /// Uses the same allocation-free, one-epoch-comparison acknowledgement path
    /// as [`ClientDelivery::apply`]. Returns false without invoking the closure
    /// for a canceled epoch. Managed attach callbacks and this reply share one
    /// frame, whose progress commits only after every consumer applies it.
    pub fn apply(self, apply: impl FnOnce(Result<Value, RpcError>)) -> bool {
        self.guard.apply(self.result, apply)
    }
}

impl fmt::Debug for ClientReply {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ClientReply")
            .field("result", &self.result)
            .finish_non_exhaustive()
    }
}

struct DeliveryGuard {
    lease: FrameLease,
    settled: bool,
}

impl DeliveryGuard {
    fn apply<T>(mut self, value: T, apply: impl FnOnce(T)) -> bool {
        // The sole delivery epoch comparison. Completion below only uses the
        // already registered cursor entries; it never rechecks the epoch.
        if !self.lease.frame.state.is_current(self.lease.frame.epoch) {
            self.lease.frame.failed.store(true, Ordering::Release);
            self.settled = true;
            return false;
        }
        apply(value);
        self.settled = true;
        true
    }
}

impl Drop for DeliveryGuard {
    fn drop(&mut self) {
        if !self.settled {
            self.lease.frame.failed.store(true, Ordering::Release);
            self.lease.frame.state.invalidate(self.lease.frame.epoch);
        }
    }
}

/// Shared across connection epochs and allowed to outlive Client while queued
/// UI envelopes drain. The socket reader only reserves; it never waits to drain.
pub(crate) struct DeliveryState {
    epoch: AtomicU64,
    closed: AtomicBool,
    pending_bytes: AtomicUsize,
    pending_frames: AtomicUsize,
    drain_lock: Mutex<()>,
    drained: Condvar,
    wake: Option<Mutex<mpsc::Sender<crate::connection::LoopInput>>>,
}

impl DeliveryState {
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn new() -> Arc<Self> {
        Self::new_inner(None)
    }

    pub(crate) fn with_wake(wake: mpsc::Sender<crate::connection::LoopInput>) -> Arc<Self> {
        Self::new_inner(Some(Mutex::new(wake)))
    }

    fn new_inner(wake: Option<Mutex<mpsc::Sender<crate::connection::LoopInput>>>) -> Arc<Self> {
        Arc::new(Self {
            epoch: AtomicU64::new(1),
            closed: AtomicBool::new(false),
            pending_bytes: AtomicUsize::new(0),
            pending_frames: AtomicUsize::new(0),
            drain_lock: Mutex::new(()),
            drained: Condvar::new(),
            wake,
        })
    }

    fn wake(&self) {
        if let Some(tx) = &self.wake
            && let Ok(tx) = tx.lock()
        {
            let _ = tx.send(crate::connection::LoopInput::Wake);
        }
    }

    pub(crate) fn epoch(&self) -> u64 {
        self.epoch.load(Ordering::Acquire)
    }

    pub(crate) fn is_current(&self, epoch: u64) -> bool {
        self.epoch.load(Ordering::Acquire) == epoch && !self.closed.load(Ordering::Acquire)
    }

    /// Nonblocking byte reservation. Overflow cancels the supplied epoch rather
    /// than waiting for UI capacity. Zero-byte local controls still count as live
    /// frames for the worker's drain gate.
    pub(crate) fn reserve(self: &Arc<Self>, epoch: u64, bytes: usize) -> Option<FrameLease> {
        if !self.is_current(epoch) {
            return None;
        }
        let mut pending = self.pending_bytes.load(Ordering::Acquire);
        loop {
            let Some(total) = pending
                .checked_add(bytes)
                .filter(|total| *total <= MAX_PENDING_BYTES)
            else {
                self.invalidate(epoch);
                return None;
            };
            match self.pending_bytes.compare_exchange_weak(
                pending,
                total,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(actual) => pending = actual,
            }
        }
        self.pending_frames.fetch_add(1, Ordering::AcqRel);
        Some(FrameLease {
            frame: Arc::new(Frame {
                state: Arc::clone(self),
                epoch,
                bytes,
                owners: AtomicUsize::new(1),
                issued: AtomicBool::new(false),
                failed: AtomicBool::new(false),
                completed: AtomicBool::new(false),
                retired: AtomicBool::new(false),
                wake_on_complete: AtomicBool::new(false),
                progress: OnceLock::new(),
            }),
        })
    }

    /// Idempotently cancels only this epoch, never a newer connection.
    pub(crate) fn invalidate(&self, epoch: u64) {
        if self
            .epoch
            .compare_exchange(
                epoch,
                epoch.wrapping_add(1),
                Ordering::AcqRel,
                Ordering::Acquire,
            )
            .is_ok()
        {
            self.wake();
        }
    }

    /// Client shutdown also prevents the worker from reserving a newer epoch.
    pub(crate) fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.epoch.fetch_add(1, Ordering::AcqRel);
    }

    pub(crate) fn pending_bytes(&self) -> usize {
        self.pending_bytes.load(Ordering::Acquire)
    }

    fn is_drained(&self) -> bool {
        self.pending_frames.load(Ordering::Acquire) == 0 && self.pending_bytes() == 0
    }

    /// A bounded worker wait so connection commands, especially Stop, can still
    /// be serviced. Client shutdown need not wait for stale UI-owned envelopes.
    /// After normal EOF, keep the epoch valid until queued consumers finish.
    pub(crate) fn wait_for_drain_timeout(&self, timeout: Duration) -> bool {
        let lock = self.drain_lock.lock().unwrap();
        let (_lock, _) = self
            .drained
            .wait_timeout_while(lock, timeout, |_| !self.is_drained())
            .unwrap();
        self.is_drained()
    }

    fn release(&self, bytes: usize) {
        self.pending_bytes.fetch_sub(bytes, Ordering::AcqRel);
        if self.pending_frames.fetch_sub(1, Ordering::AcqRel) == 1 {
            // Pair the predicate check with the wait to prevent a lost wakeup.
            let _lock = self.drain_lock.lock().unwrap();
            self.drained.notify_all();
        }
    }
}

/// A logical owner of one shared encoded frame. A transport root owner prevents
/// synchronous application of the first sibling from acknowledging the frame
/// before the remaining siblings have even been constructed.
pub(crate) struct FrameLease {
    frame: Arc<Frame>,
}

/// Observes consumer completion without retaining the frame or byte reservation.
/// Cursor metadata may still retain a completed frame behind an unapplied prefix.
pub(crate) struct FrameCompletion(Weak<Frame>);

impl FrameCompletion {
    pub(crate) fn is_complete(&self) -> bool {
        self.0
            .upgrade()
            .is_none_or(|frame| frame.owners.load(Ordering::Acquire) == 0)
    }
}

impl Clone for FrameLease {
    fn clone(&self) -> Self {
        self.frame.owners.fetch_add(1, Ordering::Relaxed);
        Self {
            frame: Arc::clone(&self.frame),
        }
    }
}

impl FrameLease {
    /// Tracks all logical transport/consumer owners, not cursor metadata owners.
    /// Creating or polling this weak marker does not allocate or hold frame bytes.
    pub(crate) fn completion(&self) -> FrameCompletion {
        self.frame.wake_on_complete.store(true, Ordering::Release);
        FrameCompletion(Arc::downgrade(&self.frame))
    }

    /// Must be called once, on the transport, before creating any envelopes.
    pub(crate) fn set_progress(&mut self, progress: FrameProgress) {
        assert!(
            !self.frame.issued.load(Ordering::Acquire),
            "frame progress must be registered before delivery"
        );
        let (cursor, kind) = match progress {
            FrameProgress::Snapshot { cursor, seq } => (cursor, ProgressKind::Snapshot(seq)),
            FrameProgress::Event { cursor, seq } => (cursor, ProgressKind::Event(seq)),
        };
        assert!(
            self.frame
                .progress
                .set(RegisteredProgress {
                    cursor: Arc::downgrade(&cursor),
                    kind,
                })
                .is_ok(),
            "frame progress registered twice"
        );
        cursor.register(Arc::clone(&self.frame));
    }

    pub(crate) fn delivery(&self, event: ClientEvent) -> ClientDelivery {
        ClientDelivery {
            event,
            guard: self.guard(),
        }
    }

    pub(crate) fn reply(&self, result: Result<Value, RpcError>) -> ClientReply {
        ClientReply {
            result,
            guard: self.guard(),
        }
    }

    fn guard(&self) -> DeliveryGuard {
        self.frame.issued.store(true, Ordering::Release);
        DeliveryGuard {
            lease: self.clone(),
            settled: false,
        }
    }
}

impl Drop for FrameLease {
    fn drop(&mut self) {
        if self.frame.owners.fetch_sub(1, Ordering::AcqRel) == 1 {
            self.frame.finish();
            if self.frame.wake_on_complete.load(Ordering::Acquire) {
                self.frame.state.wake();
            }
        }
    }
}

struct Frame {
    state: Arc<DeliveryState>,
    epoch: u64,
    bytes: usize,
    // Cursor queues hold Arc<Frame>, not logical FrameLease owners. That keeps
    // bytes reserved behind a missing prefix without preventing completion.
    owners: AtomicUsize,
    issued: AtomicBool,
    failed: AtomicBool,
    completed: AtomicBool,
    retired: AtomicBool,
    wake_on_complete: AtomicBool,
    progress: OnceLock<RegisteredProgress>,
}

impl Frame {
    fn finish(&self) {
        if let Some(progress) = self.progress.get()
            && let Some(cursor) = progress.cursor.upgrade()
        {
            let applied =
                self.issued.load(Ordering::Acquire) && !self.failed.load(Ordering::Acquire);
            cursor.finish(self, applied);
        }
    }
}

impl Drop for Frame {
    fn drop(&mut self) {
        self.state.release(self.bytes);
    }
}

pub(crate) enum FrameProgress {
    Snapshot {
        cursor: Arc<SessionCursor>,
        seq: u64,
    },
    Event {
        cursor: Arc<SessionCursor>,
        seq: u64,
    },
}

struct RegisteredProgress {
    // A weak back-reference avoids frame -> cursor queue -> frame cycles and
    // lets detached/client-dropped cursor slots disappear while UI leases live.
    cursor: Weak<SessionCursor>,
    kind: ProgressKind,
}

#[derive(Clone, Copy)]
enum ProgressKind {
    Snapshot(u64),
    Event(u64),
}

/// Transport-created cursor slot. None is distinct from a snapshot at seq zero;
/// reconnect must never request replay into a consumer with no applied base.
pub(crate) struct SessionCursor {
    initialized: AtomicBool,
    applied_seq: AtomicU64,
    pending: Mutex<CursorPending>,
}

struct CursorPending {
    epoch: u64,
    registered_seq: Option<u64>,
    frames: VecDeque<Arc<Frame>>,
}

impl SessionCursor {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            initialized: AtomicBool::new(false),
            applied_seq: AtomicU64::new(0),
            pending: Mutex::new(CursorPending {
                epoch: 0,
                registered_seq: None,
                frames: VecDeque::new(),
            }),
        })
    }

    pub(crate) fn applied(&self) -> Option<u64> {
        self.initialized
            .load(Ordering::Acquire)
            .then(|| self.applied_seq.load(Ordering::Acquire))
    }

    fn register(&self, frame: Arc<Frame>) {
        let mut pending = self.pending.lock().unwrap();
        if pending.epoch != frame.epoch {
            Self::retire_pending(&mut pending);
            pending.epoch = frame.epoch;
            pending.registered_seq = self.applied();
        }
        match frame.progress.get().unwrap().kind {
            ProgressKind::Snapshot(seq) => pending.registered_seq = Some(seq),
            ProgressKind::Event(seq) => match pending.registered_seq {
                Some(previous) if seq <= previous => {}
                Some(previous) if previous.checked_add(1) == Some(seq) => {
                    pending.registered_seq = Some(seq);
                }
                _ => {
                    // Reject malformed progress on the transport side, before
                    // a consumer can run. Completion never invalidates/rechecks.
                    frame.state.invalidate(frame.epoch);
                    frame.retired.store(true, Ordering::Release);
                    Self::retire_pending(&mut pending);
                    return;
                }
            },
        }
        // Only transport registration can grow this queue. Application merely
        // updates existing cells and removes an acknowledged contiguous prefix.
        pending.frames.push_back(frame);
    }

    fn finish(&self, frame: &Frame, applied: bool) {
        let mut pending = self.pending.lock().unwrap();
        // Retired registrations cannot affect a new cursor queue. This is an
        // existing-slot flag check, not a second connection epoch comparison.
        if frame.retired.load(Ordering::Acquire) {
            return;
        }
        if !applied {
            Self::retire_pending(&mut pending);
            return;
        }
        frame.completed.store(true, Ordering::Release);
        while let Some(front) = pending.frames.front() {
            if !front.completed.load(Ordering::Acquire) {
                break;
            }
            let progress = front.progress.get().unwrap();
            let next = match progress.kind {
                ProgressKind::Snapshot(seq) => seq,
                ProgressKind::Event(seq) => match self.applied() {
                    Some(current) if seq <= current => current,
                    Some(current) if current.checked_add(1) == Some(seq) => seq,
                    _ => {
                        // Registration rejects gaps before dispatch. Still never
                        // acknowledge a noncontiguous prefix if it is absent.
                        Self::retire_pending(&mut pending);
                        return;
                    }
                },
            };
            self.applied_seq.store(next, Ordering::Release);
            self.initialized.store(true, Ordering::Release);
            front.retired.store(true, Ordering::Release);
            pending.frames.pop_front();
        }
    }

    fn retire_pending(pending: &mut CursorPending) {
        for frame in pending.frames.drain(..) {
            frame.retired.store(true, Ordering::Release);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn frame(
        state: &Arc<DeliveryState>,
        cursor: &Arc<SessionCursor>,
        seq: u64,
        snapshot: bool,
        bytes: usize,
    ) -> FrameLease {
        let mut lease = state.reserve(state.epoch(), bytes).unwrap();
        let cursor = Arc::clone(cursor);
        lease.set_progress(if snapshot {
            FrameProgress::Snapshot { cursor, seq }
        } else {
            FrameProgress::Event { cursor, seq }
        });
        lease
    }

    fn apply_snapshot(state: &Arc<DeliveryState>, cursor: &Arc<SessionCursor>, seq: u64) {
        let lease = frame(state, cursor, seq, true, 1);
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        assert!(delivery.apply(|_| {}));
    }

    #[test]
    fn completion_waits_for_root_and_all_siblings_without_retaining_bytes() {
        let state = DeliveryState::new();
        let lease = state.reserve(state.epoch(), 60).unwrap();
        let completion = lease.completion();
        let transport = lease.clone();
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        let reply = lease.reply(Ok(Value::Null));
        assert!(!completion.is_complete());
        drop(lease);
        assert!(delivery.apply(|_| assert!(!completion.is_complete())));
        assert!(!completion.is_complete());
        assert!(reply.apply(|_| assert!(!completion.is_complete())));
        assert!(!completion.is_complete());
        assert_eq!(state.pending_bytes(), 60);
        drop(transport);
        assert!(completion.is_complete());
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn completion_ignores_frame_retained_only_for_out_of_order_cursor_progress() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        apply_snapshot(&state, &cursor, 0);
        let first = frame(&state, &cursor, 1, false, 20);
        let second = frame(&state, &cursor, 2, false, 30);
        let completion = second.completion();
        let one = first.delivery(ClientEvent::Reconnecting);
        let two = second.delivery(ClientEvent::Reconnecting);
        drop(first);
        drop(second);
        assert!(!completion.is_complete());
        assert!(two.apply(|_| assert!(!completion.is_complete())));
        assert!(completion.is_complete());
        assert_eq!(cursor.applied(), Some(0));
        assert_eq!(state.pending_bytes(), 50);
        assert!(one.apply(|_| {}));
        assert!(completion.is_complete());
        assert_eq!(cursor.applied(), Some(2));
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn reservation_is_nonblocking_bounded_and_overflow_invalidates() {
        let state = DeliveryState::new();
        let epoch = state.epoch();
        let lease = state.reserve(epoch, MAX_PENDING_BYTES).unwrap();
        assert_eq!(state.pending_bytes(), MAX_PENDING_BYTES);
        assert!(state.reserve(epoch, 1).is_none());
        assert_eq!(state.pending_bytes(), MAX_PENDING_BYTES);
        assert!(!state.is_current(epoch));
        assert!(state.reserve(epoch, 0).is_none());
        drop(lease);
        assert_eq!(state.pending_bytes(), 0);
        assert!(state.wait_for_drain_timeout(Duration::ZERO));
        assert!(state.reserve(state.epoch(), usize::MAX).is_none());
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn dropping_unapplied_delivery_releases_bytes_without_advancing_cursor() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        apply_snapshot(&state, &cursor, 7);
        let epoch = state.epoch();
        let lease = frame(&state, &cursor, 8, false, 123);
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        assert!(matches!(delivery.event(), ClientEvent::Reconnecting));
        assert_eq!(state.pending_bytes(), 123);
        drop(delivery);
        assert_eq!(state.pending_bytes(), 0);
        assert_eq!(cursor.applied(), Some(7));
        assert!(!state.is_current(epoch));
    }

    #[test]
    fn stale_delivery_skips_closure_and_cannot_cancel_newer_epoch() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        let epoch = state.epoch();
        let lease = frame(&state, &cursor, 5, true, 77);
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        state.invalidate(epoch);
        let next_epoch = state.epoch();
        assert!(!delivery.apply(|_| panic!("stale reducer ran")));
        assert!(state.is_current(next_epoch));
        assert_eq!(cursor.applied(), None);
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn shared_siblings_acknowledge_once_after_every_consumer_returns() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        let lease = frame(&state, &cursor, 9, true, 500);
        let snapshot = lease.delivery(ClientEvent::Reconnecting);
        assert!(snapshot.apply(|_| {
            assert_eq!(cursor.applied(), None);
            assert_eq!(state.pending_bytes(), 500);
        }));
        // The root prevents the first synchronous callback from acknowledging
        // before the transport even creates the next callback/reply sibling.
        assert_eq!(cursor.applied(), None);
        let crew = lease.delivery(ClientEvent::Reconnecting);
        let reply = lease.reply(Ok(json!({"snapshot": {"seq": 9}, "crew": {}})));
        drop(lease);
        assert!(crew.apply(|_| {}));
        assert_eq!(cursor.applied(), None);
        assert_eq!(state.pending_bytes(), 500);
        assert!(reply.apply(|result| {
            assert_eq!(result.unwrap()["snapshot"]["seq"], 9);
            assert_eq!(cursor.applied(), None);
            assert_eq!(state.pending_bytes(), 500);
        }));
        assert_eq!(cursor.applied(), Some(9));
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn dropping_one_sibling_prevents_progress_and_stales_later_deliveries() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        apply_snapshot(&state, &cursor, 1);
        let first = frame(&state, &cursor, 2, false, 40);
        let applied = first.delivery(ClientEvent::Reconnecting);
        let missing = first.delivery(ClientEvent::Reconnecting);
        let second = frame(&state, &cursor, 3, false, 50);
        let later = second.delivery(ClientEvent::Reconnecting);
        drop(first);
        drop(second);
        assert!(applied.apply(|_| {}));
        drop(missing);
        assert!(!later.apply(|_| panic!("delivery beyond a dropped gap ran")));
        assert_eq!(cursor.applied(), Some(1));
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn out_of_order_application_holds_bytes_until_contiguous_prefix_completes() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        apply_snapshot(&state, &cursor, 10);
        let first = frame(&state, &cursor, 11, false, 30);
        let second = frame(&state, &cursor, 12, false, 40);
        let one = first.delivery(ClientEvent::Reconnecting);
        let two = second.delivery(ClientEvent::Reconnecting);
        drop(first);
        drop(second);
        assert!(two.apply(|_| {}));
        assert_eq!(cursor.applied(), Some(10));
        assert_eq!(state.pending_bytes(), 70);
        assert!(one.apply(|_| {}));
        assert_eq!(cursor.applied(), Some(12));
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn applied_snapshot_resets_cursor_but_zero_is_not_an_uninitialized_cursor() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        assert_eq!(cursor.applied(), None);
        apply_snapshot(&state, &cursor, 0);
        assert_eq!(cursor.applied(), Some(0));
        apply_snapshot(&state, &cursor, 20);
        let lease = frame(&state, &cursor, 3, true, 20);
        let snapshot = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        assert_eq!(cursor.applied(), Some(20));
        assert!(snapshot.apply(|_| assert_eq!(cursor.applied(), Some(20))));
        assert_eq!(cursor.applied(), Some(3));
    }

    #[test]
    fn failed_epoch_can_register_a_new_snapshot_without_skipping_old_progress() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        apply_snapshot(&state, &cursor, 4);
        let missing = frame(&state, &cursor, 5, false, 10);
        let later = frame(&state, &cursor, 6, false, 10);
        let missing_delivery = missing.delivery(ClientEvent::Reconnecting);
        let later_delivery = later.delivery(ClientEvent::Reconnecting);
        drop(missing);
        drop(later);
        assert!(later_delivery.apply(|_| {}));
        drop(missing_delivery);
        assert_eq!(cursor.applied(), Some(4));
        assert_eq!(state.pending_bytes(), 0);
        apply_snapshot(&state, &cursor, 9);
        assert_eq!(cursor.applied(), Some(9));
    }

    #[test]
    fn invalid_gap_does_not_advance_cursor_or_hold_budget_forever() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        apply_snapshot(&state, &cursor, 1);
        let epoch = state.epoch();
        let lease = frame(&state, &cursor, 3, false, 30);
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        assert!(!delivery.apply(|_| panic!("gapped delivery ran")));
        assert_eq!(cursor.applied(), Some(1));
        assert_eq!(state.pending_bytes(), 0);
        assert!(!state.is_current(epoch));
    }

    #[test]
    fn dropping_unapplied_reply_releases_bytes_and_never_acknowledges() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        let epoch = state.epoch();
        let lease = frame(&state, &cursor, 5, true, 300);
        let snapshot = lease.delivery(ClientEvent::Reconnecting);
        let reply = lease.reply(Ok(json!({"seq": 5})));
        drop(lease);
        assert!(snapshot.apply(|_| {}));
        assert_eq!(reply.result().as_ref().unwrap()["seq"], 5);
        assert_eq!(state.pending_bytes(), 300);
        drop(reply);
        assert_eq!(cursor.applied(), None);
        assert_eq!(state.pending_bytes(), 0);
        assert!(!state.is_current(epoch));
    }

    #[test]
    fn rpc_errors_are_consumed_inside_the_budgeted_reply() {
        let state = DeliveryState::new();
        let lease = state.reserve(state.epoch(), 40).unwrap();
        let reply = lease.reply(Err(RpcError {
            code: -32601,
            message: "unknown method".into(),
            data: None,
        }));
        drop(lease);
        assert_eq!(reply.result().as_ref().unwrap_err().code, -32601);
        assert!(reply.apply(|result| {
            assert_eq!(result.unwrap_err().code, -32601);
            assert_eq!(state.pending_bytes(), 40);
        }));
        assert_eq!(state.pending_bytes(), 0);
    }

    #[test]
    fn stale_reply_skips_consumer_and_releases_its_reservation() {
        let state = DeliveryState::new();
        let lease = state.reserve(state.epoch(), 20).unwrap();
        let reply = lease.reply(Ok(Value::Null));
        drop(lease);
        state.invalidate(state.epoch());
        let next = state.epoch();
        assert!(!reply.apply(|_| panic!("stale reply consumer ran")));
        assert_eq!(state.pending_bytes(), 0);
        assert!(state.is_current(next));
    }

    #[test]
    fn reducer_panic_cancels_epoch_without_leaking_or_acknowledging() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        let epoch = state.epoch();
        let lease = frame(&state, &cursor, 8, true, 80);
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            delivery.apply(|_| panic!("consumer failed"));
        }));
        assert!(panic.is_err());
        assert_eq!(cursor.applied(), None);
        assert_eq!(state.pending_bytes(), 0);
        assert!(!state.is_current(epoch));
    }

    #[test]
    fn zero_byte_controls_and_client_close_still_obey_the_drain_gate() {
        let state = DeliveryState::new();
        let lease = state.reserve(state.epoch(), 0).unwrap();
        let delivery = lease.delivery(ClientEvent::Reconnecting);
        drop(lease);
        assert!(!state.wait_for_drain_timeout(Duration::ZERO));
        state.close();
        assert!(state.reserve(state.epoch(), 0).is_none());
        assert!(!delivery.apply(|_| panic!("client-closed delivery ran")));
        assert!(state.wait_for_drain_timeout(Duration::ZERO));
    }

    #[test]
    fn internal_frames_release_without_cancelling_or_acknowledging() {
        let state = DeliveryState::new();
        let cursor = SessionCursor::new();
        let epoch = state.epoch();
        let lease = frame(&state, &cursor, 3, true, 15);
        drop(lease);
        assert_eq!(cursor.applied(), None);
        assert_eq!(state.pending_bytes(), 0);
        assert!(state.is_current(epoch));
    }
}
