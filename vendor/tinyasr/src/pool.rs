//! Reuse of the big temporary buffers of a pass. A pass allocates and frees hundreds of buffers of 16 KiB to a few MiB;
//! allocators hand such sizes back to the system at once (Android: every use then faults its pages in again, ~15% of
//! the time of a pass on a phone), so they are kept here instead: `zeros` / `copy` take one, `give` returns it. At most
//! `CAP` values are kept, and none after the outermost call returns (`clear`): memory at rest is unchanged.
//! Which buffer a caller gets never changes a result (they are zeroed or overwritten whole).

use alloc::vec::Vec;

/// A buffer of n zeros.
pub fn zeros(n: usize) -> Vec<f32> {
    if let Some(mut v) = imp::take(n) {
        v.clear();
        v.resize(n, 0.0);
        return v;
    }
    alloc::vec![0.0; n]
}

/// A buffer of n values the caller writes whole before reading any (a reused one keeps its old contents).
pub fn any(n: usize) -> Vec<f32> {
    if let Some(mut v) = imp::take(n) {
        v.resize(n, 0.0);
        return v;
    }
    alloc::vec![0.0; n]
}

/// A copy of x.
pub fn copy(x: &[f32]) -> Vec<f32> {
    if let Some(mut v) = imp::take(x.len()) {
        v.clear();
        v.extend_from_slice(x);
        return v;
    }
    x.to_vec()
}

/// A buffer of n `i8` zeros.
pub fn zeros_i8(n: usize) -> Vec<i8> {
    if let Some(mut v) = imp::take_i8(n) {
        v.clear();
        v.resize(n, 0);
        return v;
    }
    alloc::vec![0; n]
}

/// A buffer of n `i8` values the caller writes whole before reading any.
pub fn any_i8(n: usize) -> Vec<i8> {
    if let Some(mut v) = imp::take_i8(n) {
        v.resize(n, 0);
        return v;
    }
    alloc::vec![0; n]
}

pub use imp::{clear, enter, give, give_i8};

#[cfg(feature = "std")]
mod imp {
    use std::cell::{Cell, RefCell};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Mutex, TryLockError};

    /// Smaller buffers are the allocator's business (values). 4096 = 16 KiB f32 / 4 KiB i8.
    const MIN: usize = 4096;
    /// Maximum single buffer retained in per-thread active TLS (512 KiB f32 / 256 KiB i8).
    /// Larger encoder/beam scratch buffers (> 512 KiB) are never hoarded per-thread; they spill
    /// to the tightly bounded process-wide shared L2 pool (or drop at once) so concurrent threads
    /// reuse a single shared pool instead of inflating macOS/iOS malloc magazines.
    const MAX_BUF_ACTIVE_F32: usize = 1 << 17;
    const MAX_BUF_ACTIVE_I8: usize = 1 << 18;
    /// Total values kept in per-thread TLS during an active pass (512 KiB f32 / 128 KiB i8);
    /// cleared immediately when its outermost `Guard` drops so memory at rest returns to zero.
    const CAP_ACTIVE_F32: usize = 1 << 17;
    const CAP_ACTIVE_I8: usize = 1 << 17;
    /// Tiny per-worker-thread reuse budget (128 KiB f32 / 32 KiB i8) when a GCD/pool worker
    /// thread runs parallel steps without its own `Guard`. Any larger buffer drops/spills immediately.
    const CAP_WORKER_F32: usize = 1 << 15;
    const CAP_WORKER_I8: usize = 1 << 15;
    /// Process-wide bounded shared L2 reuse pool (2 MiB f32 / 256 KiB i8 total across ALL threads),
    /// accessed strictly via non-blocking `try_lock()` and cleared when the last `Guard` drops.
    /// Oversized encoder/beam scratch buffers (> 512 KiB f32 / > 256 KiB i8) are freed immediately
    /// on `give` / `give_i8` rather than retained across calls.
    const CAP_SHARED_F32: usize = 1 << 19;
    const CAP_SHARED_I8: usize = 1 << 18;
    const MAX_BUF_SHARED_F32: usize = 1 << 17; // 512 KiB max single f32 buffer retained
    const MAX_BUF_SHARED_I8: usize = 1 << 18;  // 256 KiB max single i8 buffer retained
    /// Release OS pages on macOS/iOS when a top-level `Guard` finishes after releasing >= 4 MiB.
    #[cfg(target_vendor = "apple")]
    const PRESSURE_RELIEF_BYTES: usize = 4 * 1024 * 1024;

    #[derive(Default)]
    struct LocalPool {
        free: Vec<Vec<f32>>,
        kept: usize, // sum of their capacities
        free_i8: Vec<Vec<i8>>,
        kept_i8: usize,
        released_bytes: usize, // bytes returned to the system allocator during the current guard
    }

    impl LocalPool {
        fn clear(&mut self) -> usize {
            let freed_now = self.kept.saturating_mul(core::mem::size_of::<f32>()).saturating_add(self.kept_i8);
            let total = self.released_bytes.saturating_add(freed_now);
            self.kept = 0;
            self.kept_i8 = 0;
            self.released_bytes = 0;
            self.free.clear();
            self.free_i8.clear();
            total
        }
    }

    static SHARED: Mutex<LocalPool> = Mutex::new(LocalPool {
        free: Vec::new(),
        kept: 0,
        free_i8: Vec::new(),
        kept_i8: 0,
        released_bytes: 0,
    });
    static ACTIVE_GUARDS: AtomicUsize = AtomicUsize::new(0);

    thread_local! {
        static LOCAL: RefCell<LocalPool> = const {
            RefCell::new(LocalPool {
                free: Vec::new(),
                kept: 0,
                free_i8: Vec::new(),
                kept_i8: 0,
                released_bytes: 0,
            })
        };
        static DEPTH: Cell<usize> = const { Cell::new(0) };
    }

    fn try_lock_shared() -> Option<std::sync::MutexGuard<'static, LocalPool>> {
        match SHARED.try_lock() {
            Ok(g) => Some(g),
            Err(TryLockError::Poisoned(e)) => Some(e.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        }
    }

    #[cfg(target_vendor = "apple")]
    #[allow(unsafe_code)]
    fn maybe_relieve_pressure(released_bytes: usize) {
        if released_bytes < PRESSURE_RELIEF_BYTES {
            return;
        }
        unsafe extern "C" {
            fn malloc_zone_pressure_relief(zone: *mut core::ffi::c_void, goal: usize) -> usize;
        }
        // SAFETY: Passing NULL relieves unused pages across all malloc zones; goal = 0 requests
        // maximal pressure relief (documented in <malloc/malloc.h> on macOS 10.7+ / iOS 4.3+).
        unsafe {
            let _ = malloc_zone_pressure_relief(core::ptr::null_mut(), 0);
        }
    }

    /// RAII guard for an active inference pass on the calling thread. Calls `clear()` when the
    /// outermost pass on this thread finishes so nested passes reuse scratch buffers while memory
    /// at rest returns to zero.
    pub struct Guard;

    pub fn enter() -> Guard {
        let first = DEPTH
            .try_with(|d| {
                let prev = d.get();
                d.set(prev + 1);
                prev == 0
            })
            .unwrap_or(false);
        if first {
            ACTIVE_GUARDS.fetch_add(1, Ordering::AcqRel);
        }
        Guard
    }

    impl Drop for Guard {
        fn drop(&mut self) {
            let last = DEPTH
                .try_with(|d| {
                    let next = d.get().saturating_sub(1);
                    d.set(next);
                    next == 0
                })
                .unwrap_or(false);
            if last {
                let mut released = clear_local_and_report();
                if ACTIVE_GUARDS.fetch_sub(1, Ordering::AcqRel) == 1 {
                    let mut sh = SHARED.lock().unwrap_or_else(|e| e.into_inner());
                    released = released.saturating_add(sh.clear());
                }
                #[cfg(target_vendor = "apple")]
                maybe_relieve_pressure(released);
                #[cfg(not(target_vendor = "apple"))]
                let _ = released;
            }
        }
    }

    fn take_from_pool_f32(p: &mut LocalPool, n: usize) -> Option<Vec<f32>> {
        let i = (0..p.free.len())
            .filter(|&i| (n..=2 * n).contains(&p.free[i].capacity()))
            .min_by_key(|&i| p.free[i].capacity())?;
        let v = p.free.swap_remove(i);
        p.kept -= v.capacity();
        Some(v)
    }

    fn take_from_pool_i8(p: &mut LocalPool, n: usize) -> Option<Vec<i8>> {
        let i = (0..p.free_i8.len())
            .filter(|&i| (n..=2 * n).contains(&p.free_i8[i].capacity()))
            .min_by_key(|&i| p.free_i8[i].capacity())?;
        let v = p.free_i8.swap_remove(i);
        p.kept_i8 -= v.capacity();
        Some(v)
    }

    /// The smallest kept buffer that holds n values (and at most 2n: a big one is not spent on a small need).
    pub fn take(n: usize) -> Option<Vec<f32>> {
        if n < MIN {
            return None;
        }
        if let Some(v) = LOCAL
            .try_with(|cell| {
                let mut p = cell.try_borrow_mut().ok()?;
                take_from_pool_f32(&mut p, n)
            })
            .ok()
            .flatten()
        {
            return Some(v);
        }
        if ACTIVE_GUARDS.load(Ordering::Acquire) > 0 {
            if let Some(mut sh) = try_lock_shared() {
                return take_from_pool_f32(&mut sh, n);
            }
        }
        None
    }

    /// A buffer no longer needed (kept in thread TLS up to its cap; active threads may spill
    /// medium buffers <= 512 KiB to bounded shared L2; worker and oversized buffers drop at once).
    pub fn give(v: Vec<f32>) {
        let c = v.capacity();
        if c < MIN {
            return;
        }
        let active = DEPTH.try_with(|d| d.get() > 0).unwrap_or(false);
        let (cap, max_buf) = if active { (CAP_ACTIVE_F32, MAX_BUF_ACTIVE_F32) } else { (CAP_WORKER_F32, CAP_WORKER_F32) };
        let bytes = c.saturating_mul(core::mem::size_of::<f32>());
        let mut leftover = Some(v);
        let _ = LOCAL.try_with(|cell| {
            if let Ok(mut p) = cell.try_borrow_mut() {
                if c <= max_buf && p.kept + c <= cap {
                    p.kept += c;
                    p.free.push(leftover.take().unwrap());
                }
            }
        });
        if let Some(v) = leftover {
            if active && c <= MAX_BUF_SHARED_F32 && ACTIVE_GUARDS.load(Ordering::Acquire) > 0 {
                if let Some(mut sh) = try_lock_shared() {
                    if sh.kept + c <= CAP_SHARED_F32 {
                        sh.kept += c;
                        sh.free.push(v);
                        return;
                    }
                }
            }
            drop(v);
            let _ = LOCAL.try_with(|cell| {
                if let Ok(mut p) = cell.try_borrow_mut() {
                    p.released_bytes = p.released_bytes.saturating_add(bytes);
                }
            });
        }
    }

    /// The smallest kept `i8` buffer that holds n values (and at most 2n).
    pub fn take_i8(n: usize) -> Option<Vec<i8>> {
        if n < MIN {
            return None;
        }
        if let Some(v) = LOCAL
            .try_with(|cell| {
                let mut p = cell.try_borrow_mut().ok()?;
                take_from_pool_i8(&mut p, n)
            })
            .ok()
            .flatten()
        {
            return Some(v);
        }
        if ACTIVE_GUARDS.load(Ordering::Acquire) > 0 {
            if let Some(mut sh) = try_lock_shared() {
                return take_from_pool_i8(&mut sh, n);
            }
        }
        None
    }

    /// An `i8` buffer no longer needed (kept in thread TLS up to its cap; active threads may spill
    /// medium buffers <= 256 KiB to bounded shared L2; worker and oversized buffers drop at once).
    pub fn give_i8(v: Vec<i8>) {
        let c = v.capacity();
        if c < MIN {
            return;
        }
        let active = DEPTH.try_with(|d| d.get() > 0).unwrap_or(false);
        let (cap, max_buf) = if active { (CAP_ACTIVE_I8, MAX_BUF_ACTIVE_I8) } else { (CAP_WORKER_I8, CAP_WORKER_I8) };
        let mut leftover = Some(v);
        let _ = LOCAL.try_with(|cell| {
            if let Ok(mut p) = cell.try_borrow_mut() {
                if c <= max_buf && p.kept_i8 + c <= cap {
                    p.kept_i8 += c;
                    p.free_i8.push(leftover.take().unwrap());
                }
            }
        });
        if let Some(v) = leftover {
            if active && c <= MAX_BUF_SHARED_I8 && ACTIVE_GUARDS.load(Ordering::Acquire) > 0 {
                if let Some(mut sh) = try_lock_shared() {
                    if sh.kept_i8 + c <= CAP_SHARED_I8 {
                        sh.kept_i8 += c;
                        sh.free_i8.push(v);
                        return;
                    }
                }
            }
            drop(v);
            let _ = LOCAL.try_with(|cell| {
                if let Ok(mut p) = cell.try_borrow_mut() {
                    p.released_bytes = p.released_bytes.saturating_add(c);
                }
            });
        }
    }

    fn clear_local_and_report() -> usize {
        LOCAL
            .try_with(|cell| cell.try_borrow_mut().map(|mut p| p.clear()).unwrap_or(0))
            .unwrap_or(0)
    }

    /// Frees every kept buffer on this thread (and shared L2 when no inference pass is active).
    pub fn clear() {
        let active = DEPTH.try_with(|d| d.get() > 0).unwrap_or(false);
        if active {
            return;
        }
        let _ = clear_local_and_report();
        if ACTIVE_GUARDS.load(Ordering::Acquire) == 0 {
            let mut sh = SHARED.lock().unwrap_or_else(|e| e.into_inner());
            let _ = sh.clear();
        }
    }
}

#[cfg(not(feature = "std"))]
mod imp {
    use alloc::vec::Vec;

    pub struct Guard;

    pub fn enter() -> Guard {
        Guard
    }

    pub fn take(_: usize) -> Option<Vec<f32>> {
        None
    }

    pub fn give(_: Vec<f32>) {}

    pub fn take_i8(_: usize) -> Option<Vec<i8>> {
        None
    }

    pub fn give_i8(_: Vec<i8>) {}

    pub fn clear() {}
}

#[cfg(all(test, feature = "std"))]
mod tests {
    use super::*;
    use std::sync::Mutex;

    // Pool tests inspect process-wide shared state (`ACTIVE_GUARDS` / `SHARED`), so serialize them.
    static TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn refcounted_guard_defers_clear_until_last_pass_ends() {
        let _lock = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let g1 = enter();
        let g2 = enter();
        let buf = zeros(8192);
        give(buf);
        // Dropping one active pass while another is running must not clear the pool.
        drop(g2);
        clear();
        assert!(imp::take(8192).is_some());
        give(zeros(8192));
        // Dropping the final guard clears the pool back to zero at rest.
        drop(g1);
        assert!(imp::take(8192).is_none());
    }

    #[test]
    fn thread_local_pools_are_isolated_across_threads() {
        let _lock = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _g = enter();
        give(zeros(8192));
        // Another thread has its own independent TLS L1 and does not steal this thread's buffer.
        let other = std::thread::spawn(|| {
            assert!(imp::take(8192).is_none());
            let _g2 = enter();
            give(zeros(4096));
            assert!(imp::take(4096).is_some());
        });
        other.join().unwrap();
        assert!(imp::take(8192).is_some());
    }

    #[test]
    fn worker_and_active_caps_drop_oversized_buffers_immediately() {
        let _lock = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // Worker thread (no active Guard): caps at 128 KiB f32 (32768 elems) and 32 KiB i8 (32768 elems).
        let worker = std::thread::spawn(|| {
            clear();
            // Oversized for worker (> 128 KiB f32 / > 32 KiB i8): dropped immediately on give.
            give(Vec::with_capacity(65_536)); // 256 KiB f32
            assert!(imp::take(65_536).is_none());
            give_i8(Vec::with_capacity(65_536)); // 64 KiB i8
            assert!(imp::take_i8(65_536).is_none());
            // Within worker cap (<= 128 KiB f32 / <= 32 KiB i8): reused.
            give(Vec::with_capacity(16_384)); // 64 KiB f32
            assert!(imp::take(16_384).is_some());
            give_i8(Vec::with_capacity(16_384)); // 16 KiB i8
            assert!(imp::take_i8(16_384).is_some());
            clear();
        });
        worker.join().unwrap();

        // Active thread (with Guard): buffers > 512 KiB f32 (131072 elems) are dropped immediately.
        let g = enter();
        give(Vec::with_capacity(262_144)); // 1 MiB f32 -> exceeds 512 KiB max single buf
        assert!(imp::take(262_144).is_none());
        // Buffer <= 512 KiB f32 is kept while Guard is alive, and cleared when Guard drops.
        give(Vec::with_capacity(131_072)); // 512 KiB f32
        assert!(imp::take(131_072).is_some());
        give(Vec::with_capacity(131_072));
        drop(g);
        assert!(imp::take(131_072).is_none());
    }
}
